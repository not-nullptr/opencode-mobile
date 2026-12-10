import Foundation

/// The pairing payload as a link, so a client app can be handed a machine without a scan.
///
/// The scheme is `opencode` and the payload is byte for byte what the QR carries, so an app that
/// reads the code also understands the link. The opencode app does not declare the scheme yet, which
/// is why the screen checks with iOS before offering it and falls back to the code on screen.
nonisolated enum LocalPairingLink {
    static let scheme = "opencode"

    /// The link for a payload, or nil when the payload cannot be carried in a URL.
    static func url(payload: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "pair"
        components.queryItems = [URLQueryItem(name: "payload", value: payload)]
        return components.url
    }
}
