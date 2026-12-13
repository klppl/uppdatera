import Combine
import SwiftUI
import UppdateraCore

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var section: SidebarSection? = .updates
    @State private var selection: Set<String> = []
    @State private var showInspector = false
    @State private var openedInspectorOnce = false
    @State private var search = ""
    @State private var showOnboarding = !UserDefaults.standard.bool(forKey: "onboarded")
    /// Ticks so "Checked 5 minutes ago" doesn't freeze.
    @State private var now = Date()

    var body: some View {
        NavigationSplitView {
            List(selection: $section) {
                SidebarRow(item: .updates)
                SidebarRow(item: .history)
                Section("Library") {
                    SidebarRow(item: .applications)
                    SidebarRow(item: .packages)
                    SidebarRow(item: .noSource)
                }
                Section("Silenced") {
                    SidebarRow(item: .pinned)
                    SidebarRow(item: .ignored)
                }
            }
            .navigationSplitViewColumnWidth(min: 215, ideal: 230)
        } detail: {
            MainList(section: section ?? .updates, selection: $selection, search: search)
                .frame(minWidth: 380)
                .safeAreaInset(edge: .top, spacing: 0) { Banners() }
                .navigationTitle((section ?? .updates).title)
                .navigationSubtitle(model.summary(now: now))
                .inspector(isPresented: $showInspector) {
                    Inspector(selection: selection)
                        .inspectorColumnWidth(min: 300, ideal: 380, max: 560)
                }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search apps and packages")
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { now = $0 }
        .onChange(of: selection) { _, ids in
            // Open the inspector the first time something is picked; after that it stays how you left it.
            if !ids.isEmpty, !openedInspectorOnce { showInspector = true; openedInspectorOnce = true }
        }
        .onChange(of: section) { _, _ in selection = [] }
        .sheet(isPresented: $showOnboarding) { OnboardingView() }
        .sheet(item: Binding(get: { model.checkLogFor.flatMap { id in model.rows.first { $0.id == id } } },
                             set: { model.checkLogFor = $0?.id })) { row in
            CheckLog(row: row)
        }
        .sheet(item: Binding(get: { model.uninstallFor }, set: { model.uninstallFor = $0 })) { row in
            UninstallSheet(row: row)
        }
        .toolbar {
            ToolbarItemGroup {
                if model.isChecking {
                    ProgressView(value: Double(model.checked), total: Double(max(model.toCheck, 1)))
                        .progressViewStyle(.circular).controlSize(.small)
                        .help("Checking \(model.checked) of \(model.toCheck)")
                } else {
                    Button("Check for Updates", systemImage: "arrow.clockwise") { model.checkNow() }
                        .help("Check for updates now (⌘R)")
                }
                if !model.queue.isEmpty {
                    Button("Stop Updating", systemImage: "stop.circle") { model.cancelQueue() }
                        .help("Finish the current update, then stop")
                }
                UpdateAllButton()
                Button(showInspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.right") { showInspector.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .help(showInspector ? "Hide Inspector" : "Show Inspector")
            }
        }
    }
}

/// The window's one primary action, labelled with what it will do.
struct UpdateAllButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let pending = model.pendingIDs().count
        Button {
            model.updateAll()
        } label: {
            Label(pending > 0 ? "Update All (\(pending))" : "Update All", systemImage: "arrow.down.circle.fill")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderedProminent)
        .disabled(pending == 0)
        .help(pending == 0 ? "Nothing to update" : "Install \(pending == 1 ? "1 update" : "\(pending) updates") one at a time (⇧⌘U)")
    }
}

