import os

/// Entries in the macOS unified log, so problems the popup showed briefly can be read later:
/// `/usr/bin/log show --last 1d --predicate 'subsystem == "app.walkingpad.native"'`.
extension Logger {
    static let app = Logger(subsystem: "app.walkingpad.native", category: "app")
    static let bluetooth = Logger(subsystem: "app.walkingpad.native", category: "bluetooth")

    /// Records an error message the popup now shows; call from the message's `didSet`.
    func shown(_ message: String?, replacing old: String?) {
        guard let message, message != old else { return }
        error("\(message, privacy: .public)")
    }
}
