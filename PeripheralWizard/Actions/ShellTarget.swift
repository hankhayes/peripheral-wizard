import Foundation

/// Runs a shell command, AppleScript, or Shortcut. `{value}` in the command/script is
/// replaced with the mapped control's value. (App is non-sandboxed, so Process works.)
struct ShellTarget: ActionTarget {
    let id = "shell"

    func perform(_ actionID: String, value: Double?, params: [String: String]) async throws {
        let (executable, arguments) = try ShellTarget.buildInvocation(
            actionID: actionID, value: value, params: params)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()   // fire-and-forget; don't block the caller on exit
    }

    /// Pure invocation construction — executable + args with `{value}` substituted.
    static func buildInvocation(
        actionID: String, value: Double?, params: [String: String]) throws -> (String, [String]) {
        let valueString = value.map { String(Int($0.rounded())) } ?? ""
        func substitute(_ s: String) -> String {
            s.replacingOccurrences(of: "{value}", with: valueString)
        }

        switch actionID {
        case "command":
            return ("/bin/zsh", ["-c", substitute(params["command"] ?? "")])
        case "osascript":
            return ("/usr/bin/osascript", ["-e", substitute(params["script"] ?? "")])
        case "shortcut":
            return ("/usr/bin/shortcuts", ["run", substitute(params["name"] ?? "")])
        default:
            throw ActionError.unknownAction(actionID)
        }
    }
}
