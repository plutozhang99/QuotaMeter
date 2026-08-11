import SwiftUI
import AppKit
import WidgetKit
import ServiceManagement
import QuotaMeterDomain
import QuotaMeterAppCore

@MainActor
final class QuotaMeterLifecycleDelegate: NSObject, NSApplicationDelegate {
    var onLaunch: (() async -> Void)?
    var onShutdown: (() async -> Void)?
    private enum TerminationState { case idle, pending, safe }
    private var terminationState = TerminationState.idle
    private var launchTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard case .idle = terminationState else { return }
        launchTask = Task { await onLaunch?() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch terminationState {
        case .safe: return .terminateNow
        case .pending: return .terminateLater
        case .idle:
            guard let onShutdown else { return .terminateNow }
            terminationState = .pending
            let launchTask = self.launchTask
            self.launchTask = nil
            launchTask?.cancel()
            Task {
                _ = await launchTask?.result
                await onShutdown()
                terminationState = .safe
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }
}

@main
struct QuotaMeterApp: App {
    @NSApplicationDelegateAdaptor(QuotaMeterLifecycleDelegate.self) private var lifecycleDelegate
    @State private var model: AppModel

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        lifecycleDelegate.onLaunch = { [weak model] in await model?.applicationDidLaunch() }
        lifecycleDelegate.onShutdown = { [weak model] in await model?.shutdown() }
    }

    var body: some Scene {
        MenuBarExtra("QuotaMeter", systemImage: "gauge.with.dots.needle.50percent") {
            MenuContent(model: model)
                .task { await model.load() }
        }
        Settings {
            SettingsView(model: model)
                .task { await model.load() }
        }
    }
}

private struct MenuContent: View {
    @Bindable var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("QuotaMeter").font(.headline)
                Spacer()
                if !model.refreshing.isEmpty { ProgressView().controlSize(.small).accessibilityLabel("Refresh in progress") }
            }
            if model.isLoading { ProgressView("Loading…") }
            else if model.instances.isEmpty { Label("No providers configured", systemImage: "tray") }
            else {
                ForEach(model.instances) { instance in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Label(instance.displayName, systemImage: model.status(for: instance).symbol)
                            Spacer()
                            Button { model.toggleRefresh(instance.id) } label: {
                                Image(systemName: model.refreshing.contains(instance.id) ? "xmark.circle" : "arrow.clockwise")
                            }
                            .buttonStyle(.plain)
                            .disabled(!model.refreshing.contains(instance.id) && !model.refreshAvailability(for: instance).canRefresh)
                            .accessibilityLabel(model.refreshing.contains(instance.id) ? "Cancel refresh for \(instance.displayName)" : "Refresh \(instance.displayName)")
                        }
                        ForEach(instance.latestSnapshot?.metrics.prefix(2) ?? []) { metric in
                            Text("\(metric.label): \(metric.value.summary)").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(model.status(for: instance).text).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let message = model.message { Label(message, systemImage: "exclamationmark.triangle").font(.caption) }
            Divider()
            Button("Refresh All") { Task { await model.refreshAll() } }.disabled(model.refreshableInstances.isEmpty)
            SettingsLink { Text("Settings…") }
            Button("Quit") { model.quit() }
        }
        .padding().frame(width: 310)
    }
}

private struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var editing: ProviderInstance?
    @State private var deleting: ProviderInstance?
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Provider Instances").font(.title2).bold()
                Spacer()
                Button("Add Provider", systemImage: "plus") { adding = true }
            }
            if model.isLoading { ProgressView("Loading settings…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let message = model.loadError {
                ContentUnavailableView("Settings unavailable", systemImage: "exclamationmark.triangle", description: Text(message))
            } else if model.instances.isEmpty {
                ContentUnavailableView("No providers", systemImage: "gauge", description: Text("Add DeepSeek, Kimi, or a generic HTTPS JSON endpoint."))
            } else {
                List(model.instances) { instance in
                    HStack(spacing: 12) {
                        Label(model.status(for: instance).text, systemImage: model.status(for: instance).symbol)
                            .frame(width: 155, alignment: .leading)
                        VStack(alignment: .leading) {
                            Text(instance.displayName).font(.headline)
                            Text(instance.providerID).font(.caption).foregroundStyle(.secondary)
                            ForEach(instance.latestSnapshot?.metrics ?? []) { metric in
                                Text("\(metric.label): \(metric.value.summary)").font(.caption)
                            }
                        }
                        Spacer()
                        Toggle("Widget", isOn: Binding(
                            get: { model.widgetIDs.contains(instance.id) },
                            set: { selected in Task { await model.setWidget(instance.id, selected: selected) } }
                        )).toggleStyle(.checkbox)
                        Button(model.refreshing.contains(instance.id) ? "Cancel" : "Refresh") { model.toggleRefresh(instance.id) }
                            .disabled(!model.refreshing.contains(instance.id) && !model.refreshAvailability(for: instance).canRefresh)
                            .help(model.refreshAvailability(for: instance).reason ?? "Refresh now")
                        Button("Edit") { editing = instance }
                        Button("Delete", role: .destructive) { deleting = instance }
                    }
                    .padding(.vertical, 5)
                }
            }
            Divider()
            Toggle("Launch at login", isOn: Binding(
                get: { model.launchAtLogin },
                set: { value in Task { await model.setLaunchAtLogin(value) } }
            ))
            Text("API keys are stored as plaintext in the local App Group settings.json file. They are never displayed here after saving.")
                .font(.caption).foregroundStyle(.orange)
                .accessibilityLabel("Warning: API keys are stored as plaintext in the local settings file")
            if let message = model.message { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
        }
        .padding().frame(minWidth: 800, minHeight: 480)
        .sheet(isPresented: $adding) { ProviderEditor(model: model, existing: nil) }
        .sheet(item: $editing) { ProviderEditor(model: model, existing: $0) }
        .alert("Delete provider?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { instance in
            Button("Delete", role: .destructive) { deleting = nil; Task { await model.delete(instance.id) } }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { instance in
            Text("This permanently removes \(instance.displayName) and its saved readings.")
        }
    }
}

private struct ProviderEditor: View {
    enum Choice: String, CaseIterable, Identifiable {
        case deepSeek = "DeepSeek", kimiChina = "Kimi China", kimiGlobal = "Kimi Global", generic = "Generic HTTPS JSON"
        var id: String { rawValue }
    }
    enum KeyAction: String, CaseIterable { case preserve = "Keep existing", replace = "Replace", clear = "Clear" }

    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    let existing: ProviderInstance?
    @State private var choice: Choice
    @State private var displayName: String
    @State private var configurationName = "Balance"
    @State private var keyAction: KeyAction
    @State private var apiKey = ""
    @State private var url = "https://"
    @State private var method = ProviderHTTPMethod.get
    @State private var credentialHeader = "Authorization"
    @State private var credentialPrefix = "Bearer "
    @State private var headers = ""
    @State private var requestBody = ""
    @State private var valuePath = "$.value"
    @State private var unit = "credits"
    @State private var unitPath = ""
    @State private var currency = ""
    @State private var currencyPath = ""
    @State private var resetPath = ""
    @State private var responseLimit = "1048576"
    @State private var errorMessage: String?
    @State private var saving = false

