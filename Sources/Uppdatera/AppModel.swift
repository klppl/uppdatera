import AppKit
import Observation
import ServiceManagement
import UppdateraCore
import UserNotifications

enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case updates, history, applications, packages, noSource, pinned, ignored
    var id: String { rawValue }

    var title: String {
        switch self {
        case .updates: "Updates"
        case .history: "Recently Updated"
        case .applications: "Applications"
        case .packages: "Packages"
        case .noSource: "No Update Source"
        case .pinned: "Pinned & Held"
        case .ignored: "Ignored"
        }
    }

    var symbol: String {
        switch self {
        case .updates: "arrow.down.circle"
        case .history: "clock.arrow.circlepath"
        case .applications: "square.grid.2x2"
        case .packages: "shippingbox"
        case .noSource: "questionmark.circle"
        case .pinned: "pin"
        case .ignored: "bell.slash"
        }
    }
}

/// Last check's results, so a relaunch shows them instead of an empty list.
struct SavedResults: Codable {
    struct Entry: Codable {
        var version: String
        var status: AppStatus
        var trace: [String]
    }
    var apps: [String: Entry]
    var packages: [PackageUpdate]
}

enum UpdateAllScope: String, CaseIterable, Identifiable {
    case everything, applications, packages
    var id: String { rawValue }
    var label: String {
        switch self {
        case .everything: "Applications and packages"
        case .applications: "Applications only"
        case .packages: "Packages only"
        }
    }
}

struct AppRow: Identifiable, Hashable {
    let app: InstalledApp
    var status: AppStatus = .pending
    var trace: [String] = []
    var id: String { app.id }
}

struct InstallState: Hashable {
    var stage: String
    var fraction: Double?
    /// Ties progress reports to one install, so a late report can't revive a finished one.
    var token = UUID()
}

struct Failure: Hashable {
    var message: String
    var remedy: InstallError.Remedy?
    /// The install step that was running, e.g. "Checking signature".
    var stage: String?
}

@MainActor
@Observable
final class AppModel {
    var rows: [AppRow] = []
    var packages: [PackageUpdate] = []
    var packageManagers: [PackageManager] = []
    var packageProblems: [PackageManager: String] = [:]

    var isChecking = false
    var checked = 0 { didSet { updateDock() } }
    var toCheck = 0
    var lastCheck: Date?
    var rulesProblem: String?

    var preferences: [String: UpdatePreference] = [:]
    var history: [HistoryEntry] = []
    var installing: [String: InstallState] = [:] { didSet { updateDock() } }
    var failures: [String: Failure] = [:]
    var notices: [String: String] = [:]
    /// The app whose check log is open in a sheet.
    var checkLogFor: String?
    /// The app the Uninstall sheet is open for. Held whole, so the sheet outlives its row.
    var uninstallFor: AppRow?
    var queue: [String] = []
    private var queueRunning = false
    /// Apps the user agreed may be quit for their update, if they're open when it starts.
    private var mayQuit: Set<String> = []
    /// Each running install, so it can be cancelled before the app is touched.
    private var installTasks: [String: Task<Void, Never>] = [:]
    /// How the last Update All went; shown until dismissed.
    var batchSummary: String?

