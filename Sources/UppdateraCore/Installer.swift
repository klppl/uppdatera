import AppKit
import Foundation

public enum InstallStage: String, Sendable {
    case downloading = "Downloading"
    case unpacking = "Unpacking"
    case verifying = "Checking signature"
    case quitting = "Quitting the app"
    case replacing = "Replacing"
    case relaunching = "Reopening"
    case brew = "Running Homebrew"
    case appStore = "Updating from the App Store"
}

public struct InstallError: LocalizedError, Sendable {
    public enum Remedy: Sendable, Hashable {
        case openAppManagementSettings
        case openPage(URL)
    }
    public let message: String
    public let remedy: Remedy?

    public init(_ message: String, remedy: Remedy? = nil) {
        self.message = message
        self.remedy = remedy
    }
    public var errorDescription: String? { message }
}

public enum InstallOutcome: Sendable {
    /// `previous`: where the replaced copy went (usually the Trash), so it can be put back.
    case installed(version: String, previous: URL? = nil)
    case handedOff(String)
}

/// Replaces an installed app with a downloaded one, refusing anything that isn't notarized and
/// signed by the same developer team as the installed copy. The old copy goes to the Trash.
public enum Installer {
    public typealias Progress = @Sendable (InstallStage, Double?) -> Void

    /// `mayQuit`: the user agreed to quit the app if it's open. When false and the app is open,
    /// the install stops before changing anything. Cancelling works up to the moment the app is
    /// quit; from there on the install finishes, so an app is never left half replaced.
    public static func install(_ app: InstalledApp, update: UpdateInfo, forceQuit: Bool = false, mayQuit: Bool = true,
                               progress: @escaping Progress) async throws -> InstallOutcome {
        if update.source == .appStore || app.isAppStore {
            return try await appStoreUpdate(app, update: update, progress: progress)
        }
        if let token = update.caskToken {
            try Task.checkCancellation()
            progress(.quitting, nil)
            let wasRunning = try await quit(app, force: forceQuit, mayQuit: mayQuit)
            // Past here, no cancelling: a killed brew can leave the cask half upgraded.
            return try await Task {
                let outcome: InstallOutcome
                do {
                    outcome = try await brewUpgradeCask(token, app: app, update: update, progress: progress)
                } catch {
                    throw await reopening(app, if: wasRunning, after: error)
                }
                if wasRunning {
                    progress(.relaunching, nil)
                    await relaunch(app.path)
                }
                return outcome
            }.value
        }
        guard let downloadURL = update.downloadURL else {
            throw InstallError("There is no download address for this update.", remedy: update.pageURL.map(InstallError.Remedy.openPage))
        }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("uppdatera-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        progress(.downloading, 0)
        let file = try await download(downloadURL, into: work) { progress(.downloading, $0) }

        progress(.unpacking, nil)
        let (candidate, cleanup) = try await unpack(file, in: work, lookingFor: app)
        defer { cleanup() }
        guard let candidate else {
            if isPackage(file) {
                // Keep the package around for Installer.app; the temp folder would delete it.
                // Never open a stale file of the same name left from an earlier download.
                let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
                var kept = downloads.appendingPathComponent(file.lastPathComponent)
                var n = 2
                while FileManager.default.fileExists(atPath: kept.path) {
                    kept = downloads.appendingPathComponent("\(file.deletingPathExtension().lastPathComponent) \(n).\(file.pathExtension)")
                    n += 1
                }
                // Installer.app runs it with admin rights, so it gets the same scrutiny as an app.
                try await verifyPackage(file, replacing: app)
                do { try FileManager.default.copyItem(at: file, to: kept) } catch {
                    throw InstallError("The installer package couldn't be saved to Downloads: \(error.localizedDescription)")
                }
                let saved = kept
                _ = await MainActor.run { NSWorkspace.shared.open(saved) }
                return .handedOff("This update is an installer package. It's open in Installer.")
            }
            throw InstallError("The download didn't contain \(app.fileName).", remedy: update.pageURL.map(InstallError.Remedy.openPage))
        }

        progress(.verifying, nil)
        let checked = try await strippingDetritus(candidate, in: work)
        try await verify(checked, replacing: app)
        let (installed, previous) = try await replace(app, with: checked, fallbackVersion: update.version,
                                                      forceQuit: forceQuit, mayQuit: mayQuit, progress: progress)
        return .installed(version: installed, previous: previous)
    }

    /// Puts back a copy an earlier update replaced. It must be the same app from the same
    /// developer; the version it replaces goes to the Trash, so this can be undone too.
    public static func revert(_ app: InstalledApp, to previous: URL, forceQuit: Bool = false, mayQuit: Bool = true,
                              progress: @escaping Progress) async throws -> InstallOutcome {
        progress(.verifying, nil)
        guard FileManager.default.fileExists(atPath: previous.path) else {
            throw InstallError("The earlier version is gone, probably because the Trash was emptied. Nothing was changed.")
        }
        guard let old = AppScanner.read(previous), old.bundleID == app.bundleID else {
            throw InstallError("The copy in the Trash isn't \(app.name). Nothing was changed.")
        }
        let sig = try await Command.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", previous.path])
        guard sig.succeeded else {
            throw InstallError("The earlier version's signature is no longer valid, so Uppdatera won't put it back. Nothing was changed.")
        }
        let installedTeam = await teamID(of: app.path)
        let oldTeam = await teamID(of: previous)
        guard installedTeam == oldTeam else {
            throw InstallError("The earlier version is signed by \(oldTeam ?? "no one"), the installed one by \(installedTeam ?? "no one"). Uppdatera won't swap them. Nothing was changed.")
        }
        let (installed, replaced) = try await replace(app, with: previous, fallbackVersion: old.displayVersion,
                                                     forceQuit: forceQuit, mayQuit: mayQuit, progress: progress)
        return .installed(version: installed, previous: replaced)
    }

    /// Stages `candidate` beside the app, quits it, swaps, reopens. Cancelling works until the
    /// app is quit. Returns the version now installed and where the replaced copy went.
    static func replace(_ app: InstalledApp, with checked: URL, fallbackVersion: String, forceQuit: Bool, mayQuit: Bool,
                        progress: @escaping Progress) async throws -> (String, URL?) {
        // Stage beside the app, so the swap is on one volume and atomic.
        let parent = app.path.deletingLastPathComponent()
        removeStaleStaging(in: parent)
        let stagingDir = parent.appendingPathComponent(".uppdatera-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var staged = checked
        var stagedBeside = false
        if (try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: false)) != nil {
            let dest = stagingDir.appendingPathComponent(app.fileName)
            let r = try await Command.run("/usr/bin/ditto", [checked.path, dest.path])
            if r.succeeded { staged = dest; stagedBeside = true }
        }
        defer { if stagedBeside { try? FileManager.default.removeItem(at: stagingDir) } }

        try Task.checkCancellation()
        progress(.quitting, nil)
        let wasRunning = try await quit(app, force: forceQuit, mayQuit: mayQuit)

        // The point of no return: a new, uncancellable task, so the swap always finishes.
        let (staging, viaAdmin) = (staged, !stagedBeside)
        return try await Task {
            progress(.replacing, nil)
            let previous: URL?
            do {
                if viaAdmin {
                    previous = try await privilegedReplace(app.path, with: staging)
                } else {
                    previous = try await swap(staging, into: app)
                }
            } catch {
                throw await reopening(app, if: wasRunning, after: error)
            }
            let installed = AppScanner.read(app.path)?.displayVersion ?? fallbackVersion

            if wasRunning {
                progress(.relaunching, nil)
                await relaunch(app.path)
            }
            return (installed, previous)
        }.value
    }

    /// Staging folders left by an install that was killed part-way. Only ours, and only old ones.
    static func removeStaleStaging(in dir: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(".uppdatera-") {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(modified) > 3600 { try? fm.removeItem(at: entry) }
        }
    }

    // MARK: Self-update

    /// Replaces the running Uppdatera. A running app's bundle can be swapped safely (its code is
    /// already loaded), so this skips the quit step; the caller relaunches afterwards.
    public static func installSelf(_ update: UpdateInfo, progress: @escaping Progress) async throws {
        guard let me = AppScanner.read(Bundle.main.bundleURL), let downloadURL = update.downloadURL else {
            throw InstallError("Uppdatera can't find itself or the download.")
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("uppdatera-self-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        progress(.downloading, 0)
        let file = try await download(downloadURL, into: work) { progress(.downloading, $0) }
        progress(.unpacking, nil)
        let (candidate, cleanup) = try await unpack(file, in: work, lookingFor: me)
        defer { cleanup() }
        guard let candidate else { throw InstallError("The download didn't contain Uppdatera.") }
        progress(.verifying, nil)
        let checked = try await strippingDetritus(candidate, in: work)
        try await verify(checked, replacing: me)
        let stagingDir = me.path.deletingLastPathComponent().appendingPathComponent(".uppdatera-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        let staged = stagingDir.appendingPathComponent(me.fileName)
        guard try await Command.run("/usr/bin/ditto", [checked.path, staged.path]).succeeded else {
            throw InstallError("The new version couldn't be copied beside the old one.")
        }
        progress(.replacing, nil)
        try await swap(staged, into: me)
    }

    // MARK: Download

    final class DownloadDelegate: NSObject, URLSessionTaskDelegate {
        let onProgress: @Sendable (Double) -> Void
        var observation: NSKeyValueObservation?
        init(onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.progress.observe(\.fractionCompleted) { [onProgress] p, _ in onProgress(p.fractionCompleted) }
        }
    }

    static func download(_ url: URL, into dir: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let delegate = DownloadDelegate(onProgress: progress)
        var request = URLRequest(url: url)
        request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let (temp, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw InstallError("The download failed: the server answered \(http.statusCode).")
        }
        let name = response.suggestedFilename ?? url.lastPathComponent
        let dest = dir.appendingPathComponent(name.isEmpty ? "download" : name)
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
    }

    // MARK: Unpack

    enum Archive { case dmg, zip, pkg, tar, unknown }

    static func kind(of file: URL) -> Archive {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .unknown }
        defer { try? handle.close() }
        // The disk image trailer goes first: a compressed image's first bytes look like gzip or bzip2.
        if let size = try? handle.seekToEnd(), size > 512 {
            try? handle.seek(toOffset: size - 512)
            if let tail = try? handle.read(upToCount: 4), tail == Data("koly".utf8) { return .dmg }
        }
        try? handle.seek(toOffset: 0)
        let head = (try? handle.read(upToCount: 8)) ?? Data()
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return .zip }
        if head.starts(with: Array("xar!".utf8)) { return .pkg }
        if head.starts(with: [0x1F, 0x8B]) || head.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A]) || head.starts(with: Array("BZh".utf8)) {
            return .tar
        }
        switch file.pathExtension.lowercased() {
        case "dmg": return .dmg
        case "zip": return .zip
        case "pkg", "mpkg": return .pkg
        default: return .unknown
        }
    }

