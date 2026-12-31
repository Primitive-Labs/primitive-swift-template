import Foundation

/// What a sign-out would lose. Signing out removes the member's data from
/// this device, with any edit the server does not have yet.
enum SignOutCheck: Equatable, Sendable {
    /// Every edit has reached the server.
    case clear
    /// This many edits have not.
    case unsent(Int)
    /// The device's edits could not be counted.
    case unknown

    /// The check for the pending-write counts `read` answers, one per db3.
    @MainActor
    static func evaluate(read: () async throws -> [Int]) async -> SignOutCheck {
        guard let counts = try? await read() else { return .unknown }
        let unsent = counts.reduce(0, +)
        return unsent > 0 ? .unsent(unsent) : .clear
    }

    /// The question's text, for a check that is not `.clear`.
    var warning: String {
        switch self {
        case .clear:
            return "Signing out removes your data from this device."
        case .unsent(1):
            return "1 edit hasn't been sent yet. Signing out removes it for good."
        case .unsent(let count):
            return "\(count) edits haven't been sent yet. Signing out removes them for good."
        case .unknown:
            return "The app couldn't check whether all your edits were sent. Signing out removes any that weren't."
        }
    }
}
