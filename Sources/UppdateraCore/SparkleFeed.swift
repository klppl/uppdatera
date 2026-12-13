import Foundation

public struct AppcastItem: Sendable, Hashable {
    public var title: String?
    /// `sparkle:version` — compared with `CFBundleVersion`, as Sparkle itself does.
    public var version: String?
    /// `sparkle:shortVersionString` — the version people see.
    public var shortVersion: String?
    public var downloadURL: URL?
    public var releaseNotesURL: URL?
    public var descriptionHTML: String?
    public var minimumSystemVersion: String?
    public var maximumSystemVersion: String?
    /// `sparkle:hardwareRequirements`, e.g. "arm64" for an Apple silicon–only build.
    public var hardwareRequirements: String?
    public var channel: String?
    public var os: String?
    public var published: Date?
    public var isCritical = false

    public var displayVersion: String? { shortVersion ?? version }
}

public enum AppcastParser {
    /// `base`: the feed's address, so relative links ("App-1.2.zip") resolve against it.
    public static func parse(_ data: Data, base: URL? = nil) -> [AppcastItem] {
        let delegate = Delegate()
        delegate.base = base
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    /// The newest item a stable user on this Mac should get: no beta channel, macOS only,
    /// and a minimum system version this Mac meets.
    public static func newestEligible(_ items: [AppcastItem], channel: String? = nil,
                                      osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                                      appleSilicon: Bool = isAppleSilicon) -> AppcastItem? {
        let current = AppVersion("\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)")!
        let eligible = items.filter { item in
            // A named channel is opt-in (betas), except names that just mean the normal release.
            if let c = item.channel?.lowercased(), !c.isEmpty, c != channel?.lowercased(),
               !["stable", "release", "production", "default"].contains(c) { return false }
            if let os = item.os, !os.lowercased().hasPrefix("mac") { return false }
            if let min = item.minimumSystemVersion.flatMap(AppVersion.init), current < min { return false }
            // An update this Mac can't run isn't an update: too new a macOS required, or the wrong chip.
            if let max = item.maximumSystemVersion.flatMap(AppVersion.init), max < current { return false }
            if !appleSilicon, item.hardwareRequirements?.lowercased().contains("arm64") == true { return false }
            return item.downloadURL != nil || item.releaseNotesURL != nil
        }
        return eligible.max { a, b in
            guard let va = (a.version ?? a.shortVersion).flatMap(AppVersion.init) else { return true }
            guard let vb = (b.version ?? b.shortVersion).flatMap(AppVersion.init) else { return false }
            return va < vb
        }
    }

    public static var isAppleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Also true under Rosetta, where the Mac itself is Apple silicon.
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var items: [AppcastItem] = []
        private var current: AppcastItem?
        /// Enclosures inside <sparkle:deltas> are patches against one old build, never the full download.
        private var inDeltas = false
        var base: URL?

        private func link(_ s: String) -> URL? {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return URL(string: trimmed, relativeTo: base)?.absoluteURL
        }
        private var text = ""
        private static let dateFormats: [DateFormatter] = ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss Z", "yyyy-MM-dd'T'HH:mm:ssZ"].map {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = $0
            return f
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            text = ""
            if name == "item" { current = AppcastItem(); return }
            guard current != nil else { return }
            if name == "sparkle:deltas" { inDeltas = true; return }
            if name == "enclosure", !inDeltas {
                if let url = attributes["url"].flatMap(link) {
                    // Some feeds carry several enclosures (delta, other OS); keep the first macOS one.
                    let os = attributes["sparkle:os"]
                    if current!.downloadURL == nil || (os?.hasPrefix("mac") ?? false) {
                        current!.downloadURL = url
                        current!.os = os
                    }
                }
                if let v = attributes["sparkle:version"], current!.version == nil { current!.version = v }
                if let v = attributes["sparkle:shortVersionString"], current!.shortVersion == nil { current!.shortVersion = v }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            text += String(decoding: CDATABlock, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            defer { text = "" }
            guard current != nil else { return }
            switch name {
            case "sparkle:deltas": inDeltas = false
            case "item":
                items.append(current!)
                current = nil
            case "title": current!.title = value
            case "sparkle:version": current!.version = value
            case "sparkle:shortVersionString": current!.shortVersion = value
            case "sparkle:releaseNotesLink", "sparkle:fullReleaseNotesLink":
                if current!.releaseNotesURL == nil { current!.releaseNotesURL = link(value) }
            case "description": if !value.isEmpty { current!.descriptionHTML = value }
            case "sparkle:minimumSystemVersion": current!.minimumSystemVersion = value
            case "sparkle:maximumSystemVersion": current!.maximumSystemVersion = value
            case "sparkle:hardwareRequirements": current!.hardwareRequirements = value
            case "sparkle:channel": current!.channel = value
            case "sparkle:criticalUpdate": current!.isCritical = true
            case "pubDate":
                current!.published = Self.dateFormats.lazy.compactMap { $0.date(from: value) }.first
            default: break
            }
        }
    }
}
