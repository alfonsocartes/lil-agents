import Foundation
import Observation

/// Holds the set of live sessions and applies incoming hook events to drive
/// each session's status. Main-actor bound — the UI observes it directly.
@MainActor
@Observable
final class SessionStore {
    /// Sessions sorted for display: attention-needing first, then working, then idle.
    private(set) var sessions: [Session] = []

    private var byID: [String: Session] = [:]
    /// Sessions the user dismissed manually. Keep them hidden while their
    /// current lifecycle is still emitting events; otherwise the next
    /// heartbeat would immediately put a removed row back in both surfaces.
    /// The timestamp lets us bound this set if a CLI never sends SessionEnd.
    private var removedAt: [String: Date] = [:]

    /// Last attention-state we actually fired a notification for, per
    /// session id. This does NOT mean "notify once per session" — it
    /// suppresses a repeat notification for the SAME status only when no
    /// intervening work happened, i.e. only until the next transition into
    /// `.working` (see `apply`, which clears the entry there) or an explicit
    /// `SessionEnd`. That's what makes it safe: a live session that goes
    /// idle → working → idle again notifies both times, because the
    /// `.working` heartbeat in between clears the entry.
    ///
    /// It exists as a layer independent of `byID` because `pruneStale` drops
    /// idle/waiting sessions from `byID` after `LilAgents.staleAfter` (1hr)
    /// of silence — if the CLI later emits another heartbeat for the SAME
    /// session_id with the SAME status (no `.working` in between, since the
    /// session was pruned precisely because it went quiet), `byID[id]` is
    /// nil, `previousStatus` looks like a brand-new session, and without
    /// this map `notifyIfNeeded` would fire a second "finished its turn"
    /// notification for a turn that ended an hour ago. Cleared on an
    /// explicit `SessionEnd` so a genuinely new session that recycles the
    /// same id can notify again, and aged out (on a much longer horizon than
    /// `byID` itself) in `pruneStale` so a session that never gets an
    /// explicit `SessionEnd` — e.g. the CLI crashed — can't leak an entry
    /// here forever.
    private var lastNotified: [String: (status: SessionStatus, at: Date)] = [:]

    /// Fires a system notification on attention transitions (see
    /// `notifyIfNeeded` below). Optional so SessionStore carries no hard
    /// dependency on UserNotifications (e.g. for tests) — AppDelegate wires
    /// this in before the listener starts. Typed as the `SessionNotifying`
    /// protocol (not the concrete `Notifier`) so tests can inject a spy that
    /// records notifications without touching `UNUserNotificationCenter`.
    var notifier: (any SessionNotifying)?

    /// Test seam: the store's clock. Production keeps the default (`Date()`),
    /// so behavior is unchanged; tests set it to advance time deterministically
    /// when exercising `lastNotified` aging and `pruneStale`.
    var now: () -> Date = { Date() }

    /// Aggregate state across all sessions — drives the menu bar / header icon.
    /// Priority (most attention-worthy first): needsInput > idle > working > none.
    enum Attention { case needsInput, idle, working, none }

    var attention: Attention {
        if sessions.contains(where: { $0.status == .waitingApproval }) { return .needsInput }
        if sessions.contains(where: { $0.status == .idle }) { return .idle }
        if sessions.contains(where: { $0.status == .working }) { return .working }
        return .none
    }

