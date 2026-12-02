import Foundation
import XCTest
@testable import PacerCore

final class RelayQuotaClientTests: XCTestCase {
    func testThePersonalBuildHidesOnlyTheModulesItChoosesAndTheTestRunShowsAll() {
        XCTAssertEqual(HarnessRegistry.defaultHiddenIDs, [.deepseek, .workbuddy, .workbuddyAI])
        XCTAssertEqual(ProcessInfo.processInfo.environment["PACER_SHOW_ALL_MODULES"], "1", "test-island.sh shows every module to the suites")
        XCTAssertTrue(HarnessRegistry.personalHiddenIDs.isEmpty, "Under the test run nothing is hidden")
        XCTAssertEqual(HarnessRegistry.shownLegacyIDs, HarnessRegistry.legacyIDs)
        XCTAssertTrue(AgentProvider.allCases.contains(.zcode) && AgentProvider.allCases.contains(.opencode))
        XCTAssertNotNil(AgentProvider(rawValue: "zcode")); XCTAssertNotNil(AgentProvider(rawValue: "opencode"))
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let relay = URL(string: "https://relay.example")!
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock(); private var values: [URLRequest] = []
        func append(_ request: URLRequest) { lock.lock(); values.append(request); lock.unlock() }
        var all: [URLRequest] { lock.lock(); defer { lock.unlock() }; return values }
    }
    private func response(_ request: URLRequest, status: Int, body: String) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url ?? relay, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    private let subscription = #"{"object":"billing_subscription","has_payment_method":true,"soft_limit_usd":4000,"hard_limit_usd":4000,"system_hard_limit_usd":4000,"access_until":0,"remain_quota":985071250,"used_quota":1014928750}"#
    private let usage = #"{"object":"list","total_usage":202985.75}"#

    func testBillingRepliesBecomeOneUntimedAllowanceForTheRelayScope() async throws {
        let requests = Requests()
        let client = RelayQuotaClient(baseURL: relay, apiKey: "sk-synthetic", provider: .claude, transport: { request in
            requests.append(request)
            return self.response(request, status: 200, body: request.url?.path.hasSuffix("subscription") == true ? self.subscription : self.usage)
        }, now: { self.now })
        let snapshot = try await client.readQuota()
        XCTAssertEqual(requests.all.map { $0.url?.path ?? "" }, ["/v1/dashboard/billing/subscription", "/v1/dashboard/billing/usage"])
        XCTAssertEqual(Set(requests.all.map { $0.value(forHTTPHeaderField: "Authorization") ?? "" }), ["Bearer sk-synthetic"])
        XCTAssertEqual(requests.all.last?.url?.query?.hasPrefix("start_date=2000-01-01&end_date="), true)
        XCTAssertEqual(snapshot.buckets.map(\.id), ["claude"])
        let allowance = try XCTUnwrap(snapshot.buckets.first?.allowance)
        XCTAssertEqual(allowance.limit, 4000); XCTAssertEqual(allowance.used, 2029.8575, accuracy: 0.00001)
        XCTAssertEqual(allowance.remainingPercent ?? 0, 49.25, accuracy: 0.01)
        XCTAssertEqual(snapshot.windows.map(\.id), ["claude/allowance"])
        XCTAssertNil(snapshot.windows.first?.durationMinutes); XCTAssertNil(snapshot.windows.first?.resetsAt)
        XCTAssertEqual(snapshot.capturedAt, now)
        XCTAssertEqual(snapshot.accountScope, RelayQuotaClient.scope(for: relay))
        XCTAssertNotEqual(RelayQuotaClient.scope(for: relay), RelayQuotaClient.scope(for: URL(string: "https://other.example")!))
        let source = await client.currentSource(); XCTAssertEqual(source, .relay)
        let scope = await client.currentAccountScope(); XCTAssertEqual(scope, snapshot.accountScope)
        await client.shutdown()
        do { _ = try await client.readQuota(); XCTFail("A shut-down client reads nothing") }
        catch is CancellationError {} catch { XCTFail("Unexpected error \(error)") }
    }

