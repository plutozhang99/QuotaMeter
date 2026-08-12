import SwiftUI
import AppKit
import WidgetKit
import ServiceManagement
import UserNotifications
import QuotaMeterDomain
import QuotaMeterAppCore

private final class ForegroundNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                             withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

/// One checked isolation domain constructs, owns, and accesses the framework
/// center. Neither the center nor its retained delegate crosses actor isolation.
actor MacAlertNotificationClient: AlertNotificationClient {
    private let center: UNUserNotificationCenter
    private let foregroundDelegate: ForegroundNotificationDelegate

    init() {
        let center = UNUserNotificationCenter.current()
        let foregroundDelegate = ForegroundNotificationDelegate()
        center.delegate = foregroundDelegate
        self.center = center
        self.foregroundDelegate = foregroundDelegate
    }

    func authorizationSnapshot() async -> NotificationAuthorizationSnapshot {
        let settings = await center.notificationSettings()
        let status: NotificationAuthorizationStatus = switch settings.authorizationStatus {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .authorized: .authorized
        case .provisional: .provisional
        @unknown default: .unknown
        }
        // Badges/sounds are not requested. Alert presentation is required and
        // every unknown or disabled value fails closed.
        return .init(status: status, alertsEnabled: settings.alertSetting == .enabled)
    }

    func requestAuthorization() async throws -> NotificationAuthorizationSnapshot {
        _ = try await center.requestAuthorization(options: [.alert])
        // The Boolean result is not authoritative; always re-query settings.
        return await authorizationSnapshot()
    }

    func add(_ request: AdvisoryNotificationRequest) async throws {
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.body = request.body
        // No userInfo, credentials, identifiers, headers, or raw payloads.
        try await center.add(UNNotificationRequest(identifier: request.identifier, content: content, trigger: nil))
    }
}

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
                .task { await model.load(); await model.refreshNotificationAuthorization() }
        }
    }
}