    /// Apply a single hook event. Called on the main actor from the listener.
    func apply(_ event: HookEvent) {
        let id = event.resolvedSessionID

        switch event.event {
        case "SessionEnd":
            endLifecycle(id)
            return
        case "SessionStart":
            // SessionStart always begins fresh presentation state. Besides
            // allowing a dismissed id to reappear, this prevents terminal
            // metadata from a previous lifecycle leaking into a resumed or
            // reset session that happens to reuse the same id.
            byID[id] = nil
            removedAt[id] = nil
            lastNotified[id] = nil
        default:
            break
        }

        if removedAt[id] != nil {
            // Keep an actively emitting dismissed session hidden, while
            // allowing the stale-entry cleanup below to reclaim abandoned ids.
            removedAt[id] = now()
            return
        }

        switch event.event {
        case "SubagentStop":
            // A subagent finished — the parent session is still working. Touch
            // only the timestamp so it isn't pruned, don't flip to idle.
            if var s = byID[id] { s.lastUpdate = now(); byID[id] = s; rebuild() }
            return
        default:
            break
        }

        let status = Self.status(for: event)
        // nil for a session seen for the first time — treated as "no prior
        // attention state" below, so a session that arrives already idle or
        // waitingApproval still notifies once.
        let previousStatus = byID[id]?.status

        if var s = byID[id] {
            if let status { s.status = status }
            if let cwd = event.cwd, !cwd.isEmpty { s.cwd = cwd }
            if let tty = event.tty, !tty.isEmpty { s.tty = tty }
            if event.terminalKind != .unknown { s.terminal = event.terminalKind }
            if let v = event.wezterm_pane, !v.isEmpty { s.weztermPane = v }
            if let v = event.wezterm_socket, !v.isEmpty { s.weztermSocket = v }
            if let v = event.wezterm_exe, !v.isEmpty { s.weztermExe = v }
            if let v = event.tmux_pane, !v.isEmpty { s.tmuxPane = v }
            if let v = event.tmux_socket, !v.isEmpty { s.tmuxSocket = v }
            if let v = event.tmux_host, let kind = TerminalKind(rawValue: v) { s.tmuxHost = kind }
            if let v = event.host_tty, !v.isEmpty { s.hostTTY = v }
            s.lastUpdate = now()
            byID[id] = s
        } else {
            byID[id] = Session(
                id: id,
                tool: event.agentTool,
                status: status ?? .working,
                cwd: event.cwd,
                tty: event.tty,
                lastUpdate: now(),
                terminal: event.terminalKind,
                weztermPane: event.wezterm_pane,
                weztermSocket: event.wezterm_socket,
                weztermExe: event.wezterm_exe,
                tmuxPane: event.tmux_pane,
                tmuxSocket: event.tmux_socket,
                tmuxHost: event.tmux_host.flatMap(TerminalKind.init(rawValue:)),
                hostTTY: event.host_tty
            )
        }

        // A transition into `.working` means real work is happening again —
        // any stale suppression entry for this id no longer applies. Checked
        // against the merged/created session's *actual* status (not the
        // local `status` var) so this applies uniformly to both the
        // existing-session branch above (where `status` may be nil and the
        // prior status carries over unchanged) and the new-session branch
        // (where a nil `status` still resolves to `.working`). See
        // `lastNotified`'s doc comment for what this suppression layer means.
        if byID[id]?.status == .working {
            lastNotified[id] = nil
        }

        rebuild()
        notifyIfNeeded(id: id, previousStatus: previousStatus)
    }

    /// Remove a session from the overlay and menu-bar list for its current
    /// lifecycle. Hook events from that same lifecycle are ignored until
    /// `SessionEnd`; a later `SessionStart` with the same id is treated as a
    /// fresh session and becomes visible again.
    func remove(_ id: String) {
        byID[id] = nil
        removedAt[id] = now()
        lastNotified[id] = nil
        rebuild()
    }

    /// Idempotently end a lifecycle, whether the signal came from a CLI
    /// SessionEnd hook or from the owning process exiting. Tombstones the id
    /// so a late Stop/Notification cannot revive the row; SessionStart still
    /// clears that tombstone for a new lifecycle.
    func endLifecycle(_ id: String) {
        byID[id] = nil
        removedAt[id] = now()
        lastNotified[id] = nil
        rebuild()
    }

    /// Drops a single visible row without setting a `removedAt` tombstone.
    /// Used when hiding background sessions so toggling them back on accepts
    /// subsequent events from agents that are still running.
    func hide(_ id: String) {
        guard byID.removeValue(forKey: id) != nil else { return }
        rebuild()
    }

    /// Drops visible rows without SessionEnd or dismiss tombstones. Used
    /// when session tracking is switched off so a later re-enable can
    /// accept events from a CLI that is still running, while a session that
    /// already ended or that the user removed stays gone.
    func resetAll() {
        byID.removeAll()
        rebuild()
    }

