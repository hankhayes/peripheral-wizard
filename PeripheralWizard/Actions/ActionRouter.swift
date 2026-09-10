import Foundation
import os

/// Turns mapped MIDI events into target actions. Discrete behaviors fire on the rising
/// edge (0 → >0); continuous behavior coalesces the value stream to ~60 Hz so a swept
/// slider doesn't flood the target.
@MainActor
final class ActionRouter {
    static let log = Logger(subsystem: "com.hank.PeripheralWizard", category: "actions")

    private struct Pending {
        let target: ActionTarget
        let actionID: String
        let value: Double
        let params: [String: String]
    }

    private var targets: [String: ActionTarget] = [:]
    private var lastValue: [InputSignature: Int] = [:]
    private var pending: [InputSignature: Pending] = [:]
    private var flushScheduled = false
    private let flushInterval: Duration = .milliseconds(16)

    init(targets: [ActionTarget] = [SpotifyLocalTarget(), HomeTarget(), HTTPTarget(), ShellTarget()]) {
        for target in targets { self.targets[target.id] = target }
    }

    func register(_ target: ActionTarget) {
        targets[target.id] = target
    }

    func route(_ event: MIDIEvent, mapping: Mapping) {
        guard let target = targets[mapping.targetID] else { return }

        switch mapping.behavior {
        case .continuous:
            let out = mapping.transform?.apply(event.value) ?? Double(event.value)
            pending[event.signature] = Pending(
                target: target, actionID: mapping.actionID, value: out, params: mapping.params)
            scheduleFlush()

        case .trigger, .momentary, .toggle:
            let previous = lastValue[event.signature] ?? 0
            if previous == 0 && event.value > 0 {
                fire(target, mapping.actionID, value: nil, params: mapping.params)
            }
        }

        lastValue[event.signature] = event.value
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: flushInterval)
            flushScheduled = false
            let batch = pending
            pending.removeAll()
            for (_, item) in batch {
                fire(item.target, item.actionID, value: item.value, params: item.params)
            }
        }
    }

    private func fire(
        _ target: ActionTarget, _ actionID: String, value: Double?, params: [String: String]) {
        let targetID = target.id
        Task {
            do {
                try await target.perform(actionID, value: value, params: params)
                Self.log.notice("fired \(actionID, privacy: .public) on \(targetID, privacy: .public) value=\(value?.description ?? "—", privacy: .public)")
            } catch {
                Self.log.error("action \(actionID, privacy: .public) on \(targetID, privacy: .public) FAILED: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