/// Things worth knowing that aren't rows: a broken rules file, how the last Update All went.
struct Banners: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            if let summary = model.batchSummary {
                banner(summary, symbol: summary.contains("attention") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                       tint: summary.contains("attention") ? .orange : .green) { model.batchSummary = nil }
            }
            if let problem = model.rulesProblem {
                banner(problem, symbol: "exclamationmark.triangle.fill", tint: .orange) { model.rulesProblem = nil }
            }
        }
        .animation(.snappy, value: model.batchSummary)
    }

    private func banner(_ text: String, symbol: String, tint: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// One app, one package, or a count with an action for several.
struct Inspector: View {
    @Environment(AppModel.self) private var model
    let selection: Set<String>

    var body: some View {
        if selection.count > 1 {
            let rows = model.rows.filter { selection.contains($0.id) && $0.status.update != nil }
            let pkgs = model.visiblePackages.filter { selection.contains($0.id) }
            ContentUnavailableView {
                Label("\(selection.count) Selected", systemImage: "square.stack")
            } description: {
                Text(rows.count + pkgs.count == 0 ? "None of these have an update." : "")
            } actions: {
                if rows.count + pkgs.count > 0 {
                    Button("Update \(rows.count + pkgs.count)") { model.enqueue(rows.map(\.id) + pkgs.map(\.id)) }
                        .buttonStyle(.borderedProminent)
                }
            }
        } else if let id = selection.first, let row = model.rows.first(where: { $0.id == id }) {
            AppDetail(row: row)
        } else if let id = selection.first, let package = model.packages.first(where: { $0.id == id }) {
            PackageDetail(package: package)
        } else {
            ContentUnavailableView("No Selection", systemImage: "app.dashed",
                                   description: Text("Select an app to see what's in its update and how Uppdatera found it."))
        }
    }
}

struct SidebarRow: View {
    @Environment(AppModel.self) private var model
    let item: SidebarSection

    var body: some View {
        Label(item.title, systemImage: item.symbol)
            .badge(model.count(for: item))
            .tag(item)
    }
}

// MARK: - Main list

struct MainList: View {
    @Environment(AppModel.self) private var model
    let section: SidebarSection
    @Binding var selection: Set<String>
    let search: String

    private func matches(_ texts: String...) -> Bool {
        search.isEmpty || texts.contains { $0.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        switch section {
        case .updates: updatesList
        case .packages: packagesList
        case .history: HistoryList()
        case .applications, .noSource, .pinned, .ignored: appsList
        }
    }

    /// Return updates what's selected, like the default button of a dialog.
    private func updateSelection() -> KeyPress.Result {
        let ids = selection.filter { id in
            model.rows.contains { $0.id == id && $0.status.update != nil } || model.visiblePackages.contains { $0.id == id }
        }
        guard !ids.isEmpty else { return .ignored }
        model.enqueue(Array(ids))
        return .handled
    }

    private var updatesList: some View {
        let apps = model.updates.filter { matches($0.app.name, $0.app.bundleID) }
        let packages = model.checkPackages ? model.visiblePackages.filter { matches($0.name, $0.manager.label) } : []
        return Group {
            if apps.isEmpty && packages.isEmpty {
                if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else if model.isChecking {
                    ContentUnavailableView {
                        Label("Checking for Updates", systemImage: "arrow.triangle.2.circlepath")
                    } description: {
                        ProgressView(value: Double(model.checked), total: Double(max(model.toCheck, 1))).frame(width: 200)
                        Text("\(model.checked) of \(model.toCheck) apps")
                    }
                } else {
                    ContentUnavailableView {
                        Label("Up to Date", systemImage: "checkmark.circle")
                    } description: {
                        Text("Every app Uppdatera can check is on its newest version.")
                    } actions: {
                        Button("Check Again") { model.checkNow() }
                    }
                }
            } else {
                List(selection: $selection) {
                    if !apps.isEmpty {
                        Section {
                            ForEach(apps) { row in
                                AppRowView(row: row).tag(row.id).contextMenu { AppActions(row: row) }
                            }
                        } header: {
                            SectionHeader(title: "Apps", count: apps.count, action: packages.isEmpty ? nil : "Update Apps") { model.updateAll(.applications) }
                        }
                    }
                    if !packages.isEmpty {
                        Section {
                            ForEach(packages) { PackageRowView(package: $0).tag($0.id) }
                        } header: {
                            SectionHeader(title: "Packages", count: packages.count, action: apps.isEmpty ? nil : "Update Packages") { model.updateAll(.packages) }
                        }
                    }
                }
                .animation(.snappy, value: apps.map(\.id) + packages.map(\.id))
                .onKeyPress(.return) { updateSelection() }
            }
        }
    }

    private var appsList: some View {
        let rows = model.rows(for: section).filter { matches($0.app.name, $0.app.bundleID) }
            .sorted { $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending }
        return Group {
            if rows.isEmpty {
                if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    switch section {
                    case .pinned: ContentUnavailableView("No Pinned Apps", systemImage: "pin.slash",
                                                         description: Text("Pin an app to keep it at its current version."))
                    case .ignored: ContentUnavailableView("No Ignored Apps", systemImage: "bell.slash",
                                                          description: Text("Apps you ignore are never checked or mentioned."))
                    case .noSource: ContentUnavailableView("Every App Has a Source", systemImage: "checkmark.circle")
                    default: ContentUnavailableView("No Apps Found", systemImage: "square.grid.2x2",
                                                    description: Text("Uppdatera looks in /Applications and ~/Applications."))
                    }
                }
            } else {
                List(selection: $selection) {
                    if section == .noSource {
                        Label("Uppdatera doesn't know where these apps publish new versions. A rule fixes that: right-click an app and choose Report a Problem to ask for one.",
                              systemImage: "info.circle")
                            .font(.caption).foregroundStyle(.secondary)
                            .selectionDisabled()
                    }
                    if section == .applications {
                        // Grouped by what needs you, so 150 apps read at a glance.
                        let groups: [(String, [AppRow])] = [
                            ("Updates Available", rows.filter { $0.status.update != nil }),
                            ("Couldn't Check", rows.filter { if case .failed = $0.status { true } else { false } }),
                            ("Checking", rows.filter { $0.status == .pending }),
                            ("Up to Date", rows.filter { if case .upToDate = $0.status { true } else { false } }),
                            ("No Update Source", rows.filter { if case .unknown = $0.status { true } else { false } }),
                            ("Not Checked", rows.filter { if case .excluded = $0.status { true } else { false } }),
                        ]
                        ForEach(groups.filter { !$0.1.isEmpty }, id: \.0) { title, items in
                            Section {
                                ForEach(items) { row in
                                    AppRowView(row: row, showsStatus: true).tag(row.id).contextMenu { AppActions(row: row) }
                                }
                            } header: {
                                SectionHeader(title: title, count: items.count, action: nil) {}
                            }
                        }
                    } else {
                        ForEach(rows) { row in
                            AppRowView(row: row, showsStatus: true).tag(row.id).contextMenu { AppActions(row: row) }
                        }
                    }
                }
                .onKeyPress(.return) { updateSelection() }
            }
        }
    }

    private var packagesList: some View {
        let packages = model.visiblePackages.filter { matches($0.name, $0.manager.label) }
        return Group {
            if !model.checkPackages {
                ContentUnavailableView("Package Checks Are Off", systemImage: "shippingbox", description: Text("Turn them on in Settings."))
            } else if packages.isEmpty && model.packageProblems.isEmpty {
                if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ContentUnavailableView(model.isChecking ? "Checking Packages" : "Packages Up to Date", systemImage: "shippingbox",
                                           description: Text(model.packageManagers.isEmpty ? "" : "Checked " + model.packageManagers.map(\.label).joined(separator: ", ")))
                }
            } else {
                List(selection: $selection) {
                    ForEach(PackageManager.allCases) { manager in
                        let items = packages.filter { $0.manager == manager }
                        if !items.isEmpty || model.packageProblems[manager] != nil {
                            Section {
                                if let problem = model.packageProblems[manager] {
                                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                                        .selectionDisabled()
                                }
                                ForEach(items) { PackageRowView(package: $0).tag($0.id) }
                            } header: {
                                SectionHeader(title: manager.label, count: items.count, action: nil) {}
                            }
                        }
                    }
                }
                .onKeyPress(.return) { updateSelection() }
            }
        }
    }
}

