import Foundation
import LocalAuthentication

/// The check before an app opened with no connection shows its content: Face
/// ID, Touch ID or the device passcode, asked by the system. It is a screen in
/// the app; it does not encrypt what the device stores.
enum DeviceUnlock {
    /// Biometrics, or the device passcode in their place.
    static let policy = LAPolicy.deviceOwnerAuthentication

    /// Whether the app opens when the system cannot ask, and why it cannot: a
    /// device with no passcode has nothing to ask for. Any other reason keeps
    /// the app locked.
    static func opensUnasked(because reason: NSError?) -> Bool {
        reason?.domain == LAError.errorDomain && reason?.code == LAError.Code.passcodeNotSet.rawValue
    }

    /// Ask the device's owner to confirm. False when they cancel or fail.
    /// Cancelling the task takes the prompt down.
    static func evaluate() async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else { return opensUnasked(because: error) }
        let prompt = Prompt(context: context)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                context.evaluatePolicy(
                    policy, localizedReason: "Open the app without a connection"
                ) { confirmed, _ in
                    continuation.resume(returning: confirmed)
                }
            }
        } onCancel: {
            prompt.context.invalidate()
        }
    }

    /// Carries the context to the cancellation handler; `invalidate()` may be
    /// called from any thread.
    private struct Prompt: @unchecked Sendable {
        let context: LAContext
    }
}