    /// Fires the notifier on each transition INTO an attention state
    /// (working → idle/waitingApproval, or a brand-new session that arrives
    /// already in one of those states). Never fires for `.working`, and
    /// never re-fires while a session stays in the same attention state
    /// across subsequent events (e.g. repeated Notification events while
    /// still waitingApproval) — but DOES fire again for a later, separate
    /// idle/waitingApproval transition once the session has passed back
    /// through `.working` in between. This is not "once per session, ever":
    /// a session that finishes its turn multiple times notifies multiple
    /// times, as long as each finish is preceded by renewed work.
    ///
    /// `previousStatus` (derived from in-memory `byID`) isn't sufficient on
    /// its own: it goes back to nil once `pruneStale` drops the session, so
    /// a later heartbeat for the same session_id looks like a brand-new
    /// session again. The `lastNotified[id]` checks below are an additional
    /// suppression layer on top of the existing transition-once logic — they
    /// only matter when no `.working` heartbeat has been observed since the
    /// last notification for this id (see `apply`, which clears the entry on
    /// every transition into `.working`, and `lastNotified`'s doc comment
    /// for the full rationale). They don't change behavior for the normal
    /// in-memory case; they only stop a duplicate notification from firing
    /// after `byID` has forgotten the session but no genuine new work
    /// happened.
    private func notifyIfNeeded(id: String, previousStatus: SessionStatus?) {
        guard let session = byID[id] else { return }
        if session.status == .waitingApproval, previousStatus != .waitingApproval,
           lastNotified[id]?.status != .waitingApproval {
            notifier?.notify(session: session, reason: .approval)
            lastNotified[id] = (status: .waitingApproval, at: now())
        } else if session.status == .idle, previousStatus != .idle,
                  lastNotified[id]?.status != .idle {
            notifier?.notify(session: session, reason: .idle)
            lastNotified[id] = (status: .idle, at: now())
        }
    }

    /// Map an event to a status transition, or nil to leave status unchanged.
    private static func status(for event: HookEvent) -> SessionStatus? {
        switch event.event {
        case "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PreInvocation", "PostInvocation":
            return .working
        case "PermissionRequest":                       // Codex
            return .waitingApproval
        case "Notification":
            switch event.notification_type {
            case "permission_prompt", "agent_needs_input":
                return .waitingApproval
            case "idle_prompt", "agent_completed", "task_complete":
                return .idle
            default:
                return nil                              // unknown notification: no change
            }
        case "Stop":
            switch event.reason {
            case "channel_closed", "shutdown":
                return nil
            default:
                return .idle
            }
        case "StopFailure", "StopCancelled":
            return .idle
        default:
            return nil
        }
    }

    // `internal` (not `private`) so tests can drive prune behavior directly
    // with an injected clock, rather than waiting on the 30s interval timer.
    //
    // `protecting` carries the ids the coordinator can prove are still alive
    // (their owning process is being watched for exit). Silence is only a
    // liveness proxy for the rows we have nothing better for — applied to a
    // verified-live session it deletes an agent the user left idle and can
    // still jump back to. Defaulted so direct callers keep the old behavior.
    func pruneStale(protecting protectedIDs: Set<String> = []) {
        let cutoff = now().addingTimeInterval(-LilAgents.staleAfter)
        let before = byID.count
        byID = byID.filter { $0.value.lastUpdate >= cutoff || protectedIDs.contains($0.key) }
        if byID.count != before { rebuild() }

        // Bound `lastNotified`'s growth for sessions that never get an
        // explicit SessionEnd (e.g. the CLI crashed). Use a much longer
        // horizon than `byID`'s own staleAfter so the "heartbeat arrives
        // after byID already pruned it" suppression case above keeps
        // working across realistic gaps, while still guaranteeing this map
        // can't grow unboundedly over a long-running lil agents process.
        let notifiedCutoff = now().addingTimeInterval(-LilAgents.staleAfter * 24)
        lastNotified = lastNotified.filter { $0.value.at >= notifiedCutoff }

        // A dismissed session with no further events is no longer useful to
        // suppress after the same bounded horizon. Active dismissed sessions
        // refresh their timestamp in `apply`, so they remain hidden while they
        // continue to emit heartbeats.
        removedAt = removedAt.filter { $0.value >= notifiedCutoff }
    }

    private func rebuild() {
        sessions = byID.values.sorted { a, b in
            func rank(_ s: SessionStatus) -> Int {
                switch s {
                case .waitingApproval: return 0
                case .idle: return 1        // idle = "waiting for you", surface above working
                case .working: return 2
                }
            }
            let ra = rank(a.status), rb = rank(b.status)
            if ra != rb { return ra < rb }
            return a.lastUpdate > b.lastUpdate
        }
    }
}

#if DEBUG
extension SessionStore {
    /// Preview-only: a store pre-seeded with fixed sessions, bypassing the event
    /// pipeline. Lives in this file so it can reach the file-private `sessions`
    /// setter. Never compiled into release.
    static func previewStore(_ sessions: [Session]) -> SessionStore {
        let store = SessionStore()
        store.sessions = sessions
        return store
    }
}
#endif