    func testStatusCodesAndMalformedRepliesMapToErrorsThatNameNoKey() async throws {
        let cases: [(Int, ClaudeQuotaError)] = [(401, .relayInvalidKey), (403, .relayInvalidKey), (404, .relayUnsupported),
                                                (405, .relayUnsupported), (429, .unavailable), (503, .unavailable), (302, .relayInvalidReply)]
        for (status, expected) in cases {
            let client = RelayQuotaClient(baseURL: relay, apiKey: "sk-synthetic-secret", provider: .claude, transport: { self.response($0, status: status, body: "{}") },
                                          now: { self.now })
            do { _ = try await client.readQuota(); XCTFail("HTTP \(status) must fail") }
            catch let error as ClaudeQuotaError {
                XCTAssertEqual(error, expected)
                let text = error.errorDescription ?? ""
                XCTAssertFalse(text.isEmpty); XCTAssertFalse(text.contains("sk-synthetic-secret")); XCTAssertFalse(text.contains("relay.example"))
            }
        }
        let malformed: [(String, ClaudeQuotaError)] = [(#"{"soft_limit_usd":1}"#, .relayInvalidReply), ("not json", .relayInvalidReply),
                                                       (#"{"hard_limit_usd":"4000"}"#, .relayInvalidReply)]
        for (body, expected) in malformed {
            let client = RelayQuotaClient(baseURL: relay, apiKey: "sk-synthetic", provider: .claude, transport: {
                self.response($0, status: 200, body: $0.url?.path.hasSuffix("subscription") == true ? body : self.usage)
            }, now: { self.now })
            do { _ = try await client.readQuota(); XCTFail("A reply without a numeric limit must fail") }
            catch let error as ClaudeQuotaError { XCTAssertEqual(error, expected) }
        }
        let oversized = RelayQuotaClient(baseURL: relay, apiKey: "sk-synthetic", provider: .claude, transport: {
            self.response($0, status: 200, body: String(repeating: " ", count: RelayQuotaClient.maximumBodyBytes + 1))
        }, now: { self.now })
        do { _ = try await oversized.readQuota(); XCTFail("An oversized reply is not read") }
        catch let error as ClaudeQuotaError { XCTAssertEqual(error, .relayInvalidReply) }
        let disconnected = RelayQuotaClient(baseURL: relay, apiKey: "sk-synthetic", provider: .claude, transport: { _ in throw URLError(.notConnectedToInternet) },
                                            now: { self.now })
        do { _ = try await disconnected.readQuota(); XCTFail("A lost connection must fail") }
        catch let error as ClaudeQuotaError { XCTAssertEqual(error, .connectionFailed) }
    }

    func testOnlyAPlainHTTPOrHTTPSAddressAndAPrintableKeyAreAccepted() {
        XCTAssertEqual(RelayQuotaClient.validatedBaseURL(" https://relay.example/ ")?.absoluteString, "https://relay.example")
        XCTAssertEqual(RelayQuotaClient.validatedBaseURL("http://113.0.0.1:4000")?.absoluteString, "http://113.0.0.1:4000")
        XCTAssertEqual(RelayQuotaClient.validatedBaseURL("https://relay.example/claude")?.absoluteString, "https://relay.example/claude")
        for text in ["ftp://relay.example", "relay.example", "https://user:pass@relay.example", "https://relay.example?key=1", "https://relay.example#x", ""] {
            XCTAssertNil(RelayQuotaClient.validatedBaseURL(text), text)
        }
        XCTAssertEqual(RelayQuotaClient.validatedKey(" sk-abc_DEF-123 "), "sk-abc_DEF-123")
        for text in ["has a space", "short", "key\n", String(repeating: "k", count: 513), "密钥密钥密钥密钥"] {
            XCTAssertNil(RelayQuotaClient.validatedKey(text), text.unicodeScalars.count < 20 ? text : "long")
        }
    }
}