    init(model: AppModel, existing: ProviderInstance?) {
        self.model = model; self.existing = existing
        let selected: Choice
        switch existing?.configuration {
        case .preset(.deepSeek): selected = .deepSeek
        case .preset(.kimiChina): selected = .kimiChina
        case .preset(.kimiGlobal): selected = .kimiGlobal
        case .generic: selected = .generic
        case nil: selected = .deepSeek
        }
        _choice = State(initialValue: selected)
        _displayName = State(initialValue: existing?.displayName ?? "")
        _keyAction = State(initialValue: existing == nil ? .replace : .preserve)
        if case let .generic(configuration) = existing?.configuration {
            _configurationName = State(initialValue: configuration.name)
            _url = State(initialValue: configuration.url.absoluteString)
            _method = State(initialValue: configuration.method)
            _credentialHeader = State(initialValue: configuration.credentialHeader)
            _credentialPrefix = State(initialValue: configuration.credentialPrefix)
            _headers = State(initialValue: configuration.headers.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "\n"))
            _requestBody = State(initialValue: configuration.jsonBody.map { String(decoding: $0, as: UTF8.self) } ?? "")
            _valuePath = State(initialValue: configuration.valuePath)
            _unit = State(initialValue: configuration.unit ?? "")
            _unitPath = State(initialValue: configuration.unitPath ?? "")
            _currency = State(initialValue: configuration.currency ?? "")
            _currencyPath = State(initialValue: configuration.currencyPath ?? "")
            _resetPath = State(initialValue: configuration.resetPath ?? "")
            _responseLimit = State(initialValue: String(configuration.maximumResponseBytes))
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text(existing == nil ? "Add Provider" : "Edit Provider").font(.title2).bold()
            Form {
                Picker("Provider", selection: $choice) { ForEach(Choice.allCases) { Text($0.rawValue).tag($0) } }
                TextField("Display name", text: $displayName)
                Section("Credential") {
                    if existing != nil {
                        Picker("API key action", selection: $keyAction) { ForEach(KeyAction.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                            .pickerStyle(.segmented)
                    }
                    if keyAction == .replace {
                        SecureField("API key", text: $apiKey)
                            .accessibilityLabel("New API key")
                        Text("The existing key is never prefilled or exposed.").font(.caption).foregroundStyle(.secondary)
                    } else if keyAction == .clear {
                        Label("Saving will remove the credential; refresh will be unavailable.", systemImage: "exclamationmark.triangle")
                    }
                    Text("Stored locally as plaintext in settings.json.").font(.caption).foregroundStyle(.orange)
                    if credentialBoundaryChanged {
                        Label("The credential destination changed. Choose Replace or Clear; the existing key cannot be reused.", systemImage: "lock.trianglebadge.exclamationmark")
                            .foregroundStyle(.orange)
                    }
                }
                if choice == .generic { genericFields }
            }
            if let errorMessage { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.disabled(saving)
                Button("Save") { saving = true; Task { await save() } }.keyboardShortcut(.defaultAction).disabled(saving)
            }
        }
        .padding()
        .frame(minWidth: 610, idealWidth: 680, minHeight: 350, idealHeight: choice == .generic ? 720 : 350)
        .interactiveDismissDisabled(saving)
    }

    private var genericFields: some View {
        Group {
            Section("Request") {
                TextField("Mapping label", text: $configurationName)
                TextField("HTTPS URL", text: $url)
                Picker("Method", selection: $method) { Text("GET").tag(ProviderHTTPMethod.get); Text("POST").tag(ProviderHTTPMethod.post) }.pickerStyle(.segmented)
                TextField("Credential header", text: $credentialHeader)
                TextField("Credential prefix", text: $credentialPrefix)
                TextField("Static headers (one Name: Value per line)", text: $headers, axis: .vertical).lineLimit(2...4)
                if method == .post { TextField("Optional JSON body (maximum 16 KiB)", text: $requestBody, axis: .vertical).lineLimit(2...5) }
                TextField("Response byte limit (1–1048576)", text: $responseLimit)
                Text("The URL query, static headers, and request body are persisted in plaintext and may expose secrets. Keep secrets in the API key field.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Section("Response mapping (JSONPath-lite)") {
                TextField("Value path", text: $valuePath)
                TextField("Unit literal", text: $unit)
                TextField("Or unit path", text: $unitPath)
                TextField("Optional currency literal", text: $currency)
                TextField("Or currency path", text: $currencyPath)
                TextField("Optional reset path", text: $resetPath)
            }
        }
    }

    private var credentialBoundaryChanged: Bool {
        guard keyAction == .preserve, let existing, let candidate = try? makeConfiguration() else { return false }
        return !ProviderInstancePolicy.canPreserveCredential(from: existing.configuration, to: candidate)
    }

    @MainActor private func save() async {
        errorMessage = nil
        defer { saving = false }
        do {
            let configuration = try makeConfiguration()
            let credential: CredentialEdit = switch keyAction {
            case .preserve: .preserve
            case .replace: .replace(apiKey)
            case .clear: .clear
            }
            try await model.save(.init(id: existing?.id, displayName: displayName, configuration: configuration, credential: credential))
            dismiss()
        } catch { errorMessage = AppModel.safeMessage(error) }
    }

    private func makeConfiguration() throws -> ProviderConfiguration {
        switch choice {
        case .deepSeek: return .preset(.deepSeek)
        case .kimiChina: return .preset(.kimiChina)
        case .kimiGlobal: return .preset(.kimiGlobal)
        case .generic:
            guard let endpoint = URL(string: url), let maximum = Int(responseLimit) else { throw ProviderInstanceManagerError.invalidConfiguration }
            var parsedHeaders: [String: String] = [:]
            for line in headers.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { throw ProviderInstanceManagerError.invalidConfiguration }
                let name = parts[0].trimmingCharacters(in: .whitespaces)
                guard !parsedHeaders.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { throw ProviderInstanceManagerError.invalidConfiguration }
                parsedHeaders[name] = parts[1]
            }
            let data = method == .post && !requestBody.isEmpty ? Data(requestBody.utf8) : nil
            let generic = GenericProviderConfiguration(name: configurationName, url: endpoint, method: method, jsonBody: data,
                headers: parsedHeaders, credentialHeader: credentialHeader, credentialPrefix: credentialPrefix,
                valuePath: valuePath, unit: unit.nilIfBlank, unitPath: unitPath.nilIfBlank,
                currency: currency.nilIfBlank, currencyPath: currencyPath.nilIfBlank,
                resetPath: resetPath.nilIfBlank, maximumResponseBytes: maximum)
            do { _ = try AdapterRegistry().adapter(for: .generic(generic)) }
            catch { throw ProviderInstanceManagerError.invalidConfiguration }
            return .generic(generic)
        }
    }
}

struct MainAppLoginService: LaunchAtLoginServicing {
    func isEnabled() async -> Bool { SMAppService.mainApp.status == .enabled }
    func setEnabled(_ enabled: Bool) async throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try await SMAppService.mainApp.unregister() }
    }
}

