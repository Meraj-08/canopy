import Foundation

package typealias BrainTransportPong = @MainActor @Sendable (Bool) -> Void
package typealias BrainTransportPing = @MainActor @Sendable (@escaping BrainTransportPong) -> Void

extension URLSessionWebSocketTask {
    /// WebSocket control traffic is independent of the Brain's task and media messages.
    var healthPing: BrainTransportPing {
        { completion in
            self.sendPing { error in
                let received = error == nil
                Task { @MainActor in completion(received) }
            }
        }
    }
}