private struct MenuContent: View {
    @Bindable var model: AppModel
    @State private var alerting: ProviderInstance?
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
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(instance.displayName, systemImage: model.status(for: instance).symbol)
                            ForEach(instance.latestSnapshot?.metrics.prefix(2) ?? []) { metric in
                                Text("\(metric.label): \(metric.value.summary)").font(.caption).foregroundStyle(.secondary)
                            }
                            Text(model.status(for: instance).text).font(.caption2).foregroundStyle(.secondary)
                            if let alert = model.alertStatus(for: instance) {
                                Label(alert.text, systemImage: alert.symbol)
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .lineLimit(2).truncationMode(.tail)
                                    .accessibilityLabel(alert.text)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Spacer()
                        Button { alerting = instance } label: { Image(systemName: "bell.badge") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Alerts for \(instance.displayName)")
                            .accessibilityHint("Opens the threshold alert editor")
                        Button { model.toggleRefresh(instance.id) } label: {
                            Image(systemName: model.refreshing.contains(instance.id) ? "xmark.circle" : "arrow.clockwise")
                        }
                        .buttonStyle(.plain)
                        .disabled(!model.refreshing.contains(instance.id) && !model.refreshAvailability(for: instance).canRefresh)
                        .accessibilityLabel(model.refreshing.contains(instance.id) ? "Cancel refresh for \(instance.displayName)" : "Refresh \(instance.displayName)")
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
        .sheet(item: $alerting) { AlertRuleEditor(model: model, instanceID: $0.id) }
    }
}

private struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var editing: ProviderInstance?
    @State private var deleting: ProviderInstance?
    @State private var alerting: ProviderInstance?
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
                        VStack(alignment: .leading) {
                            Label(instance.displayName, systemImage: model.status(for: instance).symbol).font(.headline)
                            Text(instance.providerID).font(.caption).foregroundStyle(.secondary)
                            ForEach(instance.latestSnapshot?.metrics ?? []) { metric in
                                Text("\(metric.label): \(metric.value.summary)").font(.caption)
                            }
                            Text(model.status(for: instance).text).font(.caption).foregroundStyle(.secondary)
                            if let alert = model.alertStatus(for: instance) {
                                Label(alert.text, systemImage: alert.symbol).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Spacer()
                        Toggle("Widget", isOn: Binding(
                            get: { model.widgetIDs.contains(instance.id) },
                            set: { selected in Task { await model.setWidget(instance.id, selected: selected) } }
                        )).toggleStyle(.checkbox)
                        Button(model.refreshing.contains(instance.id) ? "Cancel" : "Refresh") { model.toggleRefresh(instance.id) }
                            .disabled(!model.refreshing.contains(instance.id) && !model.refreshAvailability(for: instance).canRefresh)
                            .help(model.refreshAvailability(for: instance).reason ?? "Refresh now")
                        Button("Alerts…") { alerting = instance }
                            .accessibilityLabel("Alerts for \(instance.displayName)")
                            .accessibilityHint("Opens the threshold alert editor")
                        Button("Edit") { editing = instance }
                        Button("Delete", role: .destructive) { deleting = instance }
                    }
                    .padding(.vertical, 5)
                }
            }
            Divider()
            notificationSettings
            Divider()
            Toggle("Launch at login", isOn: Binding(
                get: { model.launchAtLogin },
                set: { value in Task { await model.setLaunchAtLogin(value) } }
            ))
            .disabled(!model.settingsReady)
            Text("API keys are stored as plaintext in the local App Group settings.json file. They are never displayed here after saving.")
                .font(.caption).foregroundStyle(.orange)
                .accessibilityLabel("Warning: API keys are stored as plaintext in the local settings file")
            if let message = model.message { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
        }
        .padding().frame(minWidth: 800, minHeight: 480)
        .sheet(isPresented: $adding) { ProviderEditor(model: model, existing: nil) }
        .sheet(item: $editing) { ProviderEditor(model: model, existing: $0) }
        .sheet(item: $alerting) { AlertRuleEditor(model: model, instanceID: $0.id) }
        .alert("Delete provider?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { instance in
            Button("Delete", role: .destructive) { deleting = nil; Task { await model.delete(instance.id) } }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { instance in
            Text("This permanently removes \(instance.displayName) and its saved readings.")
        }
    }

    @ViewBuilder private var notificationSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Threshold Notifications").font(.headline)
            if let loadError = model.loadError {
                Label(loadError, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !model.settingsLoaded {
                ProgressView("Loading notification preferences…").controlSize(.small)
            } else {
                Toggle("Send threshold notifications", isOn: Binding(
                    get: { model.document.app.notificationsEnabled },
                    set: { enabled in Task { await model.setNotificationsEnabled(enabled) } }
                ))
                .accessibilityHint("Controls QuotaMeter's notification intent independently from macOS permission")
                if model.notificationAuthorizationChecking {
                    ProgressView("Checking macOS notification status…").controlSize(.small)
                } else {
                    switch model.notificationAuthorization.status {
                    case .notDetermined:
                        Text("QuotaMeter has not requested macOS notification permission. Rules stay saved if permission is not granted.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Enable Notifications…") { Task { await model.requestNotificationAuthorization() } }
                            .accessibilityHint("Requests macOS alert permission; this appears only after your click")
                    case .authorized where model.notificationAuthorization.alertsEnabled,
                         .provisional where model.notificationAuthorization.alertsEnabled:
                        Label(model.notificationAuthorization.status == .provisional ? "Allowed provisionally by macOS" : "Allowed by macOS",
                              systemImage: "checkmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    case .denied:
                        notificationBlockedWarning("Notifications are blocked by macOS. Existing rules remain active, but banners cannot be delivered.")
                    case .authorized, .provisional:
                        notificationBlockedWarning("macOS permission exists, but alert presentation is disabled. Existing rules remain saved.")
                    case .unknown:
                        notificationBlockedWarning("Notification permission is unavailable or could not be read. Delivery is blocked for safety.")
                    }
                }
            }
            if let permissionMessage = model.notificationMessage {
                Label(permissionMessage, systemImage: "exclamationmark.triangle").font(.caption)
            }
        }
    }

    private func notificationBlockedWarning(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("System Settings → Notifications → QuotaMeter").font(.caption).bold()
            Button("Open System Settings…") { model.openSystemSettings() }
                .accessibilityHint("Opens the System Settings app; then choose Notifications and QuotaMeter")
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
        VStack(alignment: .leading, spacing: 0) {
            Text(existing == nil ? "Add Provider" : "Edit Provider")
                .font(.title2).bold()
                .padding()

            Divider()

            ScrollView {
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
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("Stored locally as plaintext in settings.json.")
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        if credentialBoundaryChanged {
                            Label("The credential destination changed. Choose Replace or Clear; the existing key cannot be reused.", systemImage: "lock.trianglebadge.exclamationmark")
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if choice == .generic { genericFields }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding()
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                    Button("Save") { saving = true; Task { await save() } }.keyboardShortcut(.defaultAction).disabled(saving)
                }
            }
            .padding()
        }
        .frame(minWidth: 610, idealWidth: 680, maxWidth: 760, minHeight: 420, idealHeight: 620, maxHeight: 680)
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
                    .fixedSize(horizontal: false, vertical: true)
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

private struct AlertRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    let instanceID: UUID
    @State private var metricID: String
    @State private var comparator: AlertComparator
    @State private var thresholdText: String
    @State private var expectedRevision: UInt64
    @State private var originalRule: AlertRule?
    @State private var draftRuleID: UUID
    @State private var errorMessage: String?
    @State private var thresholdValidationVisible = false
    @State private var hasConflict = false
    @State private var confirmingRemoval = false
    @State private var saving = false
    @FocusState private var thresholdFocused: Bool

    init(model: AppModel, instanceID: UUID) {
        self.model = model
        self.instanceID = instanceID
        let instance = model.instances.first { $0.id == instanceID }
        let rule = instance?.alertRule
        _metricID = State(initialValue: rule?.metricID ?? instance?.latestSnapshot?.metrics.first?.id ?? "")
        _comparator = State(initialValue: rule?.comparator ?? .atOrBelow)
        _thresholdText = State(initialValue: rule.map { AlertThresholdInput.editorText(for: $0.threshold) } ?? "")
        _expectedRevision = State(initialValue: model.document.revision)
        _originalRule = State(initialValue: rule)
        _draftRuleID = State(initialValue: rule?.id ?? UUID())
    }

    private var instance: ProviderInstance? { model.instances.first { $0.id == instanceID } }
    private var metrics: [UsageMetric] { instance?.latestSnapshot?.metrics ?? [] }
    private var metric: UsageMetric? { metrics.first { $0.id == metricID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Threshold Alert").font(.title2).bold()
            Text(instance?.displayName ?? "Provider").foregroundStyle(.secondary)
            if metrics.isEmpty {
                ContentUnavailableView("Metrics unavailable", systemImage: "bell.slash",
                    description: Text("A successful refresh is required before a threshold rule can be created. No rule will be invented."))
                if instance?.alertRule != nil {
                    Label("Alert paused · Metric unavailable", systemImage: "pause.circle")
                }
                Button("Refresh Now") { Task { await refreshMetrics() } }
                    .disabled(instance.map { !model.refreshAvailability(for: $0).canRefresh } ?? true)
                    .accessibilityHint("Refreshes this provider to load stable metrics")
            } else {
                Form {
                    Picker("Metric", selection: $metricID) {
                        ForEach(metrics) { Text($0.label).tag($0.id) }
                    }
                    .accessibilityLabel("Alert metric")
                    .accessibilityHint("Selects the stable metric this rule follows")
                    Picker("Condition", selection: $comparator) {
                        Text("At or below").tag(AlertComparator.atOrBelow)
                        Text("At or above").tag(AlertComparator.atOrAbove)
                    }
                    .accessibilityLabel("Alert condition")
                    TextField(metric.map(thresholdLabel) ?? "Threshold", text: $thresholdText)
                        .focused($thresholdFocused)
                        .accessibilityLabel("Exact alert threshold")
                        .accessibilityHint(displayedValidationMessage.map { "\(thresholdHint). Error: \($0)" } ?? thresholdHint)
                    if let displayedValidationMessage {
                        Text(displayedValidationMessage).font(.caption).foregroundStyle(.red)
                            .accessibilityLabel("Threshold error: \(displayedValidationMessage)")
                    }
                    if let metric { Text(bindingDescription(metric.value)).font(.caption).foregroundStyle(.secondary) }
                }
                if let instance, instance.alertRule != nil && !AlertPresentationPolicy.metricIsEvaluable(for: instance) {
                    Label("Alert paused · Metric unavailable or incompatible", systemImage: "pause.circle")
                }
            }
            if let errorMessage { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            Spacer()
            HStack {
                if originalRule != nil {
                    Button("Remove Rule…", role: .destructive) { confirmingRemoval = true }.disabled(saving)
                        .accessibilityHint("Asks for confirmation before deleting this rule and clearing its alert episode")
                }
                if hasConflict {
                    Button("Reload Rule") { reloadDraft() }.disabled(saving)
                        .accessibilityHint("Reloads the latest saved rule and revision")
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save Rule") { Task { await save() } }.keyboardShortcut(.defaultAction)
                    .disabled(saving || metric == nil)
            }
        }
        .padding().frame(minWidth: 520, minHeight: 430)
        .interactiveDismissDisabled(saving)
        .alert("Remove threshold rule?", isPresented: $confirmingRemoval) {
            Button("Remove Rule", role: .destructive) { Task { await remove() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removing this rule also clears its active alert episode. This cannot be undone.")
        }
        .onChange(of: metricID) { _, _ in errorMessage = nil }
        .onChange(of: thresholdText) { _, _ in
            errorMessage = nil
            thresholdValidationVisible = true
        }
    }

    private func thresholdLabel(_ metric: UsageMetric) -> String {
        if case .percentage = metric.value { return "Threshold percent" }
        return "Exact threshold"
    }
    private var thresholdHint: String {
        if case .percentage? = metric?.value { return "Enter 0 through 100 with at most two decimal places" }
        return "Enter a nonnegative exact decimal; scientific notation is accepted"
    }
    private func bindingDescription(_ value: MetricValue) -> String {
        switch value {
        case .percentage: return "Percentage · 0–100 · up to 2 decimal places"
        case let .money(_, currency, unit): return "Money · \(currency) · \(unit)"
        case let .count(_, unit): return "Count · \(unit)"
        }
    }
    private var displayedValidationMessage: String? {
        thresholdValidationVisible ? validationMessage : nil
    }
    private var validationMessage: String? {
        guard let metric else { return "Select an available metric." }
        guard !thresholdText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Enter a threshold." }
        do { _ = try AlertThresholdInput.parse(thresholdText, matching: metric.value); return nil }
        catch let error as AlertThresholdInputError { return thresholdMessage(error) }
        catch { return "Enter a valid exact threshold." }
    }
    private func thresholdMessage(_ error: AlertThresholdInputError) -> String {
        switch error {
        case .invalidPercentage: "Enter a percentage with at most two decimal places."
        case .percentageOutOfRange: "Percentage must be from 0 through 100."
        case .invalidDecimal: "Enter a valid exact decimal threshold."
        case .negativeDecimal: "Threshold cannot be negative."
        }
    }

    @MainActor private func save() async {
        errorMessage = nil
        thresholdValidationVisible = true
        guard let metric, validationMessage == nil else { thresholdFocused = true; return }
        saving = true; defer { saving = false }
        do {
            let threshold = try AlertThresholdInput.parse(thresholdText, matching: metric.value)
            let rule = AlertRule(id: draftRuleID, metricID: metric.id, comparator: comparator, threshold: threshold)
            try await model.setAlertRule(instanceID: instanceID, rule: rule, expectedRevision: expectedRevision)
            dismiss()
        } catch let error as AlertThresholdInputError {
            errorMessage = thresholdMessage(error); thresholdFocused = true
        } catch let error as StorageError {
            if case .revisionConflict = error {
                hasConflict = true
                errorMessage = "Settings changed while this editor was open. Reload the latest rule before saving."
            } else { errorMessage = AppModel.safeMessage(error) }
        } catch { errorMessage = AppModel.safeMessage(error) }
    }

    @MainActor private func remove() async {
        saving = true; errorMessage = nil; defer { saving = false }
        do {
            try await model.setAlertRule(instanceID: instanceID, rule: nil, expectedRevision: expectedRevision)
            dismiss()
        } catch let error as StorageError {
            if case .revisionConflict = error {
                hasConflict = true
                errorMessage = "Settings changed while this editor was open. Reload the latest rule before removing it."
            } else { errorMessage = AppModel.safeMessage(error) }
        } catch { errorMessage = AppModel.safeMessage(error) }
    }

    @MainActor private func refreshMetrics() async {
        await model.refresh(instanceID)
        reloadDraft()
    }

    @MainActor private func reloadDraft() {
        guard let instance else { errorMessage = "This provider was removed."; return }
        let rule = instance.alertRule
        expectedRevision = model.document.revision
        originalRule = rule
        draftRuleID = rule?.id ?? UUID()
        metricID = rule?.metricID ?? instance.latestSnapshot?.metrics.first?.id ?? ""
        comparator = rule?.comparator ?? .atOrBelow
        thresholdText = rule.map { AlertThresholdInput.editorText(for: $0.threshold) } ?? ""
        thresholdValidationVisible = false
        hasConflict = false
        errorMessage = nil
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
    var settingsLoaded = false
    var notificationAuthorization = NotificationAuthorizationSnapshot(status: .unknown, alertsEnabled: false)
    var notificationAuthorizationChecking = true
    var notificationMessage: String?
    private var shuttingDown = false

    private let initializationError: StorageError?
    private let store: AtomicSettingsStore?
    private let manager: ProviderInstanceManager?
    private let coordinator: RefreshCoordinator?
    private let refreshLifecycle: AutomaticRefreshApplicationLifecycle?
    private let loginCoordinator: LaunchAtLoginCoordinator?
    private let notifications: MacAlertNotificationClient
    private var lifecycleObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    var instances: [ProviderInstance] { document.instances }
    var settingsReady: Bool { settingsLoaded && !isLoading && loadError == nil }
    var refreshableInstances: [ProviderInstance] { instances.filter { refreshAvailability(for: $0).canRefresh } }
    var widgetIDs: Set<UUID> { Set(document.widget.selectedInstanceIDs) }

    func refreshAvailability(for instance: ProviderInstance) -> RefreshAvailability {
        ProviderInstancePolicy.refreshAvailability(for: instance)
    }

    init() {
        let notifications = MacAlertNotificationClient()
        self.notifications = notifications
        let url: URL
        do {
            url = try SettingsLocation.appGroupURL()
        } catch {
            initializationError = error as? StorageError ?? .appGroupUnavailable
            store = nil; manager = nil; coordinator = nil; refreshLifecycle = nil; loginCoordinator = nil
            return
        }
        initializationError = nil
        let store = AtomicSettingsStore(fileURL: url)
        let registry = AdapterRegistry()
        let client = URLSessionHTTPClient()
        let coordinator = RefreshCoordinator(store: store, registry: registry, client: client, notifications: notifications)
        self.store = store
        self.manager = ProviderInstanceManager(store: store, registry: registry)
        self.coordinator = coordinator
        let scheduler = AutomaticRefreshScheduler(store: store, coordinator: coordinator)
        self.refreshLifecycle = AutomaticRefreshApplicationLifecycle(scheduler: scheduler)
        self.loginCoordinator = LaunchAtLoginCoordinator(store: store, service: MainAppLoginService())

        let center = NotificationCenter.default
        lifecycleObservers.append((center, center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshLifecycle?.catchUp()
                await self?.refreshNotificationAuthorization()
            }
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
        await refreshNotificationAuthorization()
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
        guard let manager else {
            let error = initializationError ?? .appGroupUnavailable
            loadError = SettingsStorageDiagnostics.message(for: error, operation: .load)
            message = loadError
            settingsLoaded = false
            return
        }
        isLoading = true; message = nil; defer { isLoading = false }
        do {
            // Reconciliation can commit a new revision, so the returned document
            // is read afterward and is safe for subsequent CAS edits.
            if let loginCoordinator {
                let reconciled = try await loginCoordinator.reconcileAndLoad()
                document = reconciled.document
                launchAtLogin = reconciled.enabled
            } else {
                document = try await manager.load()
                launchAtLogin = document.app.launchAtLogin
            }
            loadError = nil
            settingsLoaded = true
        } catch {
            loadError = Self.safeMessage(error, operation: .load)
            message = loadError
            settingsLoaded = false
        }
    }

    func save(_ input: ProviderInstanceInput) async throws {
        guard !shuttingDown else { throw CancellationError() }
        guard let manager else { throw StorageError.appGroupUnavailable }
        message = nil
        do {
            document = try await manager.save(input, expectedRevision: document.revision)
            message = nil
            await relevantCommit()
        } catch let error as StorageError {
            if case .revisionConflict = error, let latest = try? await manager.load() { document = latest }
            throw error
        }
    }

    func delete(_ id: UUID) async {
        guard !shuttingDown, let manager else { return }
        message = nil
        do { document = try await manager.delete(id: id, expectedRevision: document.revision); message = nil; await relevantCommit() }
        catch { let operationMessage = Self.safeMessage(error); await load(); message = operationMessage }
    }

    func setWidget(_ id: UUID, selected: Bool) async {
        guard !shuttingDown, let manager else { return }
        message = nil
        do { document = try await manager.setWidgetSelection(id: id, selected: selected, expectedRevision: document.revision); message = nil; await relevantCommit() }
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
        guard !shuttingDown, settingsReady, let loginCoordinator else { return }
        message = nil
        do {
            launchAtLogin = try await loginCoordinator.setEnabled(enabled)
            await load()
            message = nil
        } catch let error as StorageError {
            let operationMessage = Self.safeMessage(error, operation: .save)
            await load()
            message = operationMessage
        } catch {
            await load()
            message = "Could not update launch at login"
        }
    }

    func refreshNotificationAuthorization() async {
        guard !shuttingDown else { return }
        notificationAuthorizationChecking = true
        notificationAuthorization = await notifications.authorizationSnapshot()
        notificationAuthorizationChecking = false
    }

    /// This is called only by the explicit Enable Notifications button.
    func requestNotificationAuthorization() async {
        guard !shuttingDown else { return }
        notificationMessage = nil
        do { _ = try await notifications.requestAuthorization() }
        catch { notificationMessage = "macOS did not complete the notification permission request." }
        // A request result is never treated as final.
        await refreshNotificationAuthorization()
        if notificationAuthorization.isSendCapable {
            await setNotificationsEnabled(true)
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) async {
        guard !shuttingDown, let manager else { return }
        message = nil
        do {
            document = try await manager.setNotificationsEnabled(enabled, expectedRevision: document.revision)
            await relevantCommit()
        } catch {
            let operationMessage = Self.safeMessage(error)
            await load()
            message = operationMessage
        }
    }

    func setAlertRule(instanceID: UUID, rule: AlertRule?, expectedRevision: UInt64) async throws {
        guard !shuttingDown else { throw CancellationError() }
        guard let manager else { throw StorageError.appGroupUnavailable }
        do {
            document = try await manager.setAlertRule(instanceID: instanceID, rule: rule, expectedRevision: expectedRevision)
            await relevantCommit()
        } catch let error as StorageError {
            if case .revisionConflict = error, let latest = try? await manager.load() { document = latest }
            throw error
        }
    }

    func openSystemSettings() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else {
            notificationMessage = "System Settings could not be opened. Open it manually, then choose Notifications → QuotaMeter."
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            guard error != nil else { return }
            Task { @MainActor in
                self?.notificationMessage = "System Settings could not be opened. Open it manually, then choose Notifications → QuotaMeter."
            }
        }
    }

    func alertStatus(for instance: ProviderInstance) -> Presentation? {
        guard let rule = instance.alertRule else { return nil }
        let metric = instance.latestSnapshot?.metrics.first(where: { $0.id == rule.metricID })
        guard let episode = instance.latestAlertEpisode else {
            guard AlertPresentationPolicy.metricIsEvaluable(for: instance), let metric else {
                return .init(text: "Alert paused · Metric unavailable or incompatible", symbol: "pause.circle")
            }
            if instance.latestError != nil || Date().timeIntervalSince(instance.latestSnapshot?.capturedAt ?? .distantPast) > 60 * 60 {
                let updated = instance.latestSnapshot.map { $0.capturedAt.formatted(.relative(presentation: .named)) } ?? "never"
                return .init(text: "Alert status unavailable · Data last updated \(updated)", symbol: "questionmark.diamond")
            }
            let condition = "\(AlertHumanFormat.condition(rule.comparator)) \(AlertHumanFormat.threshold(rule.threshold))"
            return .init(text: "Monitoring \(metric.label) · \(condition)", symbol: "bell")
        }
        guard AlertPresentationPolicy.metricIsEvaluable(for: instance), let metric else {
            return .init(text: "Alert paused · Metric unavailable or incompatible", symbol: "pause.circle")
        }
        let recency = AlertPresentationPolicy.recency(for: instance, now: .now)
        guard recency != .pausedMetricUnavailable else {
            return .init(text: "Alert paused · Metric unavailable or incompatible", symbol: "pause.circle")
        }
        let prefix = recency == .lastKnown ? "Last known alert" : "Alert active"
        let observation = episode.lastObservedAt.formatted(.relative(presentation: .named))
        let condition = "\(AlertHumanFormat.condition(rule.comparator)) \(AlertHumanFormat.threshold(rule.threshold))"
        let currentlySendCapable = document.app.notificationsEnabled && notificationAuthorization.isSendCapable
        var text = "\(prefix) · \(metric.label) \(AlertHumanFormat.value(episode.latestValue)) · \(condition) · observed \(observation)"
        text += " · \(AlertPersistedDeliveryPresentation.text(for: episode.delivery, currentlySendCapable: currentlySendCapable))"
        // Current suppression context belongs only to an actual active episode.
        if !document.app.notificationsEnabled {
            text += " · App notifications off"
        } else if notificationAuthorizationChecking {
            text += " · Checking macOS notification status"
        } else {
            switch notificationAuthorization.status {
            case .notDetermined: text += " · macOS permission not requested"
            case .denied: text += " · macOS notifications denied"
            case .authorized where !notificationAuthorization.alertsEnabled,
                 .provisional where !notificationAuthorization.alertsEnabled:
                text += " · macOS alerts disabled"
            case .unknown: text += " · macOS notification status unavailable"
            case .authorized, .provisional: break
            }
        }
        return .init(text: text, symbol: "exclamationmark.bell.fill")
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

    static func safeMessage(_ error: Error, operation: SettingsStorageOperation = .save) -> String {
        if let error = error as? ProviderInstanceManagerError { return error.description }
        if let error = error as? StorageError {
            return SettingsStorageDiagnostics.message(for: error, operation: operation)
        }
        return "The operation could not be completed."
    }

    private func reloadAfterRefresh() async {
        if let manager, let latest = try? await manager.load() { document = latest }
        await relevantCommit()
    }
    private func relevantCommit() async {
        WidgetCenter.shared.reloadTimelines(ofKind: "QuotaMeterWidget")
        await refreshLifecycle?.reschedule()
    }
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