    static func isPackage(_ file: URL) -> Bool { kind(of: file) == .pkg }

    static func unpack(_ file: URL, in work: URL, lookingFor app: InstalledApp) async throws -> (URL?, () -> Void) {
        let out = work.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        switch kind(of: file) {
        case .zip:
            let r = try await Command.run("/usr/bin/ditto", ["-x", "-k", file.path, out.path])
            guard r.succeeded else { throw InstallError("The zip archive could not be opened: \(r.stderr)") }
            return (findApp(in: out, matching: app), {})
        case .tar:
            let r = try await Command.run("/usr/bin/tar", ["-xf", file.path, "-C", out.path])
            guard r.succeeded else { throw InstallError("The archive could not be opened: \(r.stderr)") }
            return (findApp(in: out, matching: app), {})
        case .dmg, .unknown:
            let mount = work.appendingPathComponent("mnt", isDirectory: true)
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
            // "Y" answers the licence agreement some disk images show.
            let r = try await Command.run("/usr/bin/hdiutil",
                                          ["attach", file.path, "-nobrowse", "-readonly", "-noautoopen", "-noverify", "-mountpoint", mount.path],
                                          input: "Y\n", timeout: 180)
            guard r.succeeded else {
                throw InstallError("The disk image could not be opened: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            let detach: () -> Void = {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                p.arguments = ["detach", mount.path, "-force", "-quiet"]
                try? p.run()
                p.waitUntilExit()
            }
            return (findApp(in: mount, matching: app), detach)
        case .pkg:
            return (nil, {})
        }
    }

    static func findApp(in dir: URL, matching app: InstalledApp) -> URL? {
        var candidates: [URL] = []
        let fm = FileManager.default
        func walk(_ url: URL, depth: Int) {
            guard depth <= 3, let entries = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return }
            for entry in entries {
                // Skip symlinks such as the "Applications" shortcut in disk images.
                if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
                if entry.pathExtension == "app" { candidates.append(entry) } else { walk(entry, depth: depth + 1) }
            }
        }
        walk(dir, depth: 0)
        if let exact = candidates.first(where: { AppScanner.read($0)?.bundleID == app.bundleID }) { return exact }
        return nil
    }