    var frequency: CheckFrequency {
        didSet { UserDefaults.standard.set(frequency.rawValue, forKey: "frequency") }
    }
    var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: "notifications")
            if notificationsEnabled { requestNotificationPermission() }
        }
    }
    var checkPackages: Bool {
        didSet { UserDefaults.standard.set(checkPackages, forKey: "checkPackages") }
    }
    var updateAllScope: UpdateAllScope {
        didSet { UserDefaults.standard.set(updateAllScope.rawValue, forKey: "updateAllScope") }
    }
    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                notices["launchAtLogin"] = error.localizedDescription
            }
        }
    }

    private var timer: Timer?

    init() {
        let defaults = UserDefaults.standard
        frequency = CheckFrequency(rawValue: defaults.string(forKey: "frequency") ?? "") ?? .sixHours
        notificationsEnabled = defaults.object(forKey: "notifications") as? Bool ?? true
        checkPackages = defaults.object(forKey: "checkPackages") as? Bool ?? true
        updateAllScope = UpdateAllScope(rawValue: defaults.string(forKey: "updateAllScope") ?? "") ?? .everything
        preferences = Storage.load([String: UpdatePreference].self, from: "preferences.json") ?? [:]
        history = Storage.load([HistoryEntry].self, from: "history.json") ?? []
        lastCheck = defaults.object(forKey: "lastCheck") as? Date

        let saved = Storage.load(SavedResults.self, from: "results.json")
        rows = AppScanner.scan().map { app in
            guard let entry = saved?.apps[app.id], entry.version == app.displayVersion else { return AppRow(app: app) }
            return AppRow(app: app, status: entry.status, trace: entry.trace)
        }
        packages = saved?.packages ?? []
    }

    private func saveResults() {
        let apps = Dictionary(rows.map { ($0.id, SavedResults.Entry(version: $0.app.displayVersion, status: $0.status, trace: $0.trace)) },
                              uniquingKeysWith: { a, _ in a })
        Storage.save(SavedResults(apps: apps, packages: packages), to: "results.json")
    }

    func start() {
        guard timer == nil else { return }
        // On first run onboarding asks, after explaining why; the system prompt shouldn't land on top of it.
        if notificationsEnabled, UserDefaults.standard.bool(forKey: "onboarded") { requestNotificationPermission() }
        let due = lastCheck.map { Date().timeIntervalSince($0) > (frequency.interval ?? .infinity) } ?? true
        let nothingToShow = rows.allSatisfy { $0.status == .pending }
        // Results saved by another build of Uppdatera were reached by other logic; don't act on them.
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let newBuild = UserDefaults.standard.string(forKey: "resultsBuild") != build
        UserDefaults.standard.set(build, forKey: "resultsBuild")
        if due || nothingToShow || newBuild {
            checkNow()
        } else {
            // Apps new or changed since the saved results start out "Checking…"; check just those.
            let pending = rows.filter { $0.status == .pending }.map(\.app)
            if !pending.isEmpty { Task { await recheck(pending) } }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scheduledTick() }
        }
        // Coming back from the App Store or an Installer is when an update has usually just finished.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshInstalledVersions() }
        }
    }

    private func scheduledTick() {
        guard !isChecking else { return }
        if let interval = frequency.interval, Date().timeIntervalSince(lastCheck ?? .distantPast) >= interval {
            checkNow()
        } else {
            refreshInstalledVersions()
        }
    }

    // MARK: Installed versions

    /// Re-reads the installed apps and checks again the ones whose version changed on disk, so an
    /// update finished in the App Store, an Installer or by the app itself drops off the list
    /// without waiting for the next full check. Reading versions needs no network.
    func refreshInstalledVersions() {
        guard !isChecking else { return }
        let previous = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changed: [InstalledApp] = []
        let scanned = AppScanner.scan()
        rows = scanned.map { app in
            guard let old = previous[app.id] else {
                changed.append(app)
                return AppRow(app: app)
            }
            // Uppdatera's own installs update their row when they finish.
            guard installing[app.id] == nil,
                  app.displayVersion != old.app.displayVersion || app.buildVersion != old.app.buildVersion else { return old }
            if let update = old.status.update {
                record(HistoryEntry(name: app.name, identifier: app.bundleID, from: old.app.displayVersion, to: app.displayVersion, via: update.source.label))
            }
            notices[app.id] = nil
            changed.append(app)
            return AppRow(app: app, trace: ["Now \(app.displayVersion) on disk (was \(old.app.displayVersion)), so checked again"])
        }
        guard !changed.isEmpty || scanned.count != previous.count else { return }
        saveResults()
        refreshBadge()
        Task { await recheck(changed) }
    }

    private func recheck(_ apps: [InstalledApp]) async {
        guard !apps.isEmpty else { return }
        let checker = UpdateChecker(rules: RulesStore.load().rules)
        let results = await boundedMap(apps, limit: 4) { app in (app.id, await checker.check(app)) }
        for (id, result) in results {
            guard let i = rows.firstIndex(where: { $0.id == id }), rows[i].status == .pending else { continue }
            rows[i].status = result.status
            rows[i].trace += result.trace
        }
        saveResults()
        refreshBadge()
    }

    /// An update handed to the App Store or an Installer finishes outside Uppdatera. Watch for the
    /// new version on disk for up to an hour, so the row goes away even if the window stays open.
    private func watchForOutsideInstall(of app: InstalledApp) {
        Task {
            for _ in 0..<720 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                // Missing for a moment is normal while an installer swaps the app.
                guard let now = AppScanner.read(app.path) else { continue }
                if now.displayVersion != app.displayVersion || now.buildVersion != app.buildVersion {
                    refreshInstalledVersions()
                    return
                }
            }
        }
    }

    // MARK: Derived lists

    func suppression(for row: AppRow) -> String? {
        let pref = preferences[row.app.bundleID] ?? UpdatePreference()
        if pref.ignored { return "Ignored" }
        guard let update = row.status.update else { return nil }
        return pref.suppression(of: update.version)
    }

    var updates: [AppRow] {
        rows.filter { $0.status.update != nil && suppression(for: $0) == nil }
    }

    var visiblePackages: [PackageUpdate] {
        packages.filter { !$0.pinned && (preferences[$0.id] ?? UpdatePreference()).suppression(of: $0.latest) == nil }
    }

    var pinnedOrHeld: [AppRow] {
        rows.filter { row in
            guard let pref = preferences[row.app.bundleID], !pref.ignored else { return false }
            return pref.pinned || pref.heldMajor != nil || pref.skippedVersion != nil
        }
    }

    var ignored: [AppRow] {
        rows.filter { preferences[$0.app.bundleID]?.ignored == true }
    }

    /// Apps no source could check, so a missing or broken rule doesn't go unnoticed. Ignored apps stay in Ignored.
    var noSource: [AppRow] {
        rows.filter { row in
            guard case .unknown = row.status else { return false }
            return preferences[row.app.bundleID]?.ignored != true
        }
    }

    var badgeCount: Int { updates.count + (checkPackages ? visiblePackages.count : 0) }

    func rows(for section: SidebarSection) -> [AppRow] {
        switch section {
        case .updates: updates
        case .applications: rows
        case .pinned: pinnedOrHeld
        case .ignored: ignored
        case .noSource: noSource
        case .packages, .history: []
        }
    }

    func count(for section: SidebarSection) -> Int {
        switch section {
        // Badges mark what needs you; a count of everything in a list is noise.
        case .updates: badgeCount
        case .packages: checkPackages ? visiblePackages.count : 0
        case .history, .applications, .pinned, .ignored: 0
        case .noSource: noSource.count
        }
    }

    /// "3 app updates, 2 package updates · Checked 1 hour ago". `now` lets the view keep the time fresh.
    func summary(now: Date = Date()) -> String {
        var parts: [String] = []
        if isChecking {
            parts.append("Checking \(checked) of \(toCheck)…")
        } else {
            let apps = updates.count, pkgs = checkPackages ? visiblePackages.count : 0
            var counts: [String] = []
            if apps > 0 { counts.append(apps == 1 ? "1 app update" : "\(apps) app updates") }
            if pkgs > 0 { counts.append(pkgs == 1 ? "1 package update" : "\(pkgs) package updates") }
            parts.append(counts.isEmpty ? "All up to date" : counts.joined(separator: ", "))
        }
        if let lastCheck, !isChecking {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full
            parts.append(now.timeIntervalSince(lastCheck) < 60 ? "Checked just now" : "Checked " + f.localizedString(for: lastCheck, relativeTo: now))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Checking

    func checkNow() {
        guard !isChecking else { return }
        isChecking = true
        let scanned = AppScanner.scan()
        let previous = Dictionary(rows.map { ($0.app.id, $0) }, uniquingKeysWith: { a, _ in a })
        rows = scanned.map { app in
            var row = previous[app.id].map { AppRow(app: app, status: $0.status, trace: $0.trace) } ?? AppRow(app: app)
            if row.app.displayVersion != previous[app.id]?.app.displayVersion { row.status = .pending }
            return row
        }
        checked = 0
        toCheck = scanned.count

        Task {
            let communityProblem = await CommunityRules.refresh()
            let (rules, problem) = RulesStore.load()
            rulesProblem = [communityProblem, problem].compactMap { $0 }.joined(separator: "\n").nilIfEmpty
            let checker = UpdateChecker(rules: rules)
            async let packageSurvey: PackageSurvey? = checkPackages ? PackageScanner.survey() : nil
            await withTaskGroup(of: (String, CheckResult).self) { group in
                var pending = scanned[...]
                while group.isEmpty || pending.count > scanned.count - 8, let app = pending.popFirst() {
                    group.addTask { (app.id, await checker.check(app)) }
                }
                while let (id, result) = await group.next() {
                    if let i = rows.firstIndex(where: { $0.id == id }) {
                        // Offline or a flaky host: keep the last good answer instead of losing it.
                        if case .failed = result.status, rows[i].status.isDefinite {
                            rows[i].trace = result.trace + ["Kept the previous result; this check couldn't reach its source"]
                        } else {
                            rows[i].status = result.status
                            rows[i].trace = result.trace
                        }
                    }
                    checked += 1
                    if let app = pending.popFirst() {
                        group.addTask { (app.id, await checker.check(app)) }
                    }
                }
            }
            if let survey = await packageSurvey {
                packages = survey.updates
                packageManagers = survey.available
                packageProblems = survey.problems
            } else {
                packages = []
            }
            isChecking = false
            lastCheck = Date()
            UserDefaults.standard.set(lastCheck, forKey: "lastCheck")
            saveResults()
            refreshBadge()
            announceNewUpdates()
        }
    }

    /// Install progress wins over check progress; nothing running hides the bar.
    private func updateDock() {
        if let fraction = installing.values.compactMap(\.fraction).first(where: { $0 > 0 && $0 < 1 }) {
            DockProgress.show(fraction)
        } else if isChecking, toCheck > 0 {
            DockProgress.show(Double(checked) / Double(toCheck))
        } else {
            DockProgress.show(nil)
        }
    }

    func refreshBadge() {
        updateDock()
        NSApp.dockTile.badgeLabel = badgeCount > 0 ? "\(badgeCount)" : nil
    }

    // MARK: Preferences

    func updatePreference(_ key: String, _ change: (inout UpdatePreference) -> Void) {
        var pref = preferences[key] ?? UpdatePreference()
        change(&pref)
        preferences[key] = pref.isEmpty ? nil : pref
        Storage.save(preferences, to: "preferences.json")
        refreshBadge()
    }

    func resetPreference(_ key: String) {
        preferences[key] = nil
        Storage.save(preferences, to: "preferences.json")
        refreshBadge()
    }

    // MARK: Installing

    /// Every install goes through the queue: one at a time, and open apps are asked about first.
    func install(_ row: AppRow) {
        enqueue([row.id])
    }

    /// Stops an install that hasn't touched the app yet. Later stages finish on their own.
    func cancelInstall(_ id: String) {
        installTasks[id]?.cancel()
        queue.removeAll { $0 == id }
    }

    static let cancelledNotice = "Cancelled. Nothing was changed."

    /// Stages where stopping is still safe: nothing on disk has changed and the app is still open.
    static let cancellableStages: Set<String> = [
        "Starting", InstallStage.downloading.rawValue, InstallStage.unpacking.rawValue,
        InstallStage.verifying.rawValue, InstallStage.appStore.rawValue,
    ]

    private func performInstall(_ row: AppRow) async {
        guard let update = row.status.update, installing[row.id] == nil else { return }
        failures[row.id] = nil
        notices[row.id] = nil
        let token = UUID()
        installing[row.id] = InstallState(stage: "Starting", fraction: nil, token: token)
        let task = Task { await runInstall(row, update: update, token: token) }
        installTasks[row.id] = task
        await task.value
        installTasks[row.id] = nil
    }

    private func runInstall(_ row: AppRow, update: UpdateInfo, token: UUID) async {
        let app = row.app
        let force = RulesStore.load().rules[app.bundleID]?.quit == "force"
        let allowedToQuit = mayQuit.remove(app.id) != nil
        do {
            let outcome = try await Installer.install(app, update: update, forceQuit: force, mayQuit: allowedToQuit) { stage, fraction in
                Task { @MainActor in
                    guard self.installing[app.id]?.token == token else { return }
                    let next = InstallState(stage: stage.rawValue, fraction: fraction, token: token)
                    // Download ticks arrive in the hundreds; only redraw for a visible change.
                    if let now = self.installing[app.id], now.stage == next.stage,
                       let a = now.fraction, let b = fraction, abs(a - b) < 0.01 { return }
                    self.installing[app.id] = next
                }
            }
            installing[app.id] = nil
            switch outcome {
            case let .installed(version, previous):
                record(HistoryEntry(name: app.name, identifier: app.bundleID, from: app.displayVersion, to: version, via: update.source.label,
                                    previousPath: previous?.path, appPath: app.path.path))
                if let fresh = AppScanner.read(app.path), let i = rows.firstIndex(where: { $0.id == app.id }) {
                    rows[i] = AppRow(app: fresh, status: .upToDate(latest: version), trace: rows[i].trace + ["Installed \(version)"])
                }
                saveResults()
            case let .handedOff(message):
                notices[app.id] = message
                watchForOutsideInstall(of: app)
            }
        } catch is CancellationError {
            installing[app.id] = nil
            notices[app.id] = Self.cancelledNotice
        } catch {
            let stage = installing[app.id]?.stage
            installing[app.id] = nil
            let known = error as? InstallError
            failures[app.id] = Failure(message: known?.message ?? error.localizedDescription, remedy: known?.remedy, stage: stage)
        }
        refreshBadge()
    }

    func upgrade(_ package: PackageUpdate) {
        enqueue([package.id])
    }

    private func performUpgrade(_ package: PackageUpdate) async {
        guard installing[package.id] == nil else { return }
        failures[package.id] = nil
        installing[package.id] = InstallState(stage: "Upgrading", fraction: nil)
        do {
            try await PackageScanner.upgrade(package)
            packages.removeAll { $0.id == package.id }
            saveResults()
            record(HistoryEntry(name: package.name, identifier: package.id, from: package.installed, to: package.latest, via: package.manager.label))
        } catch {
            failures[package.id] = Failure(message: error.localizedDescription)
        }
        installing[package.id] = nil
        refreshBadge()
    }

    /// What Update All would install for a scope: the toolbar, menus and their disabled states share it.
    func pendingIDs(_ scope: UpdateAllScope? = nil) -> [String] {
        let scope = scope ?? updateAllScope
        let apps = scope == .packages ? [] : updates.filter { installing[$0.id] == nil }.map(\.id)
        let pkgs = scope == .applications || !checkPackages ? [] : visiblePackages.filter { installing[$0.id] == nil }.map(\.id)
        return apps + pkgs
    }

    /// Installs one at a time: parallel swaps and package managers sharing locks don't mix.
    /// There is one queue; asking again adds to it instead of starting a second one.
    func updateAll(_ scope: UpdateAllScope? = nil) {
        enqueue(pendingIDs(scope))
    }

    func enqueue(_ ids: [String]) {
        let fresh = ids.filter { !queue.contains($0) && installing[$0] == nil }
        guard !fresh.isEmpty else { return }
        Task {
            let approved = await askAboutOpenApps(fresh)
            queue.append(contentsOf: approved.filter { !queue.contains($0) })
            runQueue()
        }
    }

    /// Asks once, before anything starts, whether open apps may be quit. Returns what to queue.
    // MARK: Revert

    /// Puts back the copy an update replaced, after one question that also covers quitting the app.
    /// The newer version goes to the Trash and is skipped, so it isn't offered straight back.
    func revert(_ entry: HistoryEntry) {
        guard let previous = entry.revertibleCopy,
              let row = rows.first(where: { $0.app.bundleID == entry.identifier && (entry.appPath == nil || $0.app.path.path == entry.appPath) })
                ?? rows.first(where: { $0.app.bundleID == entry.identifier }),
              installing[row.id] == nil, !queue.contains(row.id) else { return }
        Task {
            let app = row.app
            let open = await Installer.isRunning(app)
            let alert = NSAlert()
            alert.messageText = "Go back to \(entry.name) \(entry.from)?"
            alert.informativeText = "Version \(app.displayVersion) goes to the Trash and Uppdatera skips it, so it won't be offered again until something newer comes out."
                + (open ? " \(entry.name) is open: Uppdatera quits it first and reopens it afterwards." : "")
            alert.addButton(withTitle: open ? "Quit and Revert" : "Revert")
            alert.addButton(withTitle: "Cancel")
            let response: NSApplication.ModalResponse
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                response = await alert.beginSheetModal(for: window)
            } else {
                response = alert.runModal()
            }
            guard response == .alertFirstButtonReturn, installing[row.id] == nil else { return }

            failures[row.id] = nil
            notices[row.id] = nil
            let token = UUID()
            installing[row.id] = InstallState(stage: "Reverting", fraction: nil, token: token)
            let force = RulesStore.load().rules[app.bundleID]?.quit == "force"
            do {
                let outcome = try await Installer.revert(app, to: previous, forceQuit: force, mayQuit: true) { stage, _ in
                    Task { @MainActor in
                        guard self.installing[app.id]?.token == token else { return }
                        self.installing[app.id] = InstallState(stage: stage.rawValue, fraction: nil, token: token)
                    }
                }
                installing[row.id] = nil
                guard case let .installed(version, replaced) = outcome else { return }
                if let i = history.firstIndex(where: { $0.id == entry.id }) { history[i].reverted = true }
                record(HistoryEntry(name: app.name, identifier: app.bundleID, from: app.displayVersion, to: version, via: "Reverted",
                                    previousPath: replaced?.path, appPath: app.path.path))
                updatePreference(app.bundleID) { $0.skippedVersion = app.displayVersion }
                if let fresh = AppScanner.read(app.path), let i = rows.firstIndex(where: { $0.id == app.id }) {
                    rows[i] = AppRow(app: fresh, status: .pending, trace: rows[i].trace + ["Reverted to \(version)"])
                    let fresh = rows[i].app
                    Task { await recheck([fresh]) }
                }
                saveResults()
            } catch {
                installing[row.id] = nil
                let known = error as? InstallError
                failures[row.id] = Failure(message: known?.message ?? error.localizedDescription, remedy: known?.remedy, stage: "Reverting")
            }
            refreshBadge()
        }
    }

    private func askAboutOpenApps(_ ids: [String]) async -> [String] {
        var open: [AppRow] = []
        for id in ids {
            guard let row = rows.first(where: { $0.id == id }), let update = row.status.update,
                  // The App Store and Installer.app handle open apps themselves.
                  update.source != .appStore, !row.app.isAppStore else { continue }
            if await Installer.isRunning(row.app) { open.append(row) }
        }
        guard !open.isEmpty else { return ids }
        let openIDs = Set(open.map(\.id))
        if UserDefaults.standard.bool(forKey: "quitWithoutAsking") {
            mayQuit.formUnion(openIDs)
            return ids
        }

        let rules = RulesStore.load().rules
        let forced = open.filter { rules[$0.app.bundleID]?.quit == "force" }
        let names = open.map(\.app.name)
        let list = names.count <= 3 ? ListFormatter.localizedString(byJoining: names)
            : ListFormatter.localizedString(byJoining: Array(names.prefix(2)) + ["\(names.count - 2) more"])
        let alert = NSAlert()
        alert.messageText = open.count == 1 ? "\(names[0]) is open" : "\(open.count) apps are open"
        alert.informativeText = "To update \(list), Uppdatera quits \(open.count == 1 ? "it" : "them") and reopens \(open.count == 1 ? "it" : "them") afterwards. "
            + (forced.isEmpty ? "Each app asks you to save any unsaved work first."
               : "\(ListFormatter.localizedString(byJoining: forced.map(\.app.name))) can't be asked nicely and will be force quit: save your work first.")
        alert.addButton(withTitle: open.count == 1 ? "Quit and Update" : "Quit and Update All")
        alert.addButton(withTitle: "Cancel")
        if ids.count > open.count { alert.addButton(withTitle: "Skip Open Apps") }
        alert.showsSuppressionButton = forced.isEmpty
        alert.suppressionButton?.title = "Don't ask again"

        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            response = await alert.beginSheetModal(for: window)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            response = alert.runModal()
        }
        switch response {
        case .alertFirstButtonReturn:
            if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: "quitWithoutAsking") }
            mayQuit.formUnion(openIDs)
            return ids
        case .alertThirdButtonReturn:
            return ids.filter { !openIDs.contains($0) }
        default:
            return []
        }
    }

    private func runQueue() {
        guard !queueRunning, !queue.isEmpty else { return }
        queueRunning = true
        Task {
            var done = 0, failed = 0
            while let id = queue.first {
                if let row = rows.first(where: { $0.id == id }), row.status.update != nil {
                    await performInstall(row)
                } else if let package = packages.first(where: { $0.id == id }) {
                    await performUpgrade(package)
                }
                if failures[id] != nil { failed += 1 } else if notices[id] != Self.cancelledNotice { done += 1 }
                queue.removeAll { $0 == id }
                mayQuit.remove(id)
            }
            queueRunning = false
            if done + failed > 1 { announceBatch(done: done, failed: failed) }
        }
    }

    func cancelQueue() { queue = [] }

    private func record(_ entry: HistoryEntry) {
        history.insert(entry, at: 0)
        let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
        history.removeAll { $0.date < cutoff }
        Storage.save(history, to: "history.json")
    }

    // MARK: Notifications

    /// After an Update All of several items, one line on how it went, so failures aren't missed.
    private func announceBatch(done: Int, failed: Int) {
        batchSummary = failed == 0
            ? "Updated \(done) \(done == 1 ? "item" : "items")."
            : "Updated \(done) of \(done + failed). \(failed) \(failed == 1 ? "needs" : "need") attention."
        guard notificationsEnabled, !NSApp.isActive, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = failed == 0 ? "Updates installed" : "Some updates didn't install"
        content.body = batchSummary ?? ""
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "batch-\(UUID())", content: content, trigger: nil))
    }

    func requestNotificationPermission() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) { _, _ in }
    }

    /// Each update is mentioned once; silenced apps never.
    private func announceNewUpdates() {
        guard notificationsEnabled else { return }
        let items = Announcer.items(apps: rows.map { ($0.app, $0.status) }, packages: packages, preferences: preferences)
        // With the window in front the list says it all; a banner on top of it is noise.
        let quiet = NSApp.isActive && NSApp.windows.contains { $0.isKeyWindow && $0.isVisible }
        Task { await Announcer.announce(items, quiet: quiet) }
    }

    // MARK: Background agent

    var backgroundChecks: Bool {
        get { SMAppService.agent(plistName: BackgroundCheck.agentPlist).status == .enabled }
        set {
            let service = SMAppService.agent(plistName: BackgroundCheck.agentPlist)
            do {
                if newValue { try service.register() } else { try service.unregister() }
                notices["backgroundChecks"] = service.status == .requiresApproval
                    ? "Allow Uppdatera in System Settings → General → Login Items & Extensions." : nil
            } catch {
                notices["backgroundChecks"] = error.localizedDescription
            }
        }
    }

    // MARK: Uninstall

    /// Moves the app and the chosen leftovers to the Trash, then drops it from the lists.
    func uninstall(_ row: AppRow, leftovers: [URL]) async throws -> [String] {
        var caskToken: String?
        if let cask = await CaskCatalogue.shared.entry(forAppNamed: row.app.fileName), CaskCatalogue.installedToken(cask.token) {
            caskToken = cask.token
        }
        let result = try await Uninstaller.uninstall(row.app, leftovers: leftovers, caskToken: caskToken)
        rows.removeAll { $0.id == row.id }
        failures[row.id] = nil
        notices[row.id] = nil
        queue.removeAll { $0 == row.id }
        saveResults()
        refreshBadge()
        return result.problems
    }

    // MARK: Diagnostics

    func copyDiagnostics(for row: AppRow) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnostics(for: row), forType: .string)
    }

    func diagnostics(for row: AppRow) -> String {
        let me = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        var lines = [
            "Uppdatera diagnostics",
            "Uppdatera \(me) on macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(MachineArch.current)",
            "App: \(row.app.name) (\(row.app.bundleID))",
            "Path: \(row.app.path.path)",
            "Installed: \(row.app.shortVersion ?? "-") (build \(row.app.buildVersion ?? "-"))",
            "Sparkle feed: \(row.app.sparkleFeedURL?.absoluteString ?? "none")",
            "App Store: \(row.app.isAppStore)",
            "Status: \(row.status)",
        ]
        if let update = row.status.update {
            lines.append("Offered: \(update.version) from \(update.source.label), download \(update.downloadURL?.absoluteString ?? "none")")
        }
        if let failure = failures[row.id] {
            lines.append("Install failed\(failure.stage.map { " while \($0.lowercased())" } ?? ""): \(failure.message)")
        }
        lines.append("Trace:")
        lines += row.trace.map { "  - \($0)" }
        return lines.joined(separator: "\n")
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