struct SectionHeader: View {
    let title: String
    var count: Int? = nil
    let action: String?
    let perform: () -> Void

    var body: some View {
        HStack {
            Text(title)
            if let count { Text("\(count)").foregroundStyle(.tertiary).monospacedDigit() }
            Spacer()
            if let action {
                Button(action, action: perform)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        }
    }
}

// MARK: - Rows

struct AppIcon: View {
    let url: URL
    @ScaledMetric(relativeTo: .body) private var size = 36
    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// "26.9.1 → **26.10.0**", never cut: in a tight row the name and badges give way first,
/// and a pair too long for one line puts the new version on a second.
func versionLine(_ from: String, _ to: String?) -> some View {
    let installed = Text(from).foregroundStyle(.secondary)
    let offered = to.map { Text("→  ").foregroundStyle(.tertiary) + Text($0).fontWeight(.semibold) }
    return ViewThatFits(in: .horizontal) {
        HStack(spacing: 0) {
            installed
            if let offered { Text("  ") + offered }
        }
        .fixedSize()
        VStack(alignment: .leading, spacing: 1) {
            installed
            if let offered { offered }
        }
        .fixedSize()
    }
    .lineLimit(1)
}

/// "Queued", with a way to take it back out of the queue.
struct QueuedLabel: View {
    let remove: () -> Void
    var body: some View {
        HStack(spacing: 4) {
            Text("Queued").font(.caption).foregroundStyle(.secondary)
            Button("Remove from Queue", systemImage: "xmark.circle.fill", action: remove)
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.tertiary)
                .help("Remove from Queue")
        }
    }
}

/// The row's action, a native button: it stays legible on a selected row and follows Increase Contrast.
struct UpdatePill: View {
    let title: String
    var accessibilityName: String? = nil
    let action: () -> Void
    var body: some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(accessibilityName.map { "\(title) \($0)" } ?? title)
    }
}

