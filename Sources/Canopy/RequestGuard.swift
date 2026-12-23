import CanopyBrainClient

extension LiveSessionController {
    func allowRequest(_ text: String) -> Bool {
        guard RequestGuard.allows(text) else {
            statusLine = RequestGuard.refusal
            return false
        }
        return true
    }
}
