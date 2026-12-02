import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An API key's allowance at a relay that serves the OpenAI-compatible billing
/// endpoints, as new-api and its forks do: one amount granted in all and one
/// amount used, with no cycle. Errors carry no key, host or reply text.
public actor RelayQuotaClient {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    /// A reply larger than this is not read.
    public static let maximumBodyBytes = 1_048_576

    private let baseURL: URL
    private let apiKey: String
    private let provider: AgentProvider
    private let transport: Transport
    private let now: @Sendable () -> Date
    private let revoked = RelayQuotaRevocation()

    public init(baseURL: URL, apiKey: String, provider: AgentProvider, transport: @escaping Transport,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.baseURL = baseURL; self.apiKey = apiKey; self.provider = provider
        self.transport = transport; self.now = now
    }

    /// The relay's address, when `text` is one: http or https, a host, and no
    /// query, fragment or user.
    public static func validatedBaseURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 2048, var parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.url
    }

    /// An API key: printable ASCII without spaces, long enough to be one.
    public static func validatedKey(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (8...512).contains(trimmed.utf8.count), trimmed.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return trimmed
    }

    /// A stable identity per relay, so moving to another relay drops the earlier reading.
    public static func scope(for baseURL: URL) -> String {
        ClaudeQuotaDecoder.digest("relay:" + (baseURL.host ?? "") + baseURL.path)
    }

    /// The allowance as the provider's snapshot: one window with no duration and no reset.
    public func readQuota() async throws -> QuotaSnapshot {
        guard !revoked.value, let subscriptionURL = Self.url(baseURL, "/v1/dashboard/billing/subscription"),
              let usageURL = Self.url(baseURL, "/v1/dashboard/billing/usage?" + Self.usageQuery(on: now())) else {
            throw CancellationError()
        }
        let subscription = try await get(subscriptionURL)
        let usage = try await get(usageURL)
        guard !revoked.value else { throw CancellationError() }
        let reading = try Self.decode(subscription: subscription, usage: usage)
        return QuotaSnapshot(buckets: [.allowance(.init(used: reading.used, limit: reading.limit), id: provider.rawValue)],
                             capturedAt: now(), accountScope: Self.scope(for: baseURL), resetCredits: nil)
    }

    /// The two billing replies as one reading. `hard_limit_usd` is what was
    /// granted in all; `total_usage` is what was used, in cents.
    public static func decode(subscription: Data, usage: Data) throws -> (used: Double, limit: Double) {
        let objects: [[String: Any]]
        do { objects = [try ClaudeQuotaDecoder.dictionary(subscription), try ClaudeQuotaDecoder.dictionary(usage)] }
        catch { throw ClaudeQuotaError.relayInvalidReply }
        guard let limit = ClaudeQuotaDecoder.number(objects[0]["hard_limit_usd"]), limit.isFinite, limit >= 0,
              let cents = ClaudeQuotaDecoder.number(objects[1]["total_usage"]), cents.isFinite, cents >= 0 else {
            throw ClaudeQuotaError.relayInvalidReply
        }
        return (used: cents / 100, limit: limit)
    }

    /// The relay ignores these dates and answers with the key's total; they keep the request well formed.
    static func usageQuery(on date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return "start_date=2000-01-01&end_date=" + formatter.string(from: date)
    }

    static func url(_ baseURL: URL, _ path: String) -> URL? {
        var root = baseURL.absoluteString
        while root.hasSuffix("/") { root.removeLast() }
        return URL(string: root + path)
    }

    /// The body of a successful reply, once its status is known to be one Pacer handles.
    private func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = ProviderQuotaRefreshPolicy.replyTimeout
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await transport(request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw error.code == .timedOut ? ClaudeQuotaError.timedOut : ClaudeQuotaError.connectionFailed
        } catch { throw ClaudeQuotaError.connectionFailed }
        switch response.statusCode {
        case 200: break
        case 401, 403: throw ClaudeQuotaError.relayInvalidKey
        case 404, 405, 501: throw ClaudeQuotaError.relayUnsupported
        case 429, 500...599: throw ClaudeQuotaError.unavailable
        default: throw ClaudeQuotaError.relayInvalidReply
        }
        guard data.count <= Self.maximumBodyBytes else { throw ClaudeQuotaError.relayInvalidReply }
        return data
    }

    public func shutdown() async { revoked.value = true }
    public nonisolated func invalidateSource() { revoked.value = true }
}

extension RelayQuotaClient: ClaudeQuotaConnection {
    public func currentAccountScope() async -> String? { revoked.value ? nil : Self.scope(for: baseURL) }
    public func organizations() async -> [ClaudeWebOrganization] { [] }
    public func currentSource() async -> ClaudeQuotaSource? { .relay }
    public func nextRetryAt() async -> Date? { nil }
}

/// The coordinator invalidates from any thread while a read is in flight.
private final class RelayQuotaRevocation: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return revoked }
        set { lock.lock(); revoked = newValue; lock.unlock() }
    }
}
