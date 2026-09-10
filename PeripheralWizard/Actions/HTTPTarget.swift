import Foundation

/// Generic webhook target — the universal escape hatch. The URL and body are templates
/// where `{value}` is replaced with the mapped control's value.
struct HTTPTarget: ActionTarget {
    let id = "http"

    func perform(_ actionID: String, value: Double?, params: [String: String]) async throws {
        let request = try HTTPTarget.buildRequest(actionID: actionID, value: value, params: params)
        let (_, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ActionError.http(http.statusCode)
        }
    }

    /// Pure request construction — templated substitution, method, body. Testable offline.
    static func buildRequest(
        actionID: String, value: Double?, params: [String: String]) throws -> URLRequest {
        let valueString = value.map { String(Int($0.rounded())) } ?? ""
        func substitute(_ s: String) -> String {
            s.replacingOccurrences(of: "{value}", with: valueString)
        }

        let urlString = substitute(params["url"] ?? "")
        guard let url = URL(string: urlString), url.scheme != nil else {
            throw ActionError.invalidURL(urlString)
        }

        var request = URLRequest(url: url)
        request.httpMethod = (params["method"] ?? "GET").uppercased()
        if let body = params["body"], !body.isEmpty {
            request.httpBody = substitute(body).data(using: .utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }
}
