import Foundation
import Testing
@testable import QuotaMeterDomain
@testable import QuotaMeterAppCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withValue<R>(_ body: (inout T) throws -> R) rethrows -> R { lock.lock(); defer { lock.unlock() }; return try body(&value) }
}

private final class FixtureRouter: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)
    static let shared = FixtureRouter()
    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private var cancelled = Set<String>()
    func register(_ handler: @escaping Handler) -> String {
        let id = UUID().uuidString
        lock.lock(); handlers[id] = handler; lock.unlock()
        return id
    }
    func handler(for id: String) -> Handler? { lock.lock(); defer { lock.unlock() }; return handlers[id] }
    func markCancelled(_ id: String) { lock.lock(); cancelled.insert(id); lock.unlock() }
    func wasCancelled(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled.contains(id) }
}

private final class FixtureURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let id = request.value(forHTTPHeaderField: "X-Fixture-ID"),
                  let handler = FixtureRouter.shared.handler(for: id) else { throw URLError(.unknown) }
            let result = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: result.0, httpVersion: "HTTP/1.1", headerFields: result.1)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.2)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {
        if let id = request.value(forHTTPHeaderField: "X-Fixture-ID") { FixtureRouter.shared.markCancelled(id) }
    }
}

private func fixtureClient(handler: @escaping @Sendable (URLRequest) throws -> (Int, [String: String], Data), productionRedirectPolicy: Bool = false) -> URLSessionHTTPClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureURLProtocol.self]
    configuration.httpAdditionalHeaders = ["X-Fixture-ID": FixtureRouter.shared.register(handler)]
    return URLSessionHTTPClient(configuration: configuration)
}

private final class HangingState: @unchecked Sendable {
    static let shared = HangingState()
    private let lock = NSLock(); private var starts = 0; private var stops = 0
    func reset() { lock.lock(); starts = 0; stops = 0; lock.unlock() }
    func started() { lock.lock(); starts += 1; lock.unlock() }
    func stopped() { lock.lock(); stops += 1; lock.unlock() }
    func counts() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (starts, stops) }
}

private final class HangingURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { HangingState.shared.started() }
    override func stopLoading() { HangingState.shared.stopped() }
}

private func json(_ string: String) -> Data { Data(string.utf8) }
private let canary = "qm-secret-canary-DO-NOT-LEAK"

private actor CountingHTTPClient: HTTPClient {
    private(set) var count = 0
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        count += 1
        throw URLError(.badURL)
    }
}

@Suite(.serialized) struct AdapterTests {
@Test func deepSeekBodylessGETSingleAuthorizationAndMultiCurrencyPrecision() async throws {
    let requests = LockedBox<[URLRequest]>([])
    let body = json(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"1234567890.123456789","granted_balance":"0.01","topped_up_balance":"-2.5"},{"currency":"USD","total_balance":"9.99","granted_balance":"1","topped_up_balance":"8.99"}]}"#)
    let client = fixtureClient { request in requests.withValue { $0.append(request) }; return (200, [:], body) }
    let snapshots = try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: client)
    #expect(snapshots.map(\.stableID) == [ProviderIdentifiers.deepSeek])
    #expect(snapshots[0].metrics.map(\.id) == ["total:CNY", "total:USD"])
    #expect(snapshots[0].metrics[0].value == .money(decimal: "1234567890.123456789", currency: "CNY", unit: "balance"))
    let request = try #require(requests.withValue { $0.first })
    #expect(request.httpMethod == "GET")
    #expect(request.httpBody == nil)
    #expect(request.url == DeepSeekBalanceAdapter.endpoint)
    #expect(request.allHTTPHeaderFields?.filter { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }.count == 1)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(canary)")

    let singleBody = json(#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"1.25","granted_balance":"0","topped_up_balance":"1.25"}]}"#)
    let single = try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: fixtureClient { _ in (200, [:], singleBody) })
    #expect(single.map(\.stableID) == [ProviderIdentifiers.deepSeek])
    #expect(single[0].metrics.map(\.id) == ["total:USD"])
}