struct SourcePill: View {
    let text: String
    let symbol: String
    var body: some View {
        // Just the symbol when the row is narrow, never the word broken over several lines.
        ViewThatFits(in: .horizontal) {
            pill(Label(text, systemImage: symbol))
            pill(Label(text, systemImage: symbol).labelStyle(.iconOnly)).help(text)
        }
    }

    private func pill(_ label: some View) -> some View {
        label
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(.quaternary))
            .fixedSize()
    }
}

struct AppRowView: View {
    @Environment(AppModel.self) private var model
    let row: AppRow
    var showsStatus = false

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(url: row.app.path)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.app.name).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 6) {
                    versionLine(row.app.displayVersion, row.status.update?.version).font(.subheadline).monospacedDigit()
                        .help(row.status.update.map { "\(row.app.displayVersion) → \($0.version)" } ?? row.app.displayVersion)
                    if isMajor {
                        Text("Major").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .overlay(Capsule().strokeBorder(.tertiary))
                            .help("A new major version: expect bigger changes, and check that it's still free for you")
                    }
                    if let published = row.status.update?.published {
                        Text(published, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, 4)
        // One element with a label, but no default action: pressing a row (VO-Space, or any
        // accessibility client) must select it, never install. Update is a named action.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAction(named: "Update") { model.install(row) }
    }

    private var isMajor: Bool {
        guard let new = row.status.update.flatMap({ AppVersion($0.version) }), let old = AppVersion(row.app.displayVersion) else { return false }
        return new.major > old.major && !old.looksIncomparable(with: new)
    }

    private var accessibilityText: String {
        var text = row.app.name + ", version " + row.app.displayVersion
        if let update = row.status.update { text += ", update to \(update.version) available" }
        if let state = model.installing[row.id] { text += ", \(state.stage)" }
        if model.failures[row.id] != nil { text += ", update failed" }
        return text
    }

    @ViewBuilder private var trailing: some View {
        if let state = model.installing[row.id] {
            InstallProgress(state: state) { model.cancelInstall(row.id) }
        } else if let failure = model.failures[row.id] {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    .help(failure.message)
                    .accessibilityLabel("Failed: \(failure.message)")
                if row.status.update != nil {
                    UpdatePill(title: "Try Again", accessibilityName: row.app.name) { model.install(row) }
                }
            }
        } else if let reason = model.suppression(for: row) {
            Text(reason).font(.caption).foregroundStyle(.secondary)
        } else if let update = row.status.update {
            HStack(spacing: 8) {
                if update.source == .appStore || row.app.isAppStore {
                    SourcePill(text: "App Store", symbol: "apple.logo")
                } else if update.caskToken != nil {
                    SourcePill(text: "Homebrew", symbol: "mug")
                }
                if model.queue.contains(row.id) {
                    QueuedLabel { model.cancelInstall(row.id) }
                } else {
                    UpdatePill(title: "Update", accessibilityName: row.app.name) { model.install(row) }
                        .help(update.source == .appStore || row.app.isAppStore ? "Updates through the App Store" : "Download, check its signature and install")
                }
            }
        } else if showsStatus {
            statusText.font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder private var statusText: some View {
        switch row.status {
        case .pending: Text("Checking…")
        case .upToDate: Label("Up to date", systemImage: "checkmark").labelStyle(.titleOnly)
        case let .unknown(why), let .excluded(why), let .failed(why): Text(why).help(why)
        case .updateAvailable: EmptyView()
        }
    }
}

struct InstallProgress: View {
    let state: InstallState
    /// Offered only while stopping is safe; once the app is being quit or replaced, it finishes.
    var onCancel: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 6) {
            if let f = state.fraction, f > 0 {
                ProgressView(value: f).frame(width: 60)
                Text(f, format: .percent.precision(.fractionLength(0))).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(state.stage).font(.caption).foregroundStyle(.secondary)
            if let onCancel, AppModel.cancellableStages.contains(state.stage) {
                Button("Cancel", systemImage: "xmark.circle.fill", action: onCancel)
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Stop this update. Nothing has been changed yet.")
            }
        }
    }
}