@MainActor @Observable
final class AppModel {
    struct Presentation { let text: String; let symbol: String }
    var document = SettingsDocument()
    var isLoading = false
    var loadError: String?
    var message: String?
    var refreshing = Set<UUID>()
    var launchAtLogin = false
    private var shuttingDown = false

    private let store: AtomicSettingsStore?
    private let manager: ProviderInstanceManager?
    private let coordinator: RefreshCoordinator?
    private let refreshLifecycle: AutomaticRefreshApplicationLifecycle?
    private let loginCoordinator: LaunchAtLoginCoordinator?
    private var lifecycleObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    var instances: [ProviderInstance] { document.instances }
    var refreshableInstances: [ProviderInstance] { instances.filter { refreshAvailability(for: $0).canRefresh } }
    var widgetIDs: Set<UUID> { Set(document.widget.selectedInstanceIDs) }

    func refreshAvailability(for instance: ProviderInstance) -> RefreshAvailability {
        ProviderInstancePolicy.refreshAvailability(for: instance)
    }

    init() {
        guard let url = try? SettingsLocation.appGroupURL() else {
            store = nil; manager = nil; coordinator = nil; refreshLifecycle = nil; loginCoordinator = nil; return
        }
        let store = AtomicSettingsStore(fileURL: url)
        let registry = AdapterRegistry()
        let client = URLSessionHTTPClient()
        let coordinator = RefreshCoordinator(store: store, registry: registry, client: client)
        self.store = store
        self.manager = ProviderInstanceManager(store: store, registry: registry)
        self.coordinator = coordinator
        let scheduler = AutomaticRefreshScheduler(store: store, coordinator: coordinator)
        self.refreshLifecycle = AutomaticRefreshApplicationLifecycle(scheduler: scheduler)
        self.loginCoordinator = LaunchAtLoginCoordinator(store: store, service: MainAppLoginService())

        let center = NotificationCenter.default
        lifecycleObservers.append((center, center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshLifecycle?.catchUp() }
        }))
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        lifecycleObservers.append((workspaceCenter, workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshLifecycle?.catchUp() }
        }))
    }

    /// Unconditional app-delegate launch path; it does not depend on either
    /// SwiftUI scene being presented and therefore also runs for launch-at-login.
    fileprivate func applicationDidLaunch() async {
        guard !shuttingDown, !Task.isCancelled else { return }
        await refreshLifecycle?.launch { [weak self] _ in
            await self?.automaticRefreshCompleted()
        }
        guard !shuttingDown, !Task.isCancelled else { return }
        await load()
    }

    private func automaticRefreshCompleted() async {
        guard !shuttingDown else { return }
        await reloadAfterRefresh()
    }

    fileprivate func shutdown() async {
        guard !shuttingDown else { return }
        shuttingDown = true
        let observers = lifecycleObservers
        lifecycleObservers.removeAll()
        for observer in observers { observer.center.removeObserver(observer.token) }
        await refreshLifecycle?.shutdown()
        await coordinator?.shutdownAndWait()
    }

    func load() async {
        guard !shuttingDown, !isLoading else { return }
        guard let manager else { loadError = "Shared settings container is unavailable."; return }
        isLoading = true; message = nil; defer { isLoading = false }
        do {
            // Reconciliation can commit a new revision, so the returned document
            // is read afterward and is safe for subsequent CAS edits.
            if let loginCoordinator, let reconciled = try? await loginCoordinator.reconcileAndLoad() {
                document = reconciled.document
                launchAtLogin = reconciled.enabled
            } else {
                document = try await manager.load()
                launchAtLogin = document.app.launchAtLogin
            }
            loadError = nil
        } catch { loadError = Self.safeMessage(error) }
    }

    func save(_ input: ProviderInstanceInput) async throws {
        guard !shuttingDown else { throw CancellationError() }
        guard let manager else { throw StorageError.appGroupUnavailable }
        message = nil
        do {
            document = try await manager.save(input, expectedRevision: document.revision)
            message = nil
            relevantCommit()
        } catch let error as StorageError {
            if case .revisionConflict = error, let latest = try? await manager.load() { document = latest }
            throw error
        }
    }

    func delete(_ id: UUID) async {
        guard !shuttingDown, let manager else { return }
        message = nil
        do { document = try await manager.delete(id: id, expectedRevision: document.revision); message = nil; relevantCommit() }
        catch { let operationMessage = Self.safeMessage(error); await load(); message = operationMessage }
    }

    func setWidget(_ id: UUID, selected: Bool) async {
        guard !shuttingDown, let manager else { return }
        message = nil
        do { document = try await manager.setWidgetSelection(id: id, selected: selected, expectedRevision: document.revision); message = nil; relevantCommit() }
        catch { let operationMessage = Self.safeMessage(error); await load(); message = operationMessage }
    }

    func toggleRefresh(_ id: UUID) {
        guard !shuttingDown, let coordinator else { return }
        if refreshing.contains(id) {
            Task { await coordinator.cancel(instanceID: id) }
        } else if let instance = instances.first(where: { $0.id == id }) {
            let availability = refreshAvailability(for: instance)
            guard availability.canRefresh else { message = availability.reason; return }
            Task { await refresh(id) }
        }
    }

    func refresh(_ id: UUID) async {
        guard !shuttingDown, let coordinator, let instance = instances.first(where: { $0.id == id }), refreshAvailability(for: instance).canRefresh else { return }
        message = nil
        refreshing.insert(id); defer { refreshing.remove(id) }
        do { _ = try await coordinator.refresh(instanceID: id); await reloadAfterRefresh(); message = nil }
        catch is CancellationError { message = nil }
        catch { await reloadAfterRefresh(); message = "Refresh failed" }
    }

    func refreshAll() async {
        guard !shuttingDown else { return }
        message = nil
        // Calls may be submitted together, but the shared coordinator arbiter
        // enforces the whole-document-CAS safety limit of one request globally.
        await withTaskGroup(of: Void.self) { group in
            for id in refreshableInstances.map(\.id) { group.addTask { await self.refresh(id) } }
        }
    }

    func quit() { NSApplication.shared.terminate(nil) }

    func setLaunchAtLogin(_ enabled: Bool) async {
        guard !shuttingDown, let loginCoordinator else { return }
        message = nil
        do { launchAtLogin = try await loginCoordinator.setEnabled(enabled); await load(); message = nil }
        catch { await load(); message = "Could not update launch at login" }
    }

    func status(for instance: ProviderInstance) -> Presentation {
        if refreshing.contains(instance.id) { return .init(text: "Refreshing", symbol: "arrow.triangle.2.circlepath") }
        let availability = refreshAvailability(for: instance)
        if !availability.canRefresh { return .init(text: availability.reason ?? "Refresh unavailable", symbol: "key.slash") }
        if instance.latestError != nil, instance.latestSnapshot != nil { return .init(text: "Last known · refresh error", symbol: "exclamationmark.triangle") }
        if instance.latestError != nil { return .init(text: "Refresh error", symbol: "xmark.circle") }
        guard let snapshot = instance.latestSnapshot else { return .init(text: "Never refreshed", symbol: "circle.dashed") }
        if Date().timeIntervalSince(snapshot.capturedAt) > 15 * 60 { return .init(text: "Stale · updated \(snapshot.capturedAt.formatted(.relative(presentation: .named)))", symbol: "clock.badge.exclamationmark") }
        return .init(text: "Fresh · updated \(snapshot.capturedAt.formatted(.relative(presentation: .named)))", symbol: "checkmark.circle")
    }

    static func safeMessage(_ error: Error) -> String {
        if let error = error as? ProviderInstanceManagerError { return error.description }
        if case StorageError.revisionConflict = error { return "Settings changed elsewhere. Reloaded the latest version; review and save again." }
        if error is StorageError { return "Could not save settings." }
        return "The operation could not be completed."
    }

    private func reloadAfterRefresh() async {
        if let manager, let latest = try? await manager.load() { document = latest }
        relevantCommit()
    }
    private func relevantCommit() { WidgetCenter.shared.reloadTimelines(ofKind: "QuotaMeterWidget") }
}

private extension MetricValue {
    var summary: String {
        switch self {
        case let .percentage(points): return "\(Double(points) / 100)%"
        case let .money(decimal, currency, unit): return "\(decimal) \(currency) \(unit)"
        case let .count(decimal, unit): return "\(decimal) \(unit)"
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