    // MARK: Verify

    /// Finder metadata that isn't part of any code signature, but that `codesign --strict` rejects
    /// as "detritus". Some vendors ship it: Brave's bundled Sparkle.framework carries FinderInfo.
    static let detritus = ["com.apple.FinderInfo", "com.apple.ResourceFork"]

    static func filesWithDetritus(in bundle: URL) -> [URL] {
        let inside = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return ([bundle] + inside).filter { url in
            detritus.contains { getxattr(url.path, $0, nil, 0, 0, XATTR_NOFOLLOW) >= 0 }
        }
    }

    /// The app to check and install: the download itself, or a copy without detritus when it has some.
    /// Only those two attributes are removed, so the strict signature check still sees everything else.
    static func strippingDetritus(_ candidate: URL, in work: URL) async throws -> URL {
        guard !filesWithDetritus(in: candidate).isEmpty else { return candidate }
        let copy = work.appendingPathComponent("checked", isDirectory: true).appendingPathComponent(candidate.lastPathComponent)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let r = try await Command.run("/usr/bin/ditto", [candidate.path, copy.path])
        guard r.succeeded else { throw InstallError("The download couldn't be copied for checking: \(r.stderr)") }
        for url in filesWithDetritus(in: copy) {
            for name in detritus { removexattr(url.path, name, XATTR_NOFOLLOW) }
        }
        return copy
    }