@Test(arguments: [
    (#"{"is_available":false,"balance_infos":[]}"#, AdapterError.insufficient),
    (#"{"is_available":true,"balance_infos":[]}"#, AdapterError.invalidResponse(.emptyBalance)),
    (#"{"is_available":true,"balance_infos":[{"currency":"EUR","total_balance":"1","granted_balance":"0","topped_up_balance":"1"}]}"#, AdapterError.invalidResponse(.unknownCurrency)),
    (#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"NaN","granted_balance":"0","topped_up_balance":"1"}]}"#, AdapterError.invalidResponse(.invalidDecimal)),
])
func deepSeekRejectsUnavailableEmptyUnknownCurrencyAndMalformedDecimal(body: String, expected: AdapterError) async {
    let client = fixtureClient { _ in (200, [:], json(body)) }
    await #expect(throws: expected) { try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: client) }
}

@Test func deepSeekHTTPClassificationAndRetryAfter() async {
    let unauthorized = fixtureClient { _ in (401, [:], json(#"{"error":"redacted"}"#)) }
    await #expect(throws: AdapterError.unauthorized) { try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: unauthorized) }
    let payment = fixtureClient { _ in (402, [:], Data()) }
    await #expect(throws: AdapterError.insufficient) { try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: payment) }
    let forbidden = fixtureClient { _ in (403, [:], Data()) }
    await #expect(throws: AdapterError.forbidden) { try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: forbidden) }
    let limited = fixtureClient { _ in (429, ["Retry-After": "17"], Data()) }
    await #expect(throws: AdapterError.rateLimited(retryAfter: .seconds(17))) { try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: limited) }
    let unavailable = fixtureClient { _ in (503, ["Retry-After": "4"], Data()) }
    await #expect(throws: AdapterError.serviceUnavailable(status: 503, retryAfter: .seconds(4))) {
        try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: unavailable)
    }
}

@Test func kimiPreservesExactNumbersNegativeCashAndRegionEndpoint() async throws {
    let seen = LockedBox<URL?>(nil)
    let body = json(#"{"code":0,"status":true,"data":{"available_balance":1234567890.123456789,"voucher_balance":0.000000001,"cash_balance":-4.25}}"#)
    let client = fixtureClient { request in seen.withValue { $0 = request.url }; return (200, [:], body) }
    let result = try await KimiBalanceAdapter(region: .china).fetch(credential: .init(apiKey: canary), using: client)
    #expect(seen.withValue { $0 }?.host == "api.moonshot.cn")
    #expect(result[0].stableID == "kimi.cn.balance.CNY")
    #expect(result[0].metrics[0].value == .money(decimal: "1234567890.123456789", currency: "CNY", unit: "balance"))
    #expect(result[0].metrics[2].value == .money(decimal: "-4.25", currency: "CNY", unit: "balance"))

    let globalClient = fixtureClient { request in
        #expect(request.url?.host == "api.moonshot.ai")
        return (200, [:], json(#"{"code":0,"status":true,"data":{"available_balance":1,"voucher_balance":0,"cash_balance":1}}"#))
    }
    let global = try await KimiBalanceAdapter(region: .global).fetch(credential: .init(apiKey: canary), using: globalClient)
    #expect(global[0].stableID == "kimi.global.balance.USD")
}

@Test(arguments: [
    (#"{"code":0,"status":true,"data":{"available_balance":0,"voucher_balance":0,"cash_balance":0}}"#, AdapterError.insufficient),
    (#"{"code":0,"status":false,"data":{"available_balance":1,"voucher_balance":0,"cash_balance":1}}"#, AdapterError.invalidResponse(.providerRejected)),
    (#"{"code":7,"status":true,"data":{"available_balance":1,"voucher_balance":0,"cash_balance":1}}"#, AdapterError.invalidResponse(.providerRejected)),
])
func kimiRejectsZeroStatusFalseAndNonzeroCode(body: String, expected: AdapterError) async {
    let client = fixtureClient { _ in (200, [:], json(body)) }
    await #expect(throws: expected) { try await KimiBalanceAdapter(region: .china).fetch(credential: .init(apiKey: canary), using: client) }
}

@Test func kimiUnauthorizedNeverFallsBackOrSendsKeyToOtherRegion() async {
    let requests = LockedBox<[URLRequest]>([])
    let client = fixtureClient { request in
        requests.withValue { $0.append(request) }
        return (401, [:], Data("unauthorized \(canary)".utf8))
    }
    await #expect(throws: AdapterError.unauthorized) {
        try await KimiBalanceAdapter(region: .china).fetch(credential: .init(apiKey: canary), using: client)
    }
    #expect(requests.withValue { $0.count } == 1)
    #expect(requests.withValue { $0.first?.url?.host } == "api.moonshot.cn")
    #expect(requests.withValue { $0.first?.value(forHTTPHeaderField: "Authorization") } == "Bearer \(canary)")
}

@Test func kimiDistinguishesQuota429FromRetryable429AndHandlesHTML504() async {
    let quota = fixtureClient { _ in (429, ["Retry-After": "9"], json(#"{"error":{"type":"exceeded_current_quota_error"}}"#)) }
    await #expect(throws: AdapterError.insufficient) { try await KimiBalanceAdapter(region: .china).fetch(credential: .init(apiKey: canary), using: quota) }
    let overload = fixtureClient { _ in (429, ["Retry-After": "9"], json(#"{"error":{"type":"overloaded"}}"#)) }
    await #expect(throws: AdapterError.rateLimited(retryAfter: .seconds(9))) { try await KimiBalanceAdapter(region: .china).fetch(credential: .init(apiKey: canary), using: overload) }
    let html = fixtureClient { _ in (504, ["Retry-After": "3"], Data("<html>gateway</html>".utf8)) }
    await #expect(throws: AdapterError.serviceUnavailable(status: 504, retryAfter: .seconds(3))) { try await KimiBalanceAdapter(region: .global).fetch(credential: .init(apiKey: canary), using: html) }
}

@Test func genericJSONPathNestedArrayCurrencyAndReset() async throws {
    let body = json(#"{"accounts":[{"balance":"10.000000000000000001","currency":"USD","unit":"credits","reset":"2030-01-02T03:04:05Z"}]}"#)
    let config = GenericJSONConfiguration(name: "Custom", url: URL(string: "https://example.test/balance")!,
        valuePath: "$.accounts[0].balance", unitPath: "$.accounts[0].unit", currencyPath: "$.accounts[0].currency", resetPath: "$.accounts[0].reset")
    let result = try await GenericJSONAdapter(configuration: config).fetch(credential: .init(apiKey: canary), using: fixtureClient { _ in (200, [:], body) })
    #expect(result[0].metrics[0].value == .money(decimal: "10.000000000000000001", currency: "USD", unit: "credits"))
    #expect(result[0].metrics[0].resetsAt != nil)
    #expect(throws: AdapterError.unsafeRequest) { try JSONPathLite("$..secret") }
    #expect(throws: AdapterError.unsafeRequest) { try JSONPathLite("$.items[*]") }
    #expect(throws: AdapterError.unsafeRequest) { try JSONPathLite("$.items[?(@.x)]") }
}

@Test func genericRequestSafetyRejectsSchemeUserinfoHeadersBodiesAndOversize() async throws {
    let credential = AdapterCredential(apiKey: canary)
    for url in [URL(string: "http://example.test")!, URL(string: "https://user:pass@example.test")!] {
        let adapter = GenericJSONAdapter(configuration: .init(name: "x", url: url, valuePath: "$.x", unit: "x"))
        #expect(throws: AdapterError.unsafeRequest) { try adapter.makeRequest(credential: credential) }
    }
    let unsafeHeader = GenericJSONAdapter(configuration: .init(name: "x", url: URL(string: "https://example.test")!, headers: ["Cookie": "a=b"], valuePath: "$.x", unit: "x"))
    #expect(throws: AdapterError.unsafeRequest) { try unsafeHeader.makeRequest(credential: credential) }
    let duplicateCredential = GenericJSONAdapter(configuration: .init(name: "x", url: URL(string: "https://example.test")!,
        headers: ["Authorization": "Basic unsafe"], credentialHeader: "X-API-Key", credentialPrefix: "", valuePath: "$.x", unit: "x"))
    #expect(throws: AdapterError.unsafeRequest) { try duplicateCredential.makeRequest(credential: credential) }
    for collision in [
        GenericJSONConfiguration(name: "x", url: URL(string: "https://example.test")!, method: .post, headers: ["Content-Type": "text/plain"], valuePath: "$.x", unit: "x"),
        GenericJSONConfiguration(name: "x", url: URL(string: "https://example.test")!, method: .post, credentialHeader: "content-TYPE", valuePath: "$.x", unit: "x"),
        GenericJSONConfiguration(name: "x", url: URL(string: "https://example.test")!, headers: ["X-Test": "one", "x-test": "two"], valuePath: "$.x", unit: "x"),
    ] {
        #expect(throws: AdapterError.unsafeRequest) { try GenericJSONAdapter(configuration: collision).makeRequest(credential: credential) }
    }
    let getBody = GenericJSONAdapter(configuration: .init(name: "x", url: URL(string: "https://example.test")!, jsonBody: json("{}"), valuePath: "$.x", unit: "x"))
    #expect(throws: AdapterError.unsafeRequest) { try getBody.makeRequest(credential: credential) }
    let postBody = json(#"{"scope":"balance"}"#)
    let post = GenericJSONAdapter(configuration: .init(name: "x", url: URL(string: "https://example.test")!, method: .post,
        jsonBody: postBody, credentialHeader: "X-API-Key", credentialPrefix: "", valuePath: "$.x", unit: "x"))
    let postRequest = try post.makeRequest(credential: credential)
    #expect(postRequest.httpMethod == "POST")
    #expect(postRequest.httpBody == postBody)
    #expect(postRequest.value(forHTTPHeaderField: "X-API-Key") == canary)
    #expect(postRequest.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(throws: AdapterError.unsafeRequest) {
        try GenericJSONAdapter(configuration: .init(name: "x", url: URL(string: "https://example.test")!, valuePath: "$.x", unit: "x"))
            .makeRequest(credential: .init(apiKey: ""))
    }
    let config = GenericJSONConfiguration(name: "x", url: URL(string: "https://example.test")!, valuePath: "$.x", unit: "x", maximumResponseBytes: 4)
    let client = fixtureClient { _ in (200, [:], json(#"{"x":1}"#)) }
    await #expect(throws: AdapterError.responseTooLarge) { try await GenericJSONAdapter(configuration: config).fetch(credential: credential, using: client) }
}

@Test func productionHTTPClientRejectsRedirectWithoutForwardingCredential() async throws {
    let requests = LockedBox<[URLRequest]>([])
    let client = fixtureClient(handler: { request in
        requests.withValue { $0.append(request) }
        return (302, ["Location": "https://evil.test/steal"], Data())
    }, productionRedirectPolicy: true)
    let config = GenericJSONConfiguration(name: "x", url: URL(string: "https://example.test/start")!, valuePath: "$.x", unit: "x")
    await #expect(throws: AdapterError.invalidResponse(.providerRejected)) {
        try await GenericJSONAdapter(configuration: config).fetch(credential: .init(apiKey: canary), using: client)
    }
    #expect(requests.withValue { $0.count } == 1)
    #expect(requests.withValue { $0.first?.url?.host } == "example.test")
}

@Test func errorsNeverContainSecretCanaryOrResponseBody() async {
    let client = fixtureClient { _ in (500, [:], Data("server echoed \(canary)".utf8)) }
    do { _ = try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: client); Issue.record("Expected error") }
    catch {
        #expect(!String(describing: error).contains(canary))
        #expect(!String(reflecting: error).contains(canary))
        #expect(!String(describing: error).contains("server echoed"))
    }
    #expect(!String(describing: AdapterCredential(apiKey: canary)).contains(canary))
    #expect(!String(reflecting: AdapterCredential(apiKey: canary)).contains(canary))
    let schemaCredential = CredentialReference.apiKey(value: canary)
    #expect((try? AdapterCredential(reference: schemaCredential)) != nil)
    let encoded = try? DocumentCodec.encoder().encode(schemaCredential)
    let encodedText = encoded.map { String(decoding: $0, as: UTF8.self) } ?? ""
    #expect(encodedText.contains("\"type\" : \"apiKey\""))
}

@Test func streamingTransportCancelsDeclaredAndChunkedOversize() async throws {
    for headers in [[:], ["Content-Length": "100"]] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        let id = FixtureRouter.shared.register { _ in (200, headers, Data(repeating: 65, count: 10)) }
        configuration.httpAdditionalHeaders = ["X-Fixture-ID": id]
        let client = URLSessionHTTPClient(configuration: configuration)
        await #expect(throws: HTTPClientError.responseTooLarge) {
            try await client.send(URLRequest(url: URL(string: "https://stream.test")!), maximumResponseBytes: 4)
        }
        try? await Task.sleep(for: .milliseconds(10))
        #expect(FixtureRouter.shared.wasCancelled(id))
    }
}

@Test func deepSeekRejectsDuplicateCurrenciesAndEmitsOnlyTotal() async throws {
    let success = json(#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"3","granted_balance":"1","topped_up_balance":"2"}]}"#)
    let snapshots = try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: fixtureClient { _ in (200, [:], success) })
    #expect(snapshots[0].metrics.map(\.id) == ["total:USD"])
    let duplicate = json(#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"1","granted_balance":"0","topped_up_balance":"1"},{"currency":"USD","total_balance":"2","granted_balance":"0","topped_up_balance":"2"}]}"#)
    await #expect(throws: AdapterError.invalidResponse(.duplicateCurrency)) {
        try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: canary), using: fixtureClient { _ in (200, [:], duplicate) })
    }
}

@Test func exactNumericLexemesNeverRoundSilently() throws {
    let sample = try ExactDecimal("1234567890.123456789")
    #expect(sample.text == "1234567890.123456789")
    #expect(try ExactDecimal("-1.25").decimal < 0)
    let exponent = try ExactDecimal("1.25e2")
    #expect(exponent.sourceText == "1.25e2")
    #expect(exponent.text == "125")
    #expect(throws: ExactDecimalError.invalid) { try ExactDecimal("123456789012345678901234567890123456789") }
    #expect(throws: ExactDecimalError.invalid) { try ExactDecimal("0.123456789012345678901234567890123456789") }
    #expect(throws: ExactDecimalError.invalid) { try ExactDecimal("1e-999") }
    let parsed = try ExactJSONParser.parse(json(#"{"value":-9.876543210123456789e-2}"#))
    guard case let .object(object) = parsed, case let .number(number)? = object["value"] else { Issue.record("Missing exact number"); return }
    #expect(number == "-9.876543210123456789e-2")
    #expect(try ExactDecimal(number).text == "-0.09876543210123456789")
}

@Test func invalidGenericConfigurationAndControlHeadersSendZeroRequests() async {
    let client = CountingHTTPClient()
    let invalid = GenericJSONAdapter(configuration: .init(name: "bad", url: URL(string: "https://example.test")!, valuePath: "$..bad", unit: "x"))
    await #expect(throws: AdapterError.unsafeRequest) {
        try await invalid.fetch(credential: .init(apiKey: canary), using: client)
    }
    #expect(await client.count == 0)
    for byte in Array(0...31) + [127] {
        let scalar = UnicodeScalar(byte)!
        #expect(throws: AdapterError.unsafeRequest) { try RequestSafety.validateHeader(name: "X-Test", value: "ok\(Character(scalar))") }
    }
    await #expect(throws: AdapterError.unsafeRequest) {
        try await DeepSeekBalanceAdapter().fetch(credential: .init(apiKey: "bad\r\nInjected: yes"), using: client)
    }
    #expect(await client.count == 0)
}

@Test func schemaV3MigrationConfigurationRoundTripRegistryAndUnknownTagPolicy() throws {
    let generic = GenericProviderConfiguration(name: "Custom", url: URL(string: "https://example.test/balance")!, method: .post,
        jsonBody: json(#"{"query":"balance"}"#), headers: ["X-Static": "safe"], credentialHeader: "X-API-Key", credentialPrefix: "",
        valuePath: "$.data[0].value", unitPath: "$.unit", currency: "USD", resetPath: "$.reset", maximumResponseBytes: 4096)
    let id = UUID()
    let document = SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.genericJSON, displayName: "Custom",
        credential: .keychain(service: "legacy", account: "preserved"), configuration: .generic(generic))])
    let encoded = try DocumentCodec.encoder().encode(document)
    let roundTripped = try SequentialDocumentMigrator().decode(encoded)
    #expect(roundTripped.instances[0].configuration == .generic(generic))
    #expect(roundTripped.instances[0].credential == .keychain(service: "legacy", account: "preserved"))

    for oldVersion in [1, 2] {
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["schemaVersion"] = oldVersion
        if var instances = object["instances"] as? [[String: Any]], !instances.isEmpty {
            instances[0].removeValue(forKey: "configuration"); object["instances"] = instances
        }
        let migrated = try SequentialDocumentMigrator().decode(JSONSerialization.data(withJSONObject: object))
        #expect(migrated.schemaVersion == 5)
        #expect(migrated.instances[0].credential == .keychain(service: "legacy", account: "preserved"))
        #expect(migrated.instances[0].configuration == nil)
    }
    #expect(try AdapterRegistry().adapter(for: .preset(.deepSeek)).providerID == ProviderIdentifiers.deepSeek)
    #expect(try AdapterRegistry().adapter(for: .preset(.kimiChina)).providerID == ProviderIdentifiers.kimiChina)
    #expect(try AdapterRegistry().adapter(for: .preset(.kimiGlobal)).providerID == ProviderIdentifiers.kimiGlobal)
    #expect(try AdapterRegistry().adapter(for: .generic(generic)).providerID == ProviderIdentifiers.genericJSON)

    var unknown = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var instances = try #require(unknown["instances"] as? [[String: Any]])
    instances[0]["configuration"] = ["type": "future-adapter"]
    unknown["instances"] = instances
    #expect(throws: MigrationError.invalidCurrentDocument) {
        try SequentialDocumentMigrator().decode(JSONSerialization.data(withJSONObject: unknown))
    }
}

@Test func kimi400QuotaEnvelopeIsInsufficient() async {
    let client = fixtureClient { _ in (400, [:], json(#"{"error":{"type":"exceeded_current_quota_error"}}"#)) }
    await #expect(throws: AdapterError.insufficient) {
        try await KimiBalanceAdapter(region: .china).fetch(credential: .init(apiKey: canary), using: client)
    }
}

@Test func urlSessionCancellationIsSingleAndConfigurationIsImmutable() async throws {
    HangingState.shared.reset()
    let hangingConfiguration = URLSessionConfiguration.ephemeral
    hangingConfiguration.protocolClasses = [HangingURLProtocol.self]
    let hangingClient = URLSessionHTTPClient(configuration: hangingConfiguration)
    let task = Task { try await hangingClient.send(URLRequest(url: URL(string: "https://hang.test")!), maximumResponseBytes: 100) }
    while HangingState.shared.counts().0 == 0 { await Task.yield() }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    try? await Task.sleep(for: .milliseconds(10))
    #expect(HangingState.shared.counts() == (1, 1))

    let original = URLSessionConfiguration.ephemeral
    original.protocolClasses = [FixtureURLProtocol.self]
    let copiedRequest = LockedBox<URLRequest?>(nil)
    let firstID = FixtureRouter.shared.register { request in copiedRequest.withValue { $0 = request }; return (200, [:], Data("first".utf8)) }
    original.httpAdditionalHeaders = ["X-Fixture-ID": firstID, "X-Original": "yes", "Cookie": "initial=unsafe"]
    let copiedClient = URLSessionHTTPClient(configuration: original)
    let secondID = FixtureRouter.shared.register { _ in (200, [:], Data("mutated".utf8)) }
    original.httpAdditionalHeaders = ["X-Fixture-ID": secondID, "Cookie": "unsafe=yes", "X-Mutated": "yes"]
    original.httpShouldSetCookies = true
    let result = try await copiedClient.send(URLRequest(url: URL(string: "https://copy.test")!), maximumResponseBytes: 100)
    #expect(result.data == Data("first".utf8))
    #expect(copiedRequest.withValue { $0?.value(forHTTPHeaderField: "X-Original") } == "yes")
    #expect(copiedRequest.withValue { $0?.value(forHTTPHeaderField: "X-Mutated") } == nil)
    #expect(copiedRequest.withValue { $0?.value(forHTTPHeaderField: "Cookie") } == nil)
}

@Test func appAloneHasNetworkEntitlement() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let app = try String(contentsOf: root.appendingPathComponent("Config/App.entitlements"), encoding: .utf8)
    let widget = try String(contentsOf: root.appendingPathComponent("Config/Widget.entitlements"), encoding: .utf8)
    #expect(app.contains("com.apple.security.network.client"))
    #expect(!widget.contains("com.apple.security.network.client"))
}

}
