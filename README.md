# Peripheral Wizard

Turn MIDI controllers — DJ boards, drum-pad controllers, fader banks — into physical
remotes for your Mac and smart home. A single native SwiftUI macOS app with **no runtime,
no `node_modules`, no web server, and zero external Swift package dependencies** (only Apple
frameworks: CoreMIDI, SwiftUI, Foundation, AppKit). MIDI comes in through CoreMIDI; mapped
controls dispatch to pluggable action targets. Built to sit quietly on a Mac Mini home server.

## What it does

- **Discovers devices, then learns their controls.** Connected MIDI sources appear in the
  sidebar (hot-plug aware; devices you've set up stay listed even when unplugged). MIDI doesn't
  advertise a board's physical controls, so you set a device up with a deliberate **Discovery
  phase**: actuate each knob/pad/button and it's added to the inventory, its type inferred
  (button, toggle, slider, knob, pad) from the values it sends. Once set up, the device locks —
  no phantom controls — and you toggle discovery back on any time from the toolbar.
- **Three ways to view a device:**
  - **Grid** — a card per control with a live value bar, type picker, editable label, and mapping.
  - **List** — a Finder-style column list you can reorder; Tab hops between control-name fields.
  - **Builder** — a 2D snap-grid *physical replica* of the board. Place knob / slider / pad
    widgets, bind each to a discovered control (dropdown or touch-to-bind), and watch them move
    with the hardware live. Edit mode drops into a blueprint look with a CRT power-on animation.
- **Maps controls to actions.** For any control, pick a target, an action, and a **behavior**
  (Trigger / Momentary / Toggle / Continuous). Continuous controls get an output range with
  optional invert, plus per-target parameter fields.
- **Scenes.** Each device can hold several named mapping sets; exactly one is active at a time,
  so the same pads can drive different things (switch from a toolbar menu).
- **LED feedback.** For controllers whose pad/button LEDs echo the note they send, mapped
  controls light up on the board — a flash on tap, with a per-device On/Off toggle.
- **Remembers everything.** Each device's controls, scenes, mappings, and Builder layout persist
  as JSON in `~/Library/Application Support/PeripheralWizard/`, keyed by device name/model so they
  survive unplug/replug.

## Targets

| Target | Actions |
| --- | --- |
| **Spotify** (local app, via Apple Events) | Play/Pause, Next, Previous, Volume, and **Play Playlist / URI** — bind a `spotify:playlist:…` URI or an `open.spotify.com` share link to a pad. |
| **Home** (HomeKit via Shortcuts) | *Run Home Shortcut* (discrete) and *Run Shortcut with Value* (pipe a fader's 0–127 into a shortcut's input for dimming/volume). Picks from a live list of your Shortcuts. |
| **HTTP Webhook** | Templated GET/POST/PUT — `{value}` is substituted into the URL and body. |
| **Shell / Script** | Run a shell command, an AppleScript, or a Shortcut by name; `{value}` substituted. |

> **Why Shortcuts for Home?** Native macOS has no HomeKit framework, so the dependency-free path
> to your Home is to drive Shortcuts you've already authored (which control the Home) via the
> `shortcuts` CLI.

## Requirements

- macOS 14 or later.
- To build: [XcodeGen](https://github.com/yonyz/XcodeGen) (`brew install xcodegen`) and Xcode
  (Swift 6 toolchain).

## Build & run

```sh
xcodegen generate                  # regenerate PeripheralWizard.xcodeproj from project.yml
open PeripheralWizard.xcodeproj     # then Run (⌘R), or build from the command line:

xcodebuild -project PeripheralWizard.xcodeproj -scheme PeripheralWizard \
  -configuration Debug -destination 'platform=macOS' build
open ~/Library/Developer/Xcode/DerivedData/PeripheralWizard-*/Build/Products/Debug/PeripheralWizard.app
```

> The Xcode project is **generated from `project.yml`** and is not the source of truth — don't
> hand-edit `PeripheralWizard.xcodeproj`. Re-run `xcodegen generate` whenever you **add or remove**
> a source file (sources are globbed from `PeripheralWizard/` at generation time).

The app is **non-sandboxed** and **ad-hoc signed** ("Sign to Run Locally") — it needs Apple Events,
`Process`, and network access without extra entitlement friction.

## First run & permissions

- The first time a **Spotify** or **Home/Shortcuts** mapping fires, macOS raises an
  **Automation / Privacy prompt** ("PeripheralWizard wants to control …"). Approve it (System
  Settings ▸ Privacy & Security ▸ Automation). Spotify must be running for Spotify control.
- **HTTP** and **Shell** targets need no prompt.

## Testing without hardware

Enable the **IAC Driver** in *Audio MIDI Setup* (Window ▸ Show MIDI Studio ▸ double-click IAC
Driver ▸ "Device is online"). It shows up as a MIDI source; send test messages to it and watch
the inventory react:

```sh
brew install sendmidi
sendmidi dev "IAC Driver Bus 1" cc 7 64     # a fader move
sendmidi dev "IAC Driver Bus 1" on 36 100   # a pad hit
```

## Project layout

```
project.yml                        XcodeGen spec (source of truth for the Xcode project)
CLAUDE.md                          Deep architecture / gotchas notes for contributors
PeripheralWizard/
  PeripheralWizardApp.swift        @main, NavigationSplitView
  Info.plist                       NSAppleEventsUsageDescription, etc.
  PeripheralWizard.entitlements    apple-events + network client (non-sandboxed)
  MIDI/
    MIDIEvent.swift                MIDIEvent, MIDIKind, InputSignature
    MIDIDecoder.swift              pure UMP → MIDIEvent decoding (offline-testable)
    MIDIEncoder.swift              pure signature → LED note (mirror of the decoder)
    MIDIEngine.swift               CoreMIDI client / in + out ports, hot-plug, receive
    HighResCC.swift                collapses 14-bit MSB/LSB CC pairs into one control
  Model/
    AppModel.swift                 @Observable @MainActor state; ingest + routing
    Control.swift                  inventory entry + type inference
    Mapping.swift                  Mapping, Behavior, Transform
    Scene.swift                    MappingScene — a named mapping set
    Layout.swift                   LayoutWidget / ControllerLayout (Builder placement)
    ProfileStore.swift             per-device profiles JSON (controls + scenes + layout)
    MappingStore.swift             legacy flat mappings JSON (migrated once, then retired)
  Actions/
    ActionSpec.swift               target / action / param catalog the editor binds to
    ActionTarget.swift             plugin protocol + errors
    ActionRouter.swift             rising-edge detection + ~60 Hz continuous coalescing
    SpotifyLocalTarget.swift       NSAppleScript (by-name) Apple Events
    HomeTarget.swift               HomeKit via the Shortcuts CLI
    HTTPTarget.swift               templated webhook
    ShellTarget.swift              shell command / osascript / shortcut
  Views/
    DeviceListView.swift           sidebar (connected + saved-offline)
    InputInventoryView.swift       grid / list views, toolbar, scene + LED controls
    BuilderView.swift              physical-replica canvas + edit mode
    MappingEditorView.swift        the mapping editor sheet
```

## Design notes

- **No web/HTTP layer between UI and engine.** MIDI events flow straight into SwiftUI's
  `@Observable` state on the main actor — the CoreMIDI receive block decodes on its high-priority
  thread (pure, no shared state) then hops to the main actor to ingest.
- **Device identity is keyed by name/model**, not the transient `MIDIUniqueID`, so mappings and
  layouts survive unplug/replug.
- **Testable core.** The executable logic — MIDI decoding/encoding, the high-res CC filter, grid
  snapping, request/invocation builders — lives in pure functions so it can be verified with a
  standalone `swiftc` harness (there's no XCTest target). `xcodebuild` is the build source of truth.
- **Zero external Swift package dependencies** — the owner's priority is as little bloat as possible.

For the full architecture, threading model, and hard-won platform gotchas, see
[`CLAUDE.md`](CLAUDE.md).

## Roadmap

- **Endless-encoder knobs.** Distinguish true rotary encoders (relative deltas, no end stop) from
  absolute-position sliders.
- **Help screen** describing each control kind and how types are inferred.
- **Per-control emoji** for at-a-glance recognition across the grid, list, and Builder.
- **Background running** — `MenuBarExtra` + a LaunchAgent for start-at-login.
- **Philips Hue (direct LAN)** target for lower-latency lighting without the Shortcuts hop.
- **Richer LED feedback** — per-mapping colors, driving output-only LEDs, and reflecting toggle state.