    static func teamID(of url: URL) async -> String? {
        guard let r = try? await Command.run("/usr/bin/codesign", ["-dv", "--verbose=2", url.path]) else { return nil }
        let text = r.stderr + r.stdout
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("TeamIdentifier=") }) else { return nil }
        let team = String(line.dropFirst("TeamIdentifier=".count))
        return team == "not set" ? nil : team
    }

    static func verify(_ candidate: URL, replacing app: InstalledApp) async throws {
        guard let new = AppScanner.read(candidate), new.bundleID == app.bundleID else {
            throw InstallError("The downloaded app has a different identity than the installed one. Nothing was changed.")
        }
        if let installed = AppVersion(app.displayVersion), let offered = AppVersion(new.displayVersion), offered < installed {
            throw InstallError("The download is version \(new.displayVersion), older than the installed \(app.displayVersion). Nothing was changed.")
        }

        let sig = try await Command.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", candidate.path])
        guard sig.succeeded else {
            let reason = sig.stderr.split(separator: "\n").first.map { ": " + $0.replacingOccurrences(of: candidate.path + ": ", with: "") } ?? ""
            throw InstallError("The download's signature isn't valid\(reason). It may be damaged or tampered with. Nothing was changed.")
        }
        let assess = try await Command.run("/usr/sbin/spctl", ["--assess", "--type", "execute", "-vv", candidate.path])
        let verdict = assess.stderr + assess.stdout
        guard assess.succeeded, verdict.contains("Notarized") || verdict.contains("Mac App Store") || verdict.contains("Apple System") else {
            throw InstallError("Apple hasn't notarized the download, so Uppdatera won't install it.")
        }
        let installedTeam = await teamID(of: app.path)
        let newTeam = await teamID(of: candidate)
        guard let installedTeam else {
            throw InstallError("The installed copy isn't signed by an identified developer, so there's nothing to check the download against. Update it by hand.")
        }
        guard newTeam == installedTeam else {
            throw InstallError("The download is signed by team \(newTeam ?? "unknown"), but the installed app is signed by \(installedTeam). Uppdatera won't install it.")
        }
    }

    /// An installer package must be signed with a Developer ID Installer certificate, notarized,
    /// and from the same team as the installed app, before Installer.app is asked to run it.
    static func verifyPackage(_ pkg: URL, replacing app: InstalledApp) async throws {
        let sig = try await Command.run("/usr/sbin/pkgutil", ["--check-signature", pkg.path])
        let text = sig.stdout + sig.stderr
        guard sig.succeeded, text.contains("signed by a developer certificate issued by Apple") || text.contains("Signed with a trusted timestamp")
                || text.contains("Developer ID Installer") else {
            throw InstallError("The installer package isn't signed by an identified developer, so Uppdatera won't open it.")
        }
        let assess = try await Command.run("/usr/sbin/spctl", ["--assess", "--type", "install", "-vv", pkg.path])
        let verdict = assess.stderr + assess.stdout
        guard assess.succeeded, verdict.contains("Notarized") || verdict.contains("accepted") else {
            throw InstallError("Apple hasn't notarized the installer package, so Uppdatera won't open it.")
        }
        // "1. Developer ID Installer: Some Company (ABCDE12345)"
        let packageTeam = text.split(separator: "\n").first { $0.contains("Developer ID Installer:") }
            .flatMap { line -> String? in
                guard let open = line.lastIndex(of: "("), let close = line.lastIndex(of: ")"), open < close else { return nil }
                return String(line[line.index(after: open)..<close])
            }
        if let installedTeam = await teamID(of: app.path), let packageTeam, packageTeam != installedTeam {
            throw InstallError("The installer package is signed by team \(packageTeam), but the installed app is signed by \(installedTeam). Uppdatera won't open it.")
        }
    }

    // MARK: Quit / relaunch

    @MainActor
    static func runningCopies(of app: InstalledApp) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID)
            .filter { $0.bundleURL?.standardizedFileURL == app.path.standardizedFileURL }
    }

    /// Whether the app is open now, so the caller can ask before an install quits it.
    public static func isRunning(_ app: InstalledApp) async -> Bool {
        await MainActor.run { !runningCopies(of: app).isEmpty }
    }

    static func quit(_ app: InstalledApp, force: Bool, mayQuit: Bool = true) async throws -> Bool {
        let running = await MainActor.run { runningCopies(of: app) }
        guard !running.isEmpty else { return false }
        guard mayQuit else {
            throw InstallError("\(app.name) is open. Quit it, then update again. Nothing was changed.")
        }
        await MainActor.run {
            for copy in running {
                if force { copy.forceTerminate() } else { copy.terminate() }
            }
        }
        // 30 seconds: long enough to answer a "Save changes?" dialog.
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if await MainActor.run(body: { runningCopies(of: app).isEmpty }) { return true }
        }
        throw InstallError("\(app.name) didn't quit, perhaps because it's waiting for you to save something. Quit it yourself, then update again. Nothing was changed.")
    }

    /// An update that failed after quitting the app must not leave it closed.
    static func reopening(_ app: InstalledApp, if wasRunning: Bool, after error: Error) async -> Error {
        guard wasRunning else { return error }
        await relaunch(app.path)
        let message = (error as? InstallError)?.message ?? error.localizedDescription
        return InstallError("\(message) \(app.name) was reopened.", remedy: (error as? InstallError)?.remedy)
    }

    static func relaunch(_ url: URL) async {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    // MARK: Replace

    /// Returns where the replaced copy ended up, nil if it couldn't be kept.
    @discardableResult
    static func swap(_ staged: URL, into app: InstalledApp) async throws -> URL? {
        let rc = renamex_np(staged.path, app.path.path, UInt32(RENAME_SWAP))
        if rc != 0 {
            let code = errno
            if code == EPERM {
                throw InstallError("macOS blocked the change. Turn Uppdatera on under Privacy & Security → App Management, then try again. Nothing was changed.",
                                   remedy: .openAppManagementSettings)
            }
            if code == EACCES {
                return try await privilegedReplace(app.path, with: staged)
            }
            throw InstallError("The app couldn't be replaced (\(String(cString: strerror(code)))). Nothing was changed.")
        }
        // `staged` now holds the old version. Trash it so it can be put back; never delete it outright.
        let fm = FileManager.default
        let old = staged.deletingLastPathComponent().appendingPathComponent("\(app.name) \(app.displayVersion).app")
        let previous = (try? fm.moveItem(at: staged, to: old)) != nil ? old : staged
        var kept: URL?
        var trashed: NSURL?
        if (try? fm.trashItem(at: previous, resultingItemURL: &trashed)) != nil {
            kept = trashed as URL?
        } else {
            // No Trash on this volume: keep it where you can find it instead.
            let keep = Storage.directory.appendingPathComponent("Previous Versions", isDirectory: true)
            try? fm.createDirectory(at: keep, withIntermediateDirectories: true)
            var dest = keep.appendingPathComponent(old.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                dest = keep.appendingPathComponent("\(app.name) \(app.displayVersion) \(Int(Date().timeIntervalSince1970)).app")
            }
            if (try? fm.moveItem(at: previous, to: dest)) != nil {
                kept = dest
            } else {
                // Last resort: beside the app, so the staging cleanup can't delete it.
                let beside = app.path.deletingLastPathComponent().appendingPathComponent(old.lastPathComponent)
                if (try? fm.moveItem(at: previous, to: beside)) != nil { kept = beside }
            }
        }
        _ = try? await Command.run("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
                                   ["-f", app.path.path])
        return kept
    }

    /// For apps owned by another account: one admin prompt, no resident root helper.
    @discardableResult
    static func privilegedReplace(_ target: URL, with staged: URL) async throws -> URL {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        let oldName = target.deletingPathExtension().lastPathComponent + " (replaced by Uppdatera \(Int(Date().timeIntervalSince1970))).app"
        let owner = (try? FileManager.default.attributesOfItem(atPath: target.path)[.ownerAccountName] as? String) ?? "root"
        let q = Command.quote
        let user = NSUserName()
        let incoming = target.deletingLastPathComponent().appendingPathComponent(".uppdatera-incoming-\(UUID().uuidString.prefix(8)).app")
        let old = trash.appendingPathComponent(oldName)
        // Copy in first; only then move the old copy out. If the final move fails, the old copy goes back.
        let script = [
            "/usr/bin/ditto \(q(staged.path)) \(q(incoming.path))",
            "/usr/sbin/chown -R \(q(owner)) \(q(incoming.path))",
            "/bin/mv -f \(q(target.path)) \(q(old.path))",
            "{ /bin/mv -f \(q(incoming.path)) \(q(target.path)) || { /bin/mv -f \(q(old.path)) \(q(target.path)); false; }; }",
            "{ /usr/sbin/chown -R \(q(user)) \(q(old.path)) || true; }", // so you can empty or restore it
        ].joined(separator: " && ") + " || { /bin/rm -rf \(q(incoming.path)); false; }"
        let source = "do shell script \"\(script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        // osascript keeps the copy off the main thread, so the window stays responsive.
        let r = try await Command.run("/usr/bin/osascript", ["-e", source], timeout: 1800)
        if !r.succeeded {
            if r.stderr.contains("-128") { throw InstallError("The update was cancelled. Nothing was changed.") }
            let detail = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw InstallError("The app couldn't be replaced with administrator rights. Nothing was changed.\(detail.isEmpty ? "" : " (\(detail))")")
        }
        return old
    }

    // MARK: App Store

    /// Installs through `mas` (github.com/mas-cli/mas) when it's installed; otherwise, or when
    /// it fails, opens the app's store page so the user can click Update there.
    static func appStoreUpdate(_ app: InstalledApp, update: UpdateInfo, progress: @escaping Progress) async throws -> InstallOutcome {
        // Only ever an App Store page: a vendor's link can't update an App Store copy.
        let storePage = update.storeID.flatMap { URL(string: "macappstore://apps.apple.com/app/id\($0)") }
            ?? (update.source == .appStore ? update.pageURL : nil)
        var why = "Install mas (brew install mas) to let Uppdatera install App Store updates itself."
        if let id = update.storeID, await Command.which("mas") != nil {
            progress(.appStore, nil)
            let r = try await Command.shell("mas upgrade \(id)", timeout: 1800)
            let installed = AppScanner.read(app.path)?.displayVersion
            if r.succeeded, let installed, let now = AppVersion(installed), let old = AppVersion(app.displayVersion), old < now {
                return .installed(version: installed)
            }
            let detail = (r.stderr + r.stdout).split(separator: "\n").last.map(String.init) ?? ""
            why = "mas couldn't install it\(detail.isEmpty ? "" : ": \(detail)")."
        }
        guard let storePage else { return .handedOff("Update it in the App Store. \(why)") }
        _ = await MainActor.run { NSWorkspace.shared.open(storePage) }
        return .handedOff("Opened in the App Store; click Update there. \(why)")
    }

    // MARK: Homebrew casks

    static func brewUpgradeCask(_ token: String, app: InstalledApp, update: UpdateInfo, progress: @escaping Progress) async throws -> InstallOutcome {
        progress(.brew, nil)
        let r = try await Command.shell("brew upgrade --cask --greedy \(Command.quote(token))", timeout: 1800)
        guard r.succeeded else {
            let detail = r.stderr.split(separator: "\n").suffix(4).joined(separator: "\n")
            throw InstallError("Homebrew couldn't upgrade \(token):\n\(detail)")
        }
        // Never an empty version in History: the app, then Homebrew's record, then what was offered.
        let installed = AppScanner.read(app.path)?.displayVersion
            ?? CaskCatalogue.caskroomVersion(token).flatMap { $0.split(separator: ",").first.map(String.init) }
            ?? update.version
        return .installed(version: installed.isEmpty ? update.version : installed)
    }
}

public enum SystemSettings {
    public static let appManagement = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!
}
