import Foundation

enum ActionError: LocalizedError {
    case appUnavailable(String)
    case unknownAction(String)
    case invalidURL(String)
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .appUnavailable(let name): return "\(name) isn't available or scriptable."
        case .unknownAction(let id):    return "Unknown action \"\(id)\"."
        case .invalidURL(let s):        return "Invalid URL: \"\(s)\"."
        case .http(let code):           return "HTTP request failed with status \(code)."
        }
    }
}

/// A plugin that can perform actions in response to mapped controls. Local Spotify is
/// the first conformer; HTTP / shell / Hue join later behind this same interface.
protocol ActionTarget: Sendable {
    var id: String { get }
    var displayName: String { get }
    func actions() -> [ActionSpec]
    func perform(_ actionID: String, value: Double?, params: [String: String]) async throws
}

extension ActionTarget {
    /// Default metadata comes from the shared catalog so targets don't restate it.
    var displayName: String { TargetCatalog.target(id)?.displayName ?? id }
    func actions() -> [ActionSpec] { TargetCatalog.target(id)?.actions ?? [] }
}
