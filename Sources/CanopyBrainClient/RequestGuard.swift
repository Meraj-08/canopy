package enum RequestGuard {
    package static let refusal = "Your request seems to contain a password, code or card number, so Canopy stopped. Please type it into the app yourself."

    package static func allows(_ text: String) -> Bool {
        !RequestSecrets.blocks(text)
    }
}