struct AppActions: View {
    @Environment(AppModel.self) private var model
    let row: AppRow

    var body: some View {
        let id = row.app.bundleID
        let pref = model.preferences[id] ?? UpdatePreference()
        if let update = row.status.update {
            Button("Update to \(update.version)") { model.install(row) }
            Button("Ignore This Version") { model.updatePreference(id) { $0.skippedVersion = update.version } }
        }
        Divider()
        Button(pref.pinned ? "Unpin" : "Pin at Current Version") { model.updatePreference(id) { $0.pinned.toggle() } }
        if let major = AppVersion(row.app.displayVersion)?.major {
            Button(pref.heldMajor.map { "Stop Holding at \($0).x" } ?? "Hold at \(major).x") {
                model.updatePreference(id) { $0.heldMajor = $0.heldMajor == nil ? major : nil }
            }
        }
        Button(pref.ignored ? "Stop Ignoring \(row.app.name)" : "Ignore \(row.app.name)") { model.updatePreference(id) { $0.ignored.toggle() } }
        if !pref.isEmpty {
            Button("Reset Preferences") { model.resetPreference(id) }
        }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([row.app.path]) }
        if let page = row.status.update?.pageURL {
            Button("Open Release Notes") { NSWorkspace.shared.open(page) }
        }
        Button("Show Check Log") { model.checkLogFor = row.id }
        Button("Copy Diagnostics") { model.copyDiagnostics(for: row) }
        if let url = ProjectLinks.reportProblem(app: row.app, diagnostics: model.diagnostics(for: row)) {
            Button("Report a Problem…") { NSWorkspace.shared.open(url) }
        }
        if Uninstaller.canUninstall(row.app) {
            Divider()
            Button("Uninstall \(row.app.name)…", role: .destructive) { model.uninstallFor = row }
        }
    }
}

