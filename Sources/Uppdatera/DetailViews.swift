import SwiftUI
import UppdateraCore
import WebKit

struct AppDetail: View {
    @Environment(AppModel.self) private var model
    let row: AppRow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(16)
            if let failure = model.failures[row.id] { FailureBanner(failure: failure, row: row) }
            if let notice = model.notices[row.id] {
                Label(notice, systemImage: "info.circle").padding(.horizontal, 16).padding(.bottom, 8)
            }
            Divider()
            // Fills the pane, so the header stays at the top even when there are no notes to show.
            notes.frame(maxHeight: .infinity)
        }
    }

    /// Buttons beside the summary when the pane is wide enough, underneath it when it isn't.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 14) {
                icon
                summary
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 8) { actions }
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) { icon; summary }
                HStack(spacing: 8) { actions }
            }
        }
    }

    private var icon: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: row.app.path.path)).resizable().frame(width: 64, height: 64)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.app.name).font(.title2.bold()).lineLimit(2)
            Text(row.app.bundleID).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            if let update = row.status.update {
                // One line when there's room; otherwise the source and date go underneath.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { versions(update); source(update) }
                    VStack(alignment: .leading, spacing: 4) { versions(update); source(update) }
                }
            } else {
                Text("Version \(row.app.displayVersion)").foregroundStyle(.secondary)
            }
            if let reason = model.suppression(for: row) {
                Label(reason, systemImage: "bell.slash").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if let state = model.installing[row.id] {
            InstallProgress(state: state) { model.cancelInstall(row.id) }
        } else if let update = row.status.update {
            // Same word as the row's button; the help says how it will happen.
            Button("Update") { model.install(row) }
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .help(update.source == .appStore || row.app.isAppStore
                      ? "Updates through the App Store (with mas installed, without leaving Uppdatera)"
                      : update.caskToken != nil ? "Runs brew upgrade --cask \(update.caskToken!)"
                      : "Downloads it, checks Apple's notarization and the developer's signature, then installs. The old version goes to the Trash.")
        }
        Menu("More") { AppActions(row: row) }.fixedSize()
    }

    private func versions(_ update: UpdateInfo) -> some View {
        HStack(spacing: 6) {
            Text(row.app.displayVersion).foregroundStyle(.secondary)
            Image(systemName: "arrow.right")
            Text(update.version).fontWeight(.semibold)
        }
        .lineLimit(1).truncationMode(.middle)
    }

    private func source(_ update: UpdateInfo) -> some View {
        HStack(spacing: 6) {
            SourceBadge(text: update.caskToken != nil ? "Homebrew" : update.source.label)
            if let date = update.published {
                Text(date, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                    .help(date.formatted(date: .long, time: .omitted))
            }
        }
        .fixedSize()
    }

    @ViewBuilder private var notes: some View {
        switch row.status.update?.notes {
        case let .html(html)?: WebView(content: .html(html))
        case let .url(url)?: WebView(content: .url(url))
        case let .markdown(text)?:
            ScrollView {
                Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        case let .plain(text)?:
            ScrollView {
                Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        case nil:
            ContentUnavailableView {
                Label(row.status.update == nil ? "No Update" : "No Release Notes", systemImage: "doc.text")
            } description: {
                switch row.status {
                case .updateAvailable: Text("The source didn't include any.")
                case let .unknown(why), let .excluded(why), let .failed(why): Text(why)
                case .pending: Text("Checking…")
                case .upToDate: Text("This app is up to date.")
                }
            } actions: {
                if let page = row.status.update?.pageURL { Button("Open Release Notes") { NSWorkspace.shared.open(page) } }
                Button("Show Check Log") { model.checkLogFor = row.id }
            }
        }
    }
}

/// Every source Uppdatera tried for an app and what each one answered. Opened from the More menu.
struct CheckLog: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: AppRow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How Uppdatera checked \(row.app.name)").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if row.trace.isEmpty { Text("Not checked yet.").foregroundStyle(.secondary) }
                    ForEach(Array(row.trace.enumerated()), id: \.offset) { _, line in
                        Text("· " + line).font(.callout).fontDesign(.monospaced).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 360)
            HStack {
                Button("Copy Diagnostics") { model.copyDiagnostics(for: row) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

/// Confirms an uninstall: the app, plus the leftovers it found in the user's Library to tick.
struct UninstallSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: AppRow
    @State private var appSize: Int64?
    @State private var leftovers: [Uninstaller.Leftover]?
    @State private var chosen = Set<String>()
    @State private var working = false
    @State private var error: String?
    @State private var problems: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(problems == nil ? "Uninstall \(row.app.name)?" : "\(row.app.name) is in the Trash").font(.headline)
            if let problems {
                Text("Some things couldn't be done:").foregroundStyle(.secondary)
                ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.callout) }
            } else {
                list
                Text("Everything goes to the Trash, so you can put it back. Unticked items stay; they can hold your own data.")
                    .font(.caption).foregroundStyle(.secondary)
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout) }
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                if problems != nil {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Move to Trash", role: .destructive) { remove() }.disabled(working || leftovers == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .task {
            let app = row.app
            let (size, found) = await Task.detached { (Uninstaller.size(of: app.path), Uninstaller.leftovers(for: app)) }.value
            appSize = size
            leftovers = found
            chosen = Set(found.filter(\.suggested).map(\.id))
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: .constant(true)) { item(row.app.fileName, place: "Applications", size: appSize) }.disabled(true)
            if let leftovers {
                if leftovers.isEmpty { Text("Nothing else of it in your Library.").font(.callout).foregroundStyle(.secondary) }
                ForEach(leftovers) { leftover in
                    Toggle(isOn: Binding(get: { chosen.contains(leftover.id) },
                                         set: { if $0 { chosen.insert(leftover.id) } else { chosen.remove(leftover.id) } })) {
                        item(leftover.url.lastPathComponent, place: leftover.place, size: leftover.size)
                    }
                    .help(leftover.url.path)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func item(_ name: String, place: String, size: Int64?) -> some View {
        HStack {
            Text(place + "/").foregroundStyle(.secondary) + Text(name)
            Spacer()
            Text(size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                .foregroundStyle(.secondary).monospacedDigit()
        }
        .lineLimit(1).truncationMode(.middle)
    }

    private func remove() {
        working = true
        error = nil
        let urls = (leftovers ?? []).filter { chosen.contains($0.id) }.map(\.url)
        Task {
            do {
                let left = try await model.uninstall(row, leftovers: urls)
                if left.isEmpty { dismiss() } else { problems = left }
            } catch {
                self.error = (error as? InstallError)?.message ?? error.localizedDescription
            }
            working = false
        }
    }
}

struct SourceBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2.weight(.semibold)).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.tint.opacity(0.15), in: Capsule())
    }
}

