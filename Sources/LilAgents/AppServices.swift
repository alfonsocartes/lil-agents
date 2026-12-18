import Foundation

/// Composition root for the long-lived objects the UI needs.
///
/// Held as a *stored property* on `AppDelegate` (`let services = AppServices()`),
/// not built inside `applicationDidFinishLaunching`: a future `MenuBarExtra`
/// renders its label before `applicationDidFinishLaunching` runs, so anything
/// constructed there would still be nil when the menu first draws.
///
/// These instances must never be re-created by a SwiftUI `@State`/`@StateObject`
/// in the `App` struct — that would produce a second `SessionStore`, separate
/// from the one `EventListener` writes into, and the menu would silently render
/// empty. Views receive the instances owned here.
///
/// `EventListener`, `Notifier` and `HotKeyCenter` deliberately stay private to
/// `AppDelegate`: no view needs them.
@MainActor
final class AppServices {
    /// Live session state; the single instance `EventListener` writes into.
    let store = SessionStore()

    /// Notification preferences, persisted to `UserDefaults`.
    let settings = AppSettings()

    /// Claude/Codex/Grok usage-tracking state (percent + reset time per
    /// window), shown in the menu-bar icon, overlay header, and dropdown
    /// when the user opts in via Settings. Constructed after `settings`
    /// (needs it for the three opt-in toggles) and before `overlay` (passed
    /// into `OverlayController` so `show()` can trigger a refresh).
    let usage: UsageStore

    /// Stay-awake (lid-closed) control backing the menu item.
    let awake = StayAwakeController()

    /// The floating overlay panel plus its push-based visibility state.
    let overlay: OverlayController

    /// Sparkle auto-updater, retained for the app's lifetime.
    let updater = UpdaterController()

    /// Flips the app between `.accessory` and `.regular` around the SwiftUI
    /// `Settings` scene so the settings window comes frontmost with a menu bar
    /// in this Dock-less app. Installs its `NSWindow.willCloseNotification`
    /// observer at construction, so it must be alive for the app's lifetime.
    let activationPolicy = ActivationPolicyController()

    /// Launch-at-login toggle, backed by `SMAppService`. Lives here (rather
    /// than being constructed inline in Settings) so `AppDelegate` can also
    /// consume its one-shot first-launch prompt.
    let loginItem = LoginItemController()

    /// Coalesces back-to-back `onRefreshCompleted` callbacks from a 4-provider
    /// poll cycle into a single background handoff sync.
    private var tokenHandoffDebounceTask: Task<Void, Never>?

    init() {
        usage = UsageStore(settings: settings)
        overlay = OverlayController(store: store, usage: usage)
        settings.onShareTokensWithIPhoneChange = { [weak self] enabled in
            self?.tokenHandoffDebounceTask?.cancel()
            self?.tokenHandoffDebounceTask = nil
            IPhoneTokenHandoff.sync(enabled: enabled)
        }
        usage.onRefreshCompleted = { [weak self] in
            self?.scheduleTokenHandoffSync()
        }
        if settings.shareTokensWithIPhone {
            IPhoneTokenHandoff.sync(enabled: true)
        }
    }

    private func scheduleTokenHandoffSync() {
        guard settings.shareTokensWithIPhone else { return }
        tokenHandoffDebounceTask?.cancel()
        tokenHandoffDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.settings.shareTokensWithIPhone else { return }
            self.tokenHandoffDebounceTask = nil
            IPhoneTokenHandoff.sync(enabled: true)
        }
    }
}