/// Links into the project's GitHub repository, set at build time with REPO=owner/name.
enum ProjectLinks {
    static var repo: String? {
        (Bundle.main.object(forInfoDictionaryKey: "UppdateraRepo") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Opens the "An app is wrong" issue form with the app and its diagnostics filled in.
    /// Nothing is sent until the user submits the form on GitHub.
    static func reportProblem(app: InstalledApp, diagnostics: String) -> URL? {
        issue(template: "app-wrong.yml", title: "\(app.name): ", fields: [
            "app": "\(app.name) (\(app.bundleID))",
            "diagnostics": diagnostics,
        ])
    }

    /// Opens the "An update fails to install" form with the step, the error and diagnostics filled in.
    static func reportInstallFailure(row: AppRow, failure: Failure, diagnostics: String) -> URL? {
        let offered = row.status.update?.version
        let step = failure.stage.map { " while \($0.lowercased())" } ?? ""
        return issue(template: "install-failed.yml",
                     title: "\(row.app.name): update\(offered.map { " to \($0)" } ?? "") failed\(step)",
                     fields: [
                         "app": "\(row.app.name) (\(row.app.bundleID))",
                         "update": "\(row.app.displayVersion) → \(offered ?? "?")",
                         "error": (failure.stage.map { "\($0): " } ?? "") + failure.message,
                         "diagnostics": diagnostics,
                     ])
    }

    private static func issue(template: String, title: String, fields: [String: String]) -> URL? {
        guard let repo, var components = URLComponents(string: "https://github.com/\(repo)/issues/new") else { return nil }
        components.queryItems = [URLQueryItem(name: "template", value: template), URLQueryItem(name: "title", value: title)]
            // GitHub refuses very long addresses; the trace is the useful part.
            + fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: String($0.value.prefix(5000))) }
        return components.url
    }

    static var reportMissingApp: URL? {
        repo.flatMap { URL(string: "https://github.com/\($0)/issues/new?template=missing-app.yml") }
    }
}

struct PackageRowView: View {
    @Environment(AppModel.self) private var model
    let package: PackageUpdate
    @ScaledMetric(relativeTo: .body) private var iconSize = 36

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox.fill")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: iconSize, height: iconSize)
                .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(package.name).font(.body.weight(.medium).monospaced())
                versionLine(package.installed, package.latest).font(.subheadline).monospacedDigit()
                if let failure = model.failures[package.id] {
                    Text(failure.message).font(.caption2).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                }
            }
            Spacer()
            if let state = model.installing[package.id] {
                InstallProgress(state: state)
            } else {
                SourcePill(text: package.manager.label, symbol: "terminal")
                if model.queue.contains(package.id) {
                    QueuedLabel { model.cancelInstall(package.id) }
                } else {
                    UpdatePill(title: model.failures[package.id] == nil ? "Update" : "Try Again", accessibilityName: package.name) { model.upgrade(package) }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(package.name), \(package.manager.label), \(package.installed), update to \(package.latest) available")
        .accessibilityAction(named: "Update") { model.upgrade(package) }
        .contextMenu {
            Button("Ignore This Version") { model.updatePreference(package.id) { $0.skippedVersion = package.latest } }
            Button("Ignore \(package.name)") { model.updatePreference(package.id) { $0.ignored = true } }
            Button("Copy Upgrade Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(package.manager.upgradeCommand(package.name), forType: .string)
            }
        }
    }
}

// MARK: - History

struct HistoryList: View {
    @Environment(AppModel.self) private var model

    /// Revert while the replaced copy is still in the Trash; progress or the reason otherwise.
    private func row(for entry: HistoryEntry) -> AppRow? {
        model.rows.first { $0.app.bundleID == entry.identifier }
    }

