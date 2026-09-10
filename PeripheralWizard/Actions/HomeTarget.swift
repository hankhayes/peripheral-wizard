import Foundation

/// Controls HomeKit — indirectly. Native macOS has no HomeKit framework, so this target
/// drives the user's **Shortcuts** (which *can* control the Home) via `/usr/bin/shortcuts`.
/// `runShortcut` just runs a shortcut by name; `runShortcutValue` pipes a fader's value into
/// the shortcut's input (write it to a temp file, pass `--input-path`) for dimmers/volume.
/// App is non-sandboxed, so Process works. Fire-and-forget, like ShellTarget.
struct HomeTarget: ActionTarget {
    let id = "home"

    func perform(_ actionID: String, value: Double?, params: [String: String]) async throws {
        var inputPath: String?
        if actionID == "runShortcutValue", let value {
            inputPath = try Self.writeValueFile(Int(value.rounded()))
        }
        let args = try Self.arguments(
            actionID: actionID, name: params["shortcut"] ?? "", inputPath: inputPath)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = args
        try process.run()   // fire-and-forget; last value wins on a dimmer sweep
    }

    /// Pure argument construction for `shortcuts` — testable offline.
    static func arguments(actionID: String, name: String, inputPath: String?) throws -> [String] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ActionError.appUnavailable(
                "No shortcut selected. Pick one of your Shortcuts in this mapping.")
        }
        switch actionID {
        case "runShortcut":
            return ["run", trimmed]
        case "runShortcutValue":
            guard let inputPath else { return ["run", trimmed] }   // no value → plain run
            return ["run", trimmed, "--input-path", inputPath]
        default:
            throw ActionError.unknownAction(actionID)
        }
    }

    /// Writes the numeric value to a temp text file and returns its path. The bound shortcut
    /// reads it from its input ("Get Text from Shortcut Input" ▸ use as a number).
    static func writeValueFile(_ value: Int) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pw-home-value.txt")
        try String(value).write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    /// Lists the user's shortcuts (`shortcuts list`), for the editor's live picker. Runs off
    /// the main actor; returns names sorted/deduped. Empty on failure — the editor copes.
    static func availableShortcuts() async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
                process.arguments = ["list"]
                let pipe = Pipe()
                process.standardOutput = pipe
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let names = String(decoding: data, as: UTF8.self)
                        .split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    let unique = Array(Set(names)).sorted { $0.lowercased() < $1.lowercased() }
                    continuation.resume(returning: unique)
                } catch {
                    continuation.resume(returning: [])
                }
            }
        }
    }
}
