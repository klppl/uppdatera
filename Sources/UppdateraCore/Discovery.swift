import Foundation

/// Update sources an app carries inside itself, found without a rule: an electron-updater config
/// (`Contents/Resources/app-update.yml`) or a Sparkle feed address compiled into the executable
/// instead of written in Info.plist.
public enum Discovery {
    public enum Found: Sendable, Equatable {
        /// electron-updater, `provider: github`.
        case github(repo: String)
        /// electron-updater, `provider: generic`: the vendor's `latest-mac.yml`.
        case electronFeed(URL)
        /// A Sparkle appcast address found in the app's executable.
        case sparkleFeed(URL)

        public var label: String {
            switch self {
            case let .github(repo): "the app's updater config (GitHub \(repo))"
            case let .electronFeed(url): "the app's updater config (\(url.host ?? url.absoluteString))"
            case let .sparkleFeed(url): "a Sparkle feed inside the app (\(url.host ?? url.absoluteString))"
            }
        }
    }

    /// Reading an executable is cheap but not free; the answer only changes with the app's version.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: Found?] = [:]
        func value(_ key: String, _ make: () -> Found?) -> Found? {
            lock.lock()
            if let hit = entries[key] { lock.unlock(); return hit }
            lock.unlock()
            let found = make()
            lock.lock(); entries[key] = found; lock.unlock()
            return found
        }
    }
    private static let cache = Cache()

    public static func source(for app: InstalledApp, appleSilicon: Bool = AppcastParser.isAppleSilicon) -> Found? {
        cache.value("\(app.path.path)@\(app.displayVersion)@\(app.buildVersion ?? "")") {
            let config = app.path.appendingPathComponent("Contents/Resources/app-update.yml")
            if let text = try? String(contentsOf: config, encoding: .utf8), let found = electronConfig(text) {
                return found
            }
            guard let executable = executableURL(of: app),
                  let data = try? Data(contentsOf: executable, options: .alwaysMapped),
                  data.count < 400_000_000 else { return nil }
            return pickStableFeed(feedsInBinary(data), appleSilicon: appleSilicon).map(Found.sparkleFeed)
        }
    }

    static func executableURL(of app: InstalledApp) -> URL? {
        let info = NSDictionary(contentsOf: app.path.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        guard let name = info?["CFBundleExecutable"] as? String else { return nil }
        return app.path.appendingPathComponent("Contents/MacOS/\(name)")
    }

    // MARK: electron-updater

    /// Top-level `key: value` pairs; enough for app-update.yml and latest-mac.yml.
    static func yamlScalars(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix(" ") && !line.hasPrefix("-") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = unquote(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            out[key] = value
        }
        return out
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2, let first = s.first, let last = s.last, first == last, first == "'" || first == "\"" else { return s }
        return String(s.dropFirst().dropLast())
    }

    static func electronConfig(_ text: String) -> Found? {
        let keys = yamlScalars(text)
        switch keys["provider"] {
        case "github":
            guard let owner = keys["owner"], let repo = keys["repo"], !owner.isEmpty, !repo.isEmpty else { return nil }
            return .github(repo: "\(owner)/\(repo)")
        case "generic":
            guard let base = keys["url"], !base.isEmpty, var url = URL(string: base), url.scheme == "https" else { return nil }
            if !url.absoluteString.hasSuffix("/") { url = URL(string: url.absoluteString + "/")! }
            return .electronFeed(URL(string: "latest-mac.yml", relativeTo: url)!.absoluteURL)
        default:
            return nil
        }
    }

    public struct ElectronRelease: Sendable, Equatable {
        public let version: String
        public let downloadURL: URL?
        public let published: Date?
    }

    /// The vendor's `latest-mac.yml`: version, the files (relative to the feed), release date.
    public static func parseLatestMac(_ text: String, feed: URL) -> ElectronRelease? {
        let keys = yamlScalars(text)
        guard let version = keys["version"], !version.isEmpty else { return nil }
        var files: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for prefix in ["- url:", "url:"] where trimmed.hasPrefix(prefix) {
                files.append(unquote(trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)))
            }
        }
        if let path = keys["path"], !files.contains(path) { files.append(path) }
        let assets = files.compactMap { name in URL(string: name, relativeTo: feed).map { (name, $0.absoluteURL) } }
        let date = keys["releaseDate"].flatMap { value -> Date? in
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        }
        return ElectronRelease(version: version, downloadURL: GitHubReleases.pickAsset(assets, pattern: nil), published: date)
    }

    // MARK: Sparkle feeds in the executable

    /// Every `https://…` string in the binary that looks like an appcast.
    static func feedsInBinary(_ data: Data) -> [String] {
        let marker = Data("https://".utf8)
        var found: [String] = []
        var seen = Set<String>()
        var start = data.startIndex
        while let range = data.range(of: marker, in: start..<data.endIndex) {
            var end = range.upperBound
            while end < data.endIndex, end - range.lowerBound < 512 {
                let byte = data[end]
                // Printable ASCII, minus what can't be in an address or ends a string literal.
                guard byte > 0x20, byte < 0x7F, ![0x22, 0x27, 0x3C, 0x3E, 0x5C, 0x60].contains(byte) else { break }
                end += 1
            }
            let text = String(decoding: data[range.lowerBound..<end], as: UTF8.self)
            let lower = text.lowercased()
            if lower.contains("appcast") || (lower.contains(".xml") && (lower.contains("sparkle") || lower.contains("update"))),
               URL(string: text)?.host != nil, seen.insert(text).inserted {
                found.append(text)
            }
            start = range.upperBound
        }
        return found
    }

    private static let devChannels = ["beta", "unstable", "nightly", "candidate", "alpha", "preview", "canary", "insider",
                                      "/dev/", "-dev", "/rc", "-rc", "testing", "staging", "internal"]

    /// A stable feed for this Mac, or nil when the choice isn't clear: no guessing between channels.
    static func pickStableFeed(_ candidates: [String], appleSilicon: Bool) -> URL? {
        var feeds = candidates.filter { url in
            let l = url.lowercased()
            if devChannels.contains(where: l.contains) { return false }
            if !appleSilicon && (l.contains("arm64") || l.contains("aarch64")) { return false }
            if appleSilicon && (l.contains("x86_64") || l.contains("/x64/") || l.contains("intel")) { return false }
            return true
        }
        if feeds.count > 1, let stable = feeds.first(where: { $0.lowercased().contains("stable") || $0.lowercased().contains("release") }) {
            feeds = [stable]
        }
        guard feeds.count == 1 else { return nil }
        return URL(string: feeds[0])
    }
}