    /// Only the newest update of an app that's still on that version: going back further skips steps.
    private func canRevert(_ entry: HistoryEntry) -> Bool {
        guard entry.revertibleCopy != nil, let row = row(for: entry), row.app.displayVersion == entry.to else { return false }
        return model.history.first { $0.identifier == entry.identifier }?.id == entry.id
    }

    @ViewBuilder private func revertControl(_ entry: HistoryEntry) -> some View {
        let row = row(for: entry)
        if entry.reverted == true {
            Text("Reverted").font(.caption).foregroundStyle(.secondary)
        } else if let row, let state = model.installing[row.id], canRevert(entry) {
            InstallProgress(state: state)
        } else if let row, let failure = model.failures[row.id], failure.stage == "Reverting", canRevert(entry) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                .help(failure.message).accessibilityLabel("Revert failed: \(failure.message)")
            revertButton(entry)
        } else if canRevert(entry) {
            revertButton(entry)
        }
    }

    private func revertButton(_ entry: HistoryEntry) -> some View {
        Button("Revert…") { model.revert(entry) }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
            .help("Put back version \(entry.from) from the Trash. Version \(entry.to) goes to the Trash.")
            .accessibilityLabel("Revert \(entry.name) to \(entry.from)")
    }

    var body: some View {
        if model.history.isEmpty {
            ContentUnavailableView("No Updates Yet", systemImage: "clock",
                                   description: Text("Apps and packages you update with Uppdatera appear here for 90 days."))
        } else {
            List(model.history) { entry in
                HStack(spacing: 12) {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.identifier) {
                        AppIcon(url: url)
                    } else {
                        Image(systemName: "shippingbox.fill").foregroundStyle(.secondary).frame(width: 36, height: 36)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.name).font(.body.weight(.medium))
                        versionLine(entry.from, entry.to).font(.subheadline).monospacedDigit()
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(entry.date, format: .relative(presentation: .named)).font(.caption)
                            .help(entry.date.formatted(date: .complete, time: .shortened))
                        Text(entry.via).font(.caption).foregroundStyle(.secondary)
                    }
                    revertControl(entry)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .contain)
                .contextMenu {
                    if canRevert(entry) {
                        Button("Revert to \(entry.from)…") { model.revert(entry) }
                    }
                    if let copy = entry.revertibleCopy {
                        Button("Show Version \(entry.from) in Finder") { NSWorkspace.shared.activateFileViewerSelecting([copy]) }
                    }
                }
            }
        }
    }
}

// MARK: - Package detail

struct PackageDetail: View {
    @Environment(AppModel.self) private var model
    let package: PackageUpdate

    var body: some View {
        let command = package.manager.upgradeCommand(package.name)
        Form {
            Section {
                LabeledContent("Manager", value: package.manager.label)
                LabeledContent("Installed", value: package.installed)
                LabeledContent("Available", value: package.latest)
            } header: {
                Text(package.name).font(.title2.bold().monospaced()).textCase(nil).foregroundStyle(.primary)
            }
            if let failure = model.failures[package.id] {
                Section("Last Attempt Failed") {
                    Text(failure.message).font(.callout.monospaced()).textSelection(.enabled).foregroundStyle(.red)
                }
            }
            Section("Command") {
                HStack {
                    Text(command).font(.callout.monospaced()).textSelection(.enabled)
                    Spacer()
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy Command")
                }
            }
            Section {
                if let state = model.installing[package.id] {
                    InstallProgress(state: state)
                } else {
                    Button(model.failures[package.id] == nil ? "Update to \(package.latest)" : "Try Again") { model.upgrade(package) }
                        .buttonStyle(.borderedProminent)
                }
                Button("Ignore This Version") { model.updatePreference(package.id) { $0.skippedVersion = package.latest } }
                Button("Ignore \(package.name)") { model.updatePreference(package.id) { $0.ignored = true } }
            }
        }
        .formStyle(.grouped)
    }
}
