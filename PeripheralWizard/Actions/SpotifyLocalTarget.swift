import AppKit
import Foundation

/// Drives the local Spotify.app via Apple Events, using `NSAppleScript` (by-name) so
/// Spotify's own scripting dictionary resolves the commands — no generated headers, no
/// dependencies, no Premium, no OAuth.
///
/// Why `NSAppleScript` on the **main actor**, and not `AEDeterminePermissionToAutomateTarget`
/// or a background `ScriptingBridge` call:
/// - `AEDeterminePermissionToAutomateTarget(askUserIfNeeded:)` *blocks* until consent
///   resolves and, in practice, hangs (it doesn't service the reply) — a frozen action queue.
/// - A ScriptingBridge void command swallows Apple Event errors, so a denied/absent permission
///   looks like success while nothing happens.
/// - `NSAppleScript.executeAndReturnError` sends with `kAEWaitReply`, which pumps the run loop
///   while waiting — so on the main thread it triggers the standard "control Spotify" prompt
///   *without* deadlocking, and returns a real error dictionary (e.g. −1743 when denied).
struct SpotifyLocalTarget: ActionTarget {
    let id = "spotify"

    private static let bundleID = "com.spotify.client"

    func perform(_ actionID: String, value: Double?, params: [String: String]) async throws {
        let command: String
        // `play track` raises Spotify to the foreground; the other verbs don't. So after
        // playing a URI we hide Spotify (Cmd+H) to get it out of the way.
        var hideAfter = false
        switch actionID {
        case "playpause": command = "playpause"
        case "next":      command = "next track"
        case "previous":  command = "previous track"
        case "playUri":
            guard let uri = params["uri"].flatMap(Self.normalizeURI) else {
                throw ActionError.appUnavailable(
                    "No valid Spotify link or URI. In Spotify, right-click a playlist ▸ Share ▸ "
                    + "Copy Link, and paste it into this mapping.")
            }
            command = Self.playCommand(uri: uri)
            hideAfter = true
        case "volume":
            guard let value else { return }
            command = "set sound volume to \(max(0, min(100, Int(value.rounded()))))"
        default:
            throw ActionError.unknownAction(actionID)
        }
        let shouldHide = hideAfter
        try await MainActor.run { try Self.runScript(command, hideAfter: shouldHide) }
    }

    // MARK: Playlist / URI (pure, testable)

    /// Spotify's `play track` command accepts any **context** URI — playlists, albums, and
    /// artists, not just tracks — so a single "Play Playlist / URI" action covers all of them.
    static func playCommand(uri: String) -> String {
        "play track \"\(escapeForAppleScript(uri))\""
    }

    /// Normalizes a user-supplied Spotify reference into the canonical `spotify:type:id` URI
    /// that `play track` expects. Accepts either form the Spotify app hands out:
    ///   - a URI:  `spotify:playlist:37i9dQZF1DXcBWIGoYBM5M`
    ///   - a link: `https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=…`
    /// (including `intl-xx/` locale-prefixed links). Returns nil if it recognizes neither.
    static func normalizeURI(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        let kinds: Set<String> = ["track", "playlist", "album", "artist", "show", "episode"]

        if s.hasPrefix("spotify:") {
            let parts = s.split(separator: ":").map(String.init)
            guard parts.count >= 3, kinds.contains(parts[1]), !parts[2].isEmpty else { return nil }
            return "spotify:\(parts[1]):\(parts[2])"
        }

        guard let url = URL(string: s), url.host?.contains("spotify.com") == true else {
            return nil
        }
        var segments = url.pathComponents.filter { $0 != "/" }
        if let first = segments.first, first.hasPrefix("intl-") { segments.removeFirst() }
        guard segments.count >= 2, kinds.contains(segments[0]), !segments[1].isEmpty else {
            return nil
        }
        return "spotify:\(segments[0]):\(segments[1])"
    }

    /// Escapes a value for embedding inside an AppleScript double-quoted string literal.
    static func escapeForAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    @MainActor
    private static func runScript(_ command: String, hideAfter: Bool = false) throws {
        let source = "tell application id \"\(bundleID)\" to \(command)"
        guard let script = NSAppleScript(source: source) else {
            throw ActionError.appUnavailable("Spotify")
        }

        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)

        if let errorInfo {
            let code = (errorInfo[NSAppleScript.errorNumber] as? Int) ?? 0
            switch code {
            case -600, -609, -1728:   // app not running / invalid connection / can't get object
                throw ActionError.appUnavailable("Spotify isn't running")
            case -1743:               // errAEEventNotPermitted — automation denied
                throw ActionError.appUnavailable(
                    "Spotify automation isn't allowed — enable Peripheral Wizard for Spotify in "
                    + "System Settings ▸ Privacy & Security ▸ Automation")
            default:
                let message = (errorInfo[NSAppleScript.errorMessage] as? String)
                    ?? "Apple Event error \(code)"
                throw ActionError.appUnavailable("Spotify: \(message)")
            }
        }

        // Success. `play track` pulls Spotify to the front; send it straight back (Cmd+H).
        if hideAfter { hideSpotify() }
    }

    /// Hides Spotify (equivalent to Cmd+H). `play track` raises Spotify slightly after the
    /// event returns, so we hide immediately and once more a beat later to catch the late raise.
    @MainActor
    private static func hideSpotify() {
        hideSpotifyWindows()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated { hideSpotifyWindows() }
        }
    }

    @MainActor
    private static func hideSpotifyWindows() {
        _ = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .first?.hide()
    }
}
