import Foundation
import PacerCore

extension RelayQuotaClient {
    /// The app's own session: no cookies, no cache, and a redirect is refused,
    /// so the key only ever reaches the relay it belongs to.
    public init(baseURL: URL, apiKey: String, provider: AgentProvider, timeout: TimeInterval = ProviderQuotaRefreshPolicy.replyTimeout) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = min(60, max(1, timeout))
        configuration.timeoutIntervalForResource = min(65, max(2, timeout + 3))
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: RelayQuotaSessionDelegate(), delegateQueue: nil)
        self.init(baseURL: baseURL, apiKey: apiKey, provider: provider, transport: { request in
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw ClaudeQuotaError.relayInvalidReply }
            return (data, response)
        })
    }
}

/// A relay's API key lives in the login keychain, one item per module.
public enum RelayQuotaKeychain {
    public static let service = "Codex Pacer relay quota"
    public static func store(for provider: AgentProvider) -> MacCredentialStore {
        MacCredentialStore(service: service, account: provider.rawValue, label: "Codex Pacer relay quota " + provider.rawValue)
    }
    public static func key(for provider: AgentProvider) -> String? {
        store(for: provider).read().flatMap { String(data: $0, encoding: .utf8) }
    }
    public static func hasKey(for provider: AgentProvider) -> Bool { store(for: provider).exists }
    @discardableResult public static func save(_ key: String, for provider: AgentProvider) -> Bool {
        store(for: provider).save(Data(key.utf8))
    }
    public static func remove(for provider: AgentProvider) { store(for: provider).remove() }
}

private final class RelayQuotaSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
