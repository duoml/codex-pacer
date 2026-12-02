import Foundation

/// The result of the actual navigation operation, rather than a preflight
/// prediction. Bringing forward the app that started a Claude session counts
/// as opening it; an SSH Terminal handoff cannot confirm that it opened.
public enum ActivityOpenOutcome: Equatable, Sendable {
    case openedConversation
    case openedApplication
    case dispatchedTerminal
    /// Nothing is left to open: the task has ended and its window is gone.
    /// The click counts as having seen it.
    case acknowledged
    case failed(String)
}