struct FailureBanner: View {
    @Environment(AppModel.self) private var model
    let failure: Failure
    let row: AppRow

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(failure.message).textSelection(.enabled)
            Spacer()
            if row.status.update != nil, model.installing[row.id] == nil {
                Button("Try Again") { model.install(row) }
            }
            switch failure.remedy {
            case .openAppManagementSettings?:
                Button("Open App Management") { NSWorkspace.shared.open(SystemSettings.appManagement) }
            case let .openPage(url)?:
                Button("Open Download Page") { NSWorkspace.shared.open(url) }
            case nil: EmptyView()
            }
            // Opens a prefilled GitHub issue; nothing is sent until the user submits it there.
            if let url = ProjectLinks.reportInstallFailure(row: row, failure: failure, diagnostics: model.diagnostics(for: row)) {
                Button("Report on GitHub") { NSWorkspace.shared.open(url) }
                    .help("Open a GitHub issue with this error and the app's diagnostics filled in")
            }
            Button("Dismiss") { model.failures[row.id] = nil }
        }
        .padding(12)
        .background(.red.opacity(0.08))
    }
}

struct WebView: NSViewRepresentable {
    enum Content: Equatable { case html(String), url(URL) }
    let content: Content

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = context.coordinator
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        guard context.coordinator.loaded != content else { return }
        context.coordinator.loaded = content
        switch content {
        case let .html(html):
            let page = """
            <html><head><meta name="color-scheme" content="light dark"><style>
            body { font: 13px -apple-system, sans-serif; padding: 8px 16px; line-height: 1.45; }
            a { color: -apple-system-control-accent; } img { max-width: 100%; }
            </style></head><body>\(html)</body></html>
            """
            view.loadHTMLString(page, baseURL: nil)
        case let .url(url):
            view.load(URLRequest(url: url))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: Content?
        // Links in release notes open in the browser, not inside the pane.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("quitWithoutAsking") private var quitWithoutAsking = false

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Checking") {
                Picker("Check for updates", selection: $model.frequency) {
                    ForEach(CheckFrequency.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Check command-line packages (Homebrew, npm, Cargo, uv, pipx, gems)", isOn: $model.checkPackages)
                Toggle("Notify me about new updates, once each", isOn: $model.notificationsEnabled)
                Toggle("Check in the background while Uppdatera is closed", isOn: Binding(get: { model.backgroundChecks }, set: { model.backgroundChecks = $0 }))
                if let note = model.notices["backgroundChecks"] {
                    Text(note).font(.caption).foregroundStyle(.orange)
                }
                Toggle("Open at login (stays in the menu bar)", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                if let problem = model.notices["launchAtLogin"] {
                    Text(problem).font(.caption).foregroundStyle(.red)
                }
            }
            Section("Installing") {
                Picker("Update All installs", selection: $model.updateAllScope) {
                    ForEach(UpdateAllScope.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Ask before quitting open apps", isOn: Binding(get: { !quitWithoutAsking }, set: { quitWithoutAsking = !$0 }))
                Text("Uppdatera installs a download only when Apple has notarized it and it's signed by the same developer as the installed copy. The replaced version goes to the Trash.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open App Management Settings") { NSWorkspace.shared.open(SystemSettings.appManagement) }
            }
            GitHubTokenSection()
            CommunityRulesSection()
            Section("Your Rules") {
                Text("Rules tell Uppdatera where to look for apps it can't find on its own. Yours override the built-in ones and are read on every check.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Edit My Rules…") {
                        if let url = try? RulesStore.createUserFileIfMissing() { NSWorkspace.shared.open(url) }
                    }
                    Button("Show Data Folder") { NSWorkspace.shared.open(Storage.directory) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}
