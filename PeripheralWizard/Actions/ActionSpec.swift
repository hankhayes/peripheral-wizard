import Foundation

/// Whether an action fires once (discrete) or tracks a value (continuous).
enum ActionKind: String, Codable, Sendable {
    case discrete
    case continuous
}

/// Where a `.dynamicOptions` picker sources its choices at edit time (resolved live by the
/// editor, not baked into the static catalog). Shortcuts is the only source today.
enum DynamicOptionSource: Hashable, Sendable {
    case shortcuts
}

/// A per-action configuration field the editor renders (URL, shell command, etc.).
struct ParamSpec: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case text
        case multiline
        case options([String])
        case dynamicOptions(DynamicOptionSource)   // live picker (e.g. the user's Shortcuts)
    }
    let key: String
    let title: String
    let placeholder: String
    let kind: Kind
    var defaultValue: String = ""

    var id: String { key }
}

/// One action a target advertises, e.g. Spotify "Volume" (continuous 0–100).
struct ActionSpec: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let kind: ActionKind
    let range: ClosedRange<Double>?    // native output range for continuous actions
    var params: [ParamSpec] = []
}

/// A target and the actions it offers — metadata the editor binds to.
struct TargetSpec: Identifiable, Sendable {
    let id: String
    let displayName: String
    let symbol: String
    let actions: [ActionSpec]
}

/// The catalog of targets the UI can map to.
enum TargetCatalog {
    static let all: [TargetSpec] = [spotify, home, http, shell]

    static func target(_ id: String) -> TargetSpec? {
        all.first { $0.id == id }
    }

    static func action(target: String, action: String) -> ActionSpec? {
        self.target(target)?.actions.first { $0.id == action }
    }

    // MARK: Targets

    private static let spotify = TargetSpec(
        id: "spotify", displayName: "Spotify", symbol: "music.note", actions: [
            ActionSpec(id: "playpause", title: "Play / Pause", kind: .discrete, range: nil),
            ActionSpec(id: "next", title: "Next Track", kind: .discrete, range: nil),
            ActionSpec(id: "previous", title: "Previous Track", kind: .discrete, range: nil),
            ActionSpec(id: "playUri", title: "Play Playlist / URI", kind: .discrete, range: nil,
                       params: [
                ParamSpec(key: "uri", title: "Playlist / track link or URI",
                          placeholder: "spotify:playlist:… or https://open.spotify.com/playlist/…",
                          kind: .text),
            ]),
            ActionSpec(id: "volume", title: "Volume", kind: .continuous, range: 0...100),
        ])

    // Native macOS has no HomeKit framework, so "Home" drives HomeKit *through Shortcuts*:
    // the user picks one of their own Shortcuts (which control the Home). The value action
    // pipes a fader's 0–127 into the shortcut's input for dimmers/volume.
    private static let home = TargetSpec(
        id: "home", displayName: "Home", symbol: "house.fill", actions: [
            ActionSpec(id: "runShortcut", title: "Run Home Shortcut", kind: .discrete, range: nil,
                       params: [homeShortcutParam]),
            ActionSpec(id: "runShortcutValue", title: "Run Shortcut with Value",
                       kind: .continuous, range: 0...127, params: [homeShortcutParam]),
        ])

    private static let homeShortcutParam = ParamSpec(
        key: "shortcut", title: "Shortcut", placeholder: "Choose a shortcut",
        kind: .dynamicOptions(.shortcuts))

    private static let http = TargetSpec(
        id: "http", displayName: "HTTP Webhook", symbol: "network", actions: [
            ActionSpec(id: "request", title: "Send Request", kind: .discrete, range: nil,
                       params: httpParams),
            ActionSpec(id: "requestValue", title: "Send Request (with value)",
                       kind: .continuous, range: 0...127, params: httpParams),
        ])

    private static let httpParams: [ParamSpec] = [
        ParamSpec(key: "url", title: "URL", placeholder: "https://host/path?v={value}", kind: .text),
        ParamSpec(key: "method", title: "Method", placeholder: "",
                  kind: .options(["GET", "POST", "PUT"]), defaultValue: "GET"),
        ParamSpec(key: "body", title: "Body", placeholder: "{ \"value\": {value} }", kind: .multiline),
    ]

    private static let shell = TargetSpec(
        id: "shell", displayName: "Shell / Script", symbol: "terminal", actions: [
            ActionSpec(id: "command", title: "Shell Command", kind: .discrete, range: nil, params: [
                ParamSpec(key: "command", title: "Command", placeholder: "osascript -e 'beep'", kind: .text),
            ]),
            ActionSpec(id: "osascript", title: "AppleScript", kind: .discrete, range: nil, params: [
                ParamSpec(key: "script", title: "Script",
                          placeholder: "display notification \"Pad {value}\"", kind: .multiline),
            ]),
            ActionSpec(id: "shortcut", title: "Run Shortcut", kind: .discrete, range: nil, params: [
                ParamSpec(key: "name", title: "Shortcut name", placeholder: "My Shortcut", kind: .text),
            ]),
        ])
}
