import AppKit
import ApplicationServices
import CoreGraphics
import os
import SceneCore

/// Drives "Spotlight" — a dim+blur overlay (one `SpotlightOverlayWindow` per
/// screen) that darkens everything except the active window. See
/// `SpotlightConfig`'s doc comment for why this is NOT named `FocusMode`
/// (that name is already `Workspace.focusMode`'s macOS-Focus-Shortcut
/// integration, an unrelated feature).
///
/// State machine, driven entirely by AX notifications (needs Accessibility,
/// same gate as `Coordinator`'s window-tiling features):
/// - Any interaction (app activated, focused window changed within an app,
///   focused window moved/resized) → `interactionOccurred()`: cancel the
///   pending show-timer, fade the overlay out (if showing), start a fresh
///   `idleDelaySeconds` timer. Exception: focusing a window that is already
///   inside a shown hole (e.g. hopping between per-monitor apps that are each
///   visible) is a no-op — see `handleFocusedWindowChanged`.
/// - Timer fires → compute the current exclusion rect(s) for
///   `config.exclusionMode` and fade the overlay in with holes cut there.
///
/// Independent of `Coordinator`'s own AX observers (drag-swap/seam-resize) —
/// those track PLACED windows from the last applied layout; this tracks
/// whatever window happens to be frontmost at any moment, layout or not.
@MainActor
final class SpotlightController {
    private var config: SpotlightConfig = .default
    private var permissionGranted = false

    private var overlays: [SpotlightOverlayWindow] = []
    private var isShown = false
    /// The exclusion rects punched into the overlay while it's showing (NS
    /// coordinates). Used to tell whether a newly-focused window is ALREADY
    /// undimmed, in which case focusing it must not dissolve the dim.
    private var shownExclusionFrames: [CGRect] = []
    private var stripTimer: Timer?
    private var showTimer: Timer?
    /// Browser top-bar dimming layers (one per excluded browser window) and the
    /// pointer poll that hides each while the mouse is over it.
    private var stripPanels: [SpotlightStripPanel] = []
    private var stripFrames: [CGRect] = []
    private var hoverTimer: Timer?

    private var frontmostPID: pid_t?
    private var appElement: AXUIElement?
    private var appObserver: AXObserver?
    private var windowElement: AXUIElement?
    private var windowObserver: AXObserver?

    /// For `.perMonitor` exclusion mode: the last app/window that was active
    /// on each screen, keyed by `CGDirectDisplayID`. Updated every time the
    /// focused window resolves to a screen (see `handleFocusedWindowChanged`)
    /// — NOT cleared when focus moves to another screen, so a screen keeps
    /// showing its own last-active window undimmed even while you're
    /// actively working on a different one. Ignored entirely in `.single` mode.
    private var perScreenTargets: [CGDirectDisplayID: PerScreenTarget] = [:]

    private struct PerScreenTarget {
        let pid: pid_t
        let windowElement: AXUIElement?
    }

    private var activationObserver: NSObjectProtocol?
    private var screenChangeObserver: NSObjectProtocol?

    private let log = Logger(subsystem: "com.scene.app", category: "spotlight")

    init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            Task { @MainActor in self?.handleFrontmostAppChanged(pid: pid) }
        }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildOverlays() }
        }
    }

    deinit {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        if let screenChangeObserver { NotificationCenter.default.removeObserver(screenChangeObserver) }
    }

    /// Mirrors `AppSwitcherController.configure(_:)`'s independence from
    /// `Coordinator` — called directly from `AppDelegate` on launch and on
    /// every `SettingsStore` change.
    func configure(_ newConfig: SpotlightConfig) {
        // Dim and Tab-bar dimming are independent switches: the controller runs
        // (tracking focus, driving whichever parts are on) if EITHER is on.
        let shouldRun = (newConfig.enabled || newConfig.dimBrowserChrome) && permissionGranted
        let wasRunning = isActive
        let oldConfig = config
        config = newConfig
        // Darkness / blur / softness changes glide from the current look to the
        // new one and leave the dim running; everything else restarts it.
        let lookOnly = shouldRun && wasRunning && Self.onlyLookChanged(from: oldConfig, to: newConfig)
        let tabSwitch = shouldRun && wasRunning && Self.onlyTabBarSwitchChanged(from: oldConfig, to: newConfig)
        for overlay in overlays { overlay.apply(config: newConfig, animated: lookOnly) }
        for panel in stripPanels { panel.apply(config: newConfig, animated: lookOnly || tabSwitch) }
        if lookOnly { return }
        if tabSwitch {
            // Tab-bar dimming switched on/off (or Lite toggled): only the top
            // bar changes, on its own delay and speed; the rest is untouched.
            stripTimer?.invalidate()
            stripTimer = nil
            if !newConfig.dimBrowserChrome {
                hideStrips()
            } else if stripPanels.isEmpty {
                stripTimer = Timer.scheduledTimer(withTimeInterval: newConfig.browserChromeDelaySeconds, repeats: false) { [weak self] _ in
                    Task { @MainActor in self?.showBrowserStrips() }
                }
            }
        } else if shouldRun, !wasRunning {
            start()
        } else if !shouldRun, wasRunning {
            stop()
        } else if shouldRun {
            if oldConfig.enabled != newConfig.enabled { rebuildOverlays() }
            // Already running, something about the config changed — treat
            // as an interaction so the new config takes effect on the next
            // idle period rather than mid-display with stale settings.
            interactionOccurred()
        }
    }

    private static func onlyLookChanged(from old: SpotlightConfig, to new: SpotlightConfig) -> Bool {
        var probe = old
        probe.darkness = new.darkness
        probe.blurPreset = new.blurPreset
        probe.browserChromeDarkness = new.browserChromeDarkness
        probe.browserChromeBlurRadius = new.browserChromeBlurRadius
        probe.browserChromeLightDarkness = new.browserChromeLightDarkness
        probe.browserChromeLightBlurRadius = new.browserChromeLightBlurRadius
        return probe == new && probe != old
    }

    private static func onlyTabBarSwitchChanged(from old: SpotlightConfig, to new: SpotlightConfig) -> Bool {
        var probe = old
        probe.dimBrowserChrome = new.dimBrowserChrome
        probe.browserChromeLight = new.browserChromeLight
        return probe == new && (old.dimBrowserChrome != new.dimBrowserChrome || old.browserChromeLight != new.browserChromeLight)
    }

    /// Called from the same place `AppDelegate` updates its own published
    /// `permissionGranted` — see `Coordinator.onPermissionChange`.
    func setPermissionGranted(_ granted: Bool) {
        guard granted != permissionGranted else { return }
        permissionGranted = granted
        if isActive, granted {
            start()
        } else if !granted {
            stop()
        }
    }

    // MARK: - Lifecycle

    /// Running at all: Dim and/or the tab-bar dimming is on, with permission.
    private var isActive: Bool { (config.enabled || config.dimBrowserChrome) && permissionGranted }

    private func start() {
        guard overlays.isEmpty else { return }
        rebuildOverlays()
        startMissionControlWatch()
        startTopWindowWatch()
        handleFrontmostAppChanged(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    // MARK: - Hover over a dimmed browser's tabs

    /// How long the pointer has to rest on a tab bar before it clears, so just
    /// passing over it on the way between windows does nothing.
    private static let hoverDwell: TimeInterval = 0.4

    private var tabRevealTimer: Timer?
    private var revealFrames: [CGRect] = []
    private var revealCandidateID: Int?
    private var revealSince: Date?

    private func startTabReveal() {
        guard tabRevealTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tabRevealTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tabRevealTimer = timer
    }

    private func stopTabReveal() {
        tabRevealTimer?.invalidate()
        tabRevealTimer = nil
        revealFrames = []
        revealCandidateID = nil
        revealSince = nil
    }

    /// A browser's tab bar sitting under the pointer, even in a window that is
    /// not the active one (e.g. on the other monitor), is cleared once the
    /// pointer has rested on it for `hoverDwell` — no click needed.
    private func tabRevealTick() {
        guard isShown, config.enabled, !missionControlActive else {
            if !revealFrames.isEmpty { revealFrames = []; reapplyHoles() }
            revealCandidateID = nil
            revealSince = nil
            return
        }
        let candidate = browserTabBarUnderPointer()
        guard let candidate else {
            revealCandidateID = nil
            revealSince = nil
            if !revealFrames.isEmpty { revealFrames = []; reapplyHoles() }
            return
        }
        if revealCandidateID != candidate.id {
            revealCandidateID = candidate.id
            revealSince = Date()
            return
        }
        guard let since = revealSince, Date().timeIntervalSince(since) >= Self.hoverDwell else { return }
        if revealFrames != [candidate.rect] {
            revealFrames = [candidate.rect]
            reapplyHoles()
        }
    }

    private func browserTabBarUnderPointer() -> (id: Int, rect: CGRect)? {
        let mouseNS = NSEvent.mouseLocation
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {  // front to back
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner != ownPID,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  cg.width > 40, cg.height > 40
            else { continue }
            let frame = DisplayCoordinates.axToNS(cg)
            guard frame.contains(mouseNS) else { continue }
            // Topmost window under the pointer decides.
            guard let bundleID = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier,
                  BrowserChromeDetector.isCandidate(bundleID: bundleID)
            else { return nil }
            let height = min(max(CGFloat(config.browserChromeHeight), 88), frame.height)
            let bar = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
            guard bar.contains(mouseNS) else { return nil }
            let number = info[kCGWindowNumber as String] as? Int ?? 0
            return (number, bar)
        }
        return nil
    }

    /// Re-applies the current holes (animated), including any revealed tab bar.
    private func reapplyHoles() {
        guard isShown else { return }
        let extra = exceptionAppFrames() + revealFrames
        let perOverlay = exclusionFramesPerOverlay()
        for (index, overlay) in overlays.enumerated() {
            overlay.updateHoles(excludedFrames: perOverlay[index] + extra, screenFrame: overlay.frame, animated: true)
        }
    }

    // MARK: - Mission Control

    private var missionControlTimer: Timer?
    private var missionControlActive = false

    private func startMissionControlWatch() {
        missionControlTimer?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollMissionControl() }
        }
        RunLoop.main.add(timer, forMode: .common)
        missionControlTimer = timer
    }

    /// While Mission Control (three-finger swipe up / F3) is open the dim is
    /// switched off; it comes back on its normal delay once a window is picked.
    private func pollMissionControl() {
        let active = Self.isMissionControlActive()
        guard active != missionControlActive else { return }
        missionControlActive = active
        if active {
            showTimer?.invalidate()
            showTimer = nil
            stripTimer?.invalidate()
            stripTimer = nil
            for overlay in overlays { overlay.hide(immediate: true) }
            hideStrips(immediate: true)
            isShown = false
            shownExclusionFrames = []
            stopTabReveal()
        } else if frontmostPID != nil {
            handleFocusedWindowChanged()
        } else {
            interactionOccurred()
        }
    }

    /// The Dock exposes an accessibility group (identifier "mc") only while
    /// Mission Control is on screen.
    private static func isMissionControlActive() -> Bool {
        if dockCoversScreen() { return true }
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return false }
        let element = AXUIElementCreateApplication(dock.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement]
        else { return false }
        for child in children {
            var ident: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, "AXIdentifier" as CFString, &ident) == .success,
               (ident as? String) == "mc" {
                return true
            }
        }
        return false
    }

    /// Measured on a real Mac: while Mission Control is open the Dock owns an
    /// on-screen window the size of a whole display; normally it owns none, or
    /// only the thin Dock bar. Cheap, and needs no accessibility.
    private static func dockCoversScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        for info in list where (info[kCGWindowOwnerName as String] as? String) == "Dock" {
            guard let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary)
            else { continue }
            for screen in NSScreen.screens
            where cg.width >= screen.frame.width * 0.9 && cg.height >= screen.frame.height * 0.9 {
                return true
            }
        }
        return false
    }

    private func stop() {
        stopTopWindowWatch()
        missionControlTimer?.invalidate()
        missionControlTimer = nil
        missionControlActive = false
        stopTabReveal()
        showTimer?.invalidate()
        showTimer = nil
        stripTimer?.invalidate()
        stripTimer = nil
        teardownAppObserver()
        teardownWindowObserver()
        for overlay in overlays { overlay.hide(immediate: true) }
        hideStrips(immediate: true)
        overlays.removeAll()
        isShown = false
        shownExclusionFrames = []
        frontmostPID = nil
        perScreenTargets.removeAll()
    }

    private func rebuildOverlays() {
        for overlay in overlays { overlay.hide(immediate: true) }
        hideStrips(immediate: true)
        guard config.enabled, permissionGranted else {
            overlays = []
            return
        }
        overlays = NSScreen.screens.map { screen in
            let overlay = SpotlightOverlayWindow(screen: screen)
            overlay.apply(config: config)
            return overlay
        }
        isShown = false
        shownExclusionFrames = []
    }

    // MARK: - AX tracking

    private func handleFrontmostAppChanged(pid: pid_t?) {
        teardownAppObserver()
        teardownWindowObserver()
        frontmostPID = pid
        log.notice("frontmost app changed pid=\(pid ?? 0, privacy: .public)")
        guard isActive, let pid else {
            interactionOccurred()
            return
        }

        // Scene itself (menu-bar-only) becoming "frontmost" — e.g. opening
        // Settings — should never trigger dimming around a Scene window.
        if pid == ProcessInfo.processInfo.processIdentifier {
            interactionOccurred()
            return
        }

        // A Chromium browser only builds its accessibility tree once asked, and
        // the tree takes a moment to fill in — start that now, long before the
        // dim fades in, so the top bar can actually be found by then.
        if config.dimBrowserChrome,
           BrowserChromeDetector.isCandidate(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) {
            BrowserChromeDetector.prepare(pid: pid)
        }

        let element = AXUIElementCreateApplication(pid)
        appElement = element

        var observer: AXObserver?
        let createErr = AXObserverCreate(pid, Self.observerCallback, &observer)
        guard createErr == .success, let observer else {
            log.error("AXObserverCreate(app) failed pid=\(pid, privacy: .public) err=\(createErr.rawValue, privacy: .public)")
            handleFocusedWindowChanged()
            return
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let addErr = AXObserverAddNotification(observer, element, kAXFocusedWindowChangedNotification as CFString, refcon)
        if addErr == .success {
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            appObserver = observer
        } else {
            log.error("AXObserverAddNotification(focusedWindowChanged) failed pid=\(pid, privacy: .public) err=\(addErr.rawValue, privacy: .public)")
        }

        handleFocusedWindowChanged()
    }

    /// Resolves the newly focused window and decides whether this counts as an
    /// "interaction" (dissolve the dim, restart the idle timer) or not.
    ///
    /// Focusing a window that is ALREADY undimmed — e.g. hopping between the
    /// per-monitor apps that are each visible — changes nothing the user can
    /// see, so it must not flicker the overlay off and back on. Only moving
    /// focus to something that is currently dimmed (or anything unresolvable)
    /// takes the normal dissolve + re-arm path.
    private func handleFocusedWindowChanged() {
        teardownWindowObserver()
        guard isActive, let appElement, let pid = frontmostPID else {
            interactionOccurred()
            return
        }

        guard let element = resolveWindow(of: appElement) else {
            // Accessibility refuses this app entirely (Slack): track it by its
            // window-list frame instead, so it still becomes the bright window.
            if let frame = Self.topWindowFrame(ofPID: pid) {
                log.notice("no AX window for pid=\(pid, privacy: .public); using window-list frame=\(NSStringFromRect(frame), privacy: .public)")
                fallbackFrame = frame
                recordPerScreenTarget(pid: pid, windowElement: nil)
            } else {
                log.notice("no window resolved for pid=\(pid, privacy: .public)")
            }
            interactionOccurred()
            return
        }
        fallbackFrame = nil
        if let f = AXWindowLookup.axFrame(of: element) {
            log.notice("window resolved pid=\(pid, privacy: .public) frame=\(NSStringFromRect(DisplayCoordinates.axToNS(f)), privacy: .public)")
        } else {
            log.notice("window resolved pid=\(pid, privacy: .public) but frame unreadable")
        }
        windowElement = element
        recordPerScreenTarget(pid: pid, windowElement: element)

        var observer: AXObserver?
        let createErr = AXObserverCreate(pid, Self.observerCallback, &observer)
        if createErr == .success, let observer {
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            var anySucceeded = false
            for notif in [kAXMovedNotification, kAXResizedNotification] {
                if AXObserverAddNotification(observer, element, notif as CFString, refcon) == .success {
                    anySucceeded = true
                }
            }
            if anySucceeded {
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                windowObserver = observer
            }
        } else {
            log.error("AXObserverCreate(window) failed pid=\(pid, privacy: .public) err=\(createErr.rawValue, privacy: .public)")
        }

        if isShown, isAlreadyUndimmed(windowElement: element) {
            refreshShownDim()
            return
        }
        interactionOccurred()
    }

    /// The app's window to keep bright. Electron apps (Slack, Claude desktop)
    /// often fail the plain "focused window" query until their accessibility
    /// tree is switched on: try it, then ask the app to build its tree and
    /// retry, then fall back to its main / first window.
    private func resolveWindow(of app: AXUIElement) -> AXUIElement? {
        func attribute(_ name: String) -> AXUIElement? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, name as CFString, &ref) == .success, let ref,
                  CFGetTypeID(ref) == AXUIElementGetTypeID()
            else { return nil }
            return (ref as! AXUIElement)
        }
        if let w = attribute(kAXFocusedWindowAttribute as String) { return w }
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if let w = attribute(kAXFocusedWindowAttribute as String) { return w }
        if let w = attribute(kAXMainWindowAttribute as String) { return w }
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
           let windows = ref as? [AXUIElement], let first = windows.first {
            return first
        }
        return nil
    }

    // MARK: - Topmost-window resync

    /// The app macOS calls "frontmost" can lag behind or differ from the window
    /// that is really on top (some apps never post an activation for it), which
    /// left the previous app's window as the bright one. Every 0.3 s compare the
    /// topmost normal window's app with the tracked one and re-resolve once
    /// per change.
    private var topWindowTimer: Timer?
    /// Window-list frame of the tracked app when it has no usable AX window
    /// (nothing observes its moves, so the tick below does).
    private var fallbackFrame: CGRect?
    private var lastTopPID: pid_t?

    private func startTopWindowWatch() {
        guard topWindowTimer == nil else { return }
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.topWindowTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        topWindowTimer = timer
    }

    private func stopTopWindowWatch() {
        topWindowTimer?.invalidate()
        topWindowTimer = nil
        lastTopPID = nil
    }

    private var lastCoveredScreens = Set<Int>()

    private func topWindowTick() {
        if isShown {
            // Full screen entered/left (or its toolbar slid in) while the dim is
            // already up: re-cut the holes so a full-screen screen is never dimmed.
            let covered = fullScreenCoveredScreens()
            if covered != lastCoveredScreens {
                lastCoveredScreens = covered
                refreshShownDim()
            }
        }
        if windowElement == nil, let tracked = fallbackFrame, let pid = frontmostPID,
           let now = Self.topWindowFrame(ofPID: pid), now != tracked {
            fallbackFrame = now
            recordPerScreenTarget(pid: pid, windowElement: nil)
            interactionOccurred()
        }
        guard isActive, !missionControlActive,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {  // front to back
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner != ownPID,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  cg.width > 100, cg.height > 100
            else { continue }
            guard NSRunningApplication(processIdentifier: owner)?.activationPolicy == .regular else { continue }
            let previous = lastTopPID
            lastTopPID = owner
            if owner != previous, owner != frontmostPID {
                log.notice("topmost window belongs to pid=\(owner, privacy: .public) but tracked pid=\(self.frontmostPID ?? 0, privacy: .public); re-resolving")
                handleFrontmostAppChanged(pid: owner)
            }
            return
        }
    }

    /// Focus moved to a window that is already bright: keep the dim, but glide
    /// the holes (and the top-bar strip) to the new target over the same short
    /// fade as an un-dim instead of leaving them stale or jumping.
    private func refreshShownDim() {
        let union = currentExclusionFrames()
        guard !union.isEmpty else { return }
        let extra = exceptionAppFrames() + revealFrames
        let perOverlay = exclusionFramesPerOverlay()
        for (index, overlay) in overlays.enumerated() {
            overlay.updateHoles(excludedFrames: perOverlay[index] + extra, screenFrame: overlay.frame, animated: true)
        }
        shownExclusionFrames = union + extra
        if config.dimBrowserChrome {
            let chrome = currentBrowserChromeFrames()
            let changed = chrome.count != stripFrames.count || zip(chrome, stripFrames).contains { $0 != $1 }
            if changed {
                hideStrips()
                showStrips(chrome, quick: true)
            }
        }
    }

    /// Whether `windowElement` currently sits inside a hole of the SHOWN
    /// overlay. `.single` mode has one hole around one window, so it needs
    /// that same window (frames equal); `.perMonitor` keeps one hole per
    /// screen, so any window within one of them is already visible.
    private func isAlreadyUndimmed(windowElement: AXUIElement) -> Bool {
        guard let axFrame = AXWindowLookup.axFrame(of: windowElement) else { return false }
        let frame = DisplayCoordinates.axToNS(axFrame)
        let tolerance: CGFloat = 2
        switch config.exclusionMode {
        case .single:
            return shownExclusionFrames.contains { shown in
                abs(shown.minX - frame.minX) <= tolerance && abs(shown.minY - frame.minY) <= tolerance &&
                abs(shown.width - frame.width) <= tolerance && abs(shown.height - frame.height) <= tolerance
            }
        case .perMonitor:
            return shownExclusionFrames.contains { shown in
                shown.insetBy(dx: -tolerance, dy: -tolerance).contains(frame)
            }
        }
    }

    private func teardownAppObserver() {
        if let appObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(appObserver), .commonModes)
        }
        appObserver = nil
        appElement = nil
    }

    private func teardownWindowObserver() {
        if let windowObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(windowObserver), .commonModes)
        }
        windowObserver = nil
        windowElement = nil
    }

    // C-style callback: no captured context. `refcon` is `self`, passed
    // unretained (the controller outlives every observer it creates — see
    // `AXMoveObserverGroup` for the identical pattern). Both the app-level
    // `kAXFocusedWindowChangedNotification` and the window-level move/resize
    // notifications route through the SAME callback; which one fired only
    // matters for `handleFocusedWindowChanged` vs `interactionOccurred` — and
    // since `handleFocusedWindowChanged` already calls `interactionOccurred`
    // first, every notification can safely funnel through one dispatch.
    private static let observerCallback: AXObserverCallback = { _, _, notification, refcon in
        guard let refcon else { return }
        let controller = Unmanaged<SpotlightController>.fromOpaque(refcon).takeUnretainedValue()
        MainActor.assumeIsolated {
            if notification as String == (kAXFocusedWindowChangedNotification as String) {
                controller.handleFocusedWindowChanged()
            } else {
                controller.interactionOccurred()
            }
        }
    }

    // MARK: - Show/hide timing

    private func interactionOccurred() {
        showTimer?.invalidate()
        showTimer = nil
        stripTimer?.invalidate()
        stripTimer = nil
        if !stripPanels.isEmpty { hideStrips() }
        if isShown {
            for overlay in overlays { overlay.hide() }
            isShown = false
            shownExclusionFrames = []
        }
        stopTabReveal()
        guard isActive else { return }
        // The top bar runs on its own delay (and its own fade speed), fully
        // independent of the apps/background dim.
        if config.dimBrowserChrome {
            stripTimer = Timer.scheduledTimer(withTimeInterval: config.browserChromeDelaySeconds, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.showBrowserStrips() }
            }
        }
        if config.enabled {
            showTimer = Timer.scheduledTimer(withTimeInterval: config.idleDelaySeconds, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.showSpotlight() }
            }
        }
    }

    private func showSpotlight() {
        showTimer = nil
        guard config.enabled, permissionGranted, !missionControlActive else { return }
        let union = currentExclusionFrames()
        // Nothing to protect (no focused window resolvable, or the
        // frontmost app has no visible windows) — showing a full-screen dim
        // with no hole at all would be actively unhelpful, so skip.
        guard !union.isEmpty else { return }
        let extra = exceptionAppFrames()
        let perOverlay = exclusionFramesPerOverlay()
        for (index, overlay) in overlays.enumerated() {
            overlay.updateHoles(excludedFrames: perOverlay[index] + extra, screenFrame: overlay.frame)
            overlay.show()
        }
        isShown = true
        startTabReveal()
        shownExclusionFrames = union + extra
    }

    // MARK: - Browser top-bar strips

    /// The top bar has its own delay, so it can come in before or after the
    /// main dim; it only needs Dim on and a recognized browser in front.
    private var stripPollTick = 0

    private func showBrowserStrips() {
        stripTimer = nil
        guard permissionGranted, config.dimBrowserChrome, !missionControlActive else { return }
        showStrips(currentBrowserChromeFrames())
    }

    private func showStrips(_ frames: [CGRect], quick: Bool = false) {
        hideStrips(immediate: true)
        guard !frames.isEmpty else { return }
        stripFrames = frames
        stripPanels = frames.map { frame in
            let panel = SpotlightStripPanel(frame: frame, feather: 0)
            panel.apply(config: config)
            // Already hovering when the dim arrives: start faded out instead
            // of flashing in for a poll tick.
            panel.setHovered(frame.contains(NSEvent.mouseLocation))
            panel.show(quick: quick)
            return panel
        }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStripHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
    }

    private func hideStrips(immediate: Bool = false) {
        popupCoveredStrips = []
        hoverTimer?.invalidate()
        hoverTimer = nil
        for panel in stripPanels { panel.hide(immediate: immediate) }
        stripPanels = []
        stripFrames = []
    }

    /// The strip panels ignore mouse events (clicks must reach the browser), so
    /// hover is detected by polling the pointer against each strip's frame.
    private func updateStripHover() {
        // Full screen can be entered without any focus change (video
        // fullscreen), so re-check about twice a second.
        stripPollTick += 1
        if stripPollTick % 3 == 0 { popupCoveredStrips = stripsWithPopupOver() }
        let mouse = NSEvent.mouseLocation
        for (index, (panel, frame)) in zip(stripPanels, stripFrames).enumerated() {
            panel.setHovered(frame.contains(mouse) || popupCoveredStrips.contains(index))
        }
    }

    private var popupCoveredStrips = Set<Int>()

    /// Indexes of strips with a browser popup (bookmark bubble, login or
    /// confirmation dialog, permission prompt, menu) open over them: those
    /// are separate small windows of the same app, and the floating strip
    /// would be drawn on top of them, so the strip clears while one is open.
    private func stripsWithPopupOver() -> Set<Int> {
        guard !stripFrames.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        var pids = Set(validScreenTargets().map { $0.target.pid })
        if let frontmostPID { pids.insert(frontmostPID) }
        var result = Set<Int>()
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? pid_t, pids.contains(owner),
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  cg.width > 20, cg.height > 20
            else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let frame = DisplayCoordinates.axToNS(cg)
            for (index, strip) in stripFrames.enumerated() where !result.contains(index) {
                let overlap = frame.intersection(strip)
                guard !overlap.isNull, overlap.width > 4, overlap.height > 4 else { continue }
                // A normal-layer window as wide as the strip is a browser
                // window itself, not a popup.
                if layer == 0 && frame.width >= strip.width * 0.8 { continue }
                result.insert(index)
            }
        }
        return result
    }

    private func currentExclusionFrames() -> [CGRect] {
        switch config.exclusionMode {
        case .single:
            return exclusionFrame(pid: frontmostPID, element: windowElement).map { [$0] } ?? []
        case .perMonitor:
            return perMonitorFrames().values.sorted { $0.minX < $1.minX }
        }
    }

    /// Per screen index, the bright frame: the whole screen when a full-screen
    /// window (own Space / video) covers it, otherwise that screen's target.
    private func perMonitorFrames() -> [Int: CGRect] {
        var result: [Int: CGRect] = [:]
        for entry in validScreenTargets() { result[entry.index] = entry.frame }
        for index in fullScreenCoveredScreens() { result[index] = NSScreen.screens[index].frame }
        return result
    }

    /// Screens whose topmost normal window (not ours) covers the whole display,
    /// i.e. macOS full screen or a full-screen video. Nothing may be dimmed
    /// over those, whatever stale target was remembered for the screen.
    private func fullScreenCoveredScreens() -> Set<Int> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var windows: [(owner: pid_t, frame: CGRect)] = []
        for info in list {  // front to back
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner != ownPID,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  cg.width > 40, cg.height > 40
            else { continue }
            windows.append((owner, DisplayCoordinates.axToNS(cg)))
        }
        func covers(_ frame: CGRect, _ screen: NSScreen) -> Bool {
            frame.width >= screen.frame.width - 2 && frame.height >= screen.frame.height - 2
        }
        var covered = Set<Int>()
        for (index, screen) in NSScreen.screens.enumerated() {
            // The topmost window on the screen decides which app is in front of
            // it. That app is "full screen" here if ANY of its windows covers the
            // display: in a full-screen browser the toolbar that slides in is a
            // separate small window on top of the full-screen one.
            guard let top = windows.first(where: { w in
                let overlap = screen.frame.intersection(w.frame)
                return !overlap.isNull && overlap.width > 60 && overlap.height > 60
            }) else { continue }
            if windows.contains(where: { $0.owner == top.owner && covers($0.frame, screen) }) {
                covered.insert(index)
            }
        }
        return covered
    }

    /// One remembered target per connected screen, each only while its window
    /// is still on that screen. A window that has since moved elsewhere, been
    /// closed, or belongs to a disconnected display is dropped instead of
    /// leaving a stale bright hole behind.
    private func validScreenTargets() -> [(index: Int, target: PerScreenTarget, frame: CGRect)] {
        var result: [(index: Int, target: PerScreenTarget, frame: CGRect)] = []
        for (index, screen) in NSScreen.screens.enumerated() {
            guard let id = Self.displayID(for: screen), let target = perScreenTargets[id],
                  let frame = exclusionFrame(pid: target.pid, element: target.windowElement)
            else { continue }
            let overlap = screen.frame.intersection(frame)
            guard !overlap.isNull, overlap.width > 60, overlap.height > 60 else { continue }
            result.append((index, target, frame))
        }
        return result
    }

    /// The bright windows each overlay should leave open. `.single`: the one
    /// focused window on every screen. `.perMonitor`: only that screen's own
    /// target, so a window recorded for one display never punches a hole in
    /// another display's dim.
    private func exclusionFramesPerOverlay() -> [[CGRect]] {
        switch config.exclusionMode {
        case .single:
            let frames = exclusionFrame(pid: frontmostPID, element: windowElement).map { [$0] } ?? []
            // The screen the focused full-screen window is on is never dimmed.
            // A full-screen window on another screen that is NOT focused is
            // dimmed like any other unfocused window.
            let covered = fullScreenCoveredScreens()
            let focused = frames.first
            return overlays.enumerated().map { index, _ in
                guard index < NSScreen.screens.count, covered.contains(index), let focused else { return frames }
                let overlap = NSScreen.screens[index].frame.intersection(focused)
                let focusedHere = !overlap.isNull && overlap.width > 60 && overlap.height > 60
                return focusedHere ? [NSScreen.screens[index].frame] : frames
            }
        case .perMonitor:
            var result = overlays.map { _ in [CGRect]() }
            for (index, frame) in perMonitorFrames() where index < result.count {
                result[index] = [frame]
            }
            // A target window that only pokes a little into a neighbouring
            // screen (e.g. Slack hanging over the edge) must stay bright
            // there too, not leave a dimmed sliver.
            let screens = NSScreen.screens
            for entry in validScreenTargets() {
                for index in result.indices where index != entry.index && index < screens.count {
                    let overlap = screens[index].frame.intersection(entry.frame)
                    if !overlap.isNull, overlap.width > 10, overlap.height > 10 {
                        result[index].append(entry.frame)
                    }
                }
            }
            return result
        }
    }

    /// Visible, normal-layer windows of the apps the user listed as never to
    /// be dimmed, in NS screen coordinates. Uses the window list (no
    /// accessibility needed) and is evaluated each time the dim fades in.
    private func exceptionAppFrames() -> [CGRect] {
        let ids = Set(config.exceptionBundleIDs)
        guard !ids.isEmpty else { return [] }
        let pids = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            guard let id = app.bundleIdentifier, ids.contains(id) else { return nil }
            return app.processIdentifier
        })
        guard !pids.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        var result: [CGRect] = []
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgFrame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  cgFrame.width > 40, cgFrame.height > 40
            else { continue }
            result.append(DisplayCoordinates.axToNS(cgFrame))
        }
        return result
    }

    /// The bright frame of an app's window: from its accessibility element when
    /// that works, otherwise (apps like Slack answer every accessibility query
    /// with "API disabled") from the window list — the app's topmost normal
    /// window — so it can still be kept bright.
    private func exclusionFrame(pid: pid_t?, element: AXUIElement?) -> CGRect? {
        if let element, let axFrame = AXWindowLookup.axFrame(of: element) {
            return DisplayCoordinates.axToNS(axFrame)
        }
        guard let pid else { return nil }
        return Self.topWindowFrame(ofPID: pid)
    }

    private static func topWindowFrame(ofPID pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for info in list {  // front to back
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  cg.width > 100, cg.height > 100
            else { continue }
            return DisplayCoordinates.axToNS(cg)
        }
        return nil
    }

    /// EXPERIMENTAL (see `BrowserChromeDetector`) — the sub-rects to re-darken
    /// inside whatever's currently excluded, for browsers Scene recognizes.
    /// Mirrors `currentExclusionFrames`'s single/perMonitor split so chrome
    /// dimming covers the same target(s) the exclusion itself covers.
    private func currentBrowserChromeFrames() -> [CGRect] {
        switch config.exclusionMode {
        case .single:
            return browserChromeFrames(pid: frontmostPID, windowElement: windowElement)
        case .perMonitor:
            var frames: [CGRect] = []
            for entry in validScreenTargets() {
                frames.append(contentsOf: browserChromeFrames(pid: entry.target.pid, windowElement: entry.target.windowElement))
            }
            return frames
        }
    }

    /// True for a window in macOS full screen (own Space) or one that covers a
    /// whole display, e.g. a video player. Nothing should be dimmed over those.
    private func isFullScreen(_ windowElement: AXUIElement) -> Bool {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(windowElement, "AXFullScreen" as CFString, &value) == .success,
           let flag = value as? Bool, flag {
            return true
        }
        guard let axFrame = AXWindowLookup.axFrame(of: windowElement) else { return false }
        let nsFrame = DisplayCoordinates.axToNS(axFrame)
        return NSScreen.screens.contains { screen in
            nsFrame.width >= screen.frame.width - 2 && nsFrame.height >= screen.frame.height - 2
                && nsFrame.intersects(screen.frame)
        }
    }

    private func browserChromeFrames(pid: pid_t?, windowElement: AXUIElement?) -> [CGRect] {
        guard let pid, let windowElement,
              let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        else { return [] }
        // Idempotent; covers the case where the setting was switched on while
        // this browser was already frontmost.
        if BrowserChromeDetector.isCandidate(bundleID: bundleID) { BrowserChromeDetector.prepare(pid: pid) }
        var regions = BrowserChromeDetector.chromeRegions(
            windowElement: windowElement,
            bundleID: bundleID,
            mode: config.browserChromeMode,
            fixedHeight: config.browserChromeHeight
        ) ?? []
        let fullScreen = isFullScreen(windowElement)
        if fullScreen {
            // In full screen (macOS or video) the main window's accessibility
            // tree is unreliable: a hidden toolbar stays in it, so the strip
            // would be painted over the video. Only the browser's separate,
            // actually visible toolbar window counts.
            regions = []
            if let toolbar = Self.fullScreenToolbarFrame(pid: pid, windowElement: windowElement) {
                log.notice("full-screen toolbar window used as strip frame=\(NSStringFromRect(toolbar), privacy: .public)")
                return [toolbar]
            }
        }
        if regions.isEmpty { log.notice("no strip: fullScreen=\(fullScreen, privacy: .public) pid=\(pid, privacy: .public)") }
        let visible = regions.filter { !isCoveredByWindowInFront($0, pid: pid, windowElement: windowElement) }
        log.notice("tab-bar regions bundle=\(bundleID, privacy: .public) pid=\(pid, privacy: .public) found=\(regions.count, privacy: .public) visible=\(visible.count, privacy: .public)")
        return visible
    }

    /// The browser's own tab strip + toolbar window in macOS full screen: a
    /// full-width, short, same-app window near the top of the main window.
    private static func fullScreenToolbarFrame(pid: pid_t, windowElement: AXUIElement) -> CGRect? {
        guard let axFrame = AXWindowLookup.axFrame(of: windowElement),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let target = DisplayCoordinates.axToNS(axFrame)
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  cg.height > 60, cg.height < 220
            else { continue }
            let frame = DisplayCoordinates.axToNS(cg)
            // A hidden toolbar (video / HTML full screen) is parked off-screen
            // or fully transparent; only a bar actually inside the window counts.
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            let inside = frame.intersection(target)
            guard !inside.isNull, inside.height >= frame.height - 4 else { continue }
            if frame.width >= target.width - 4, frame.maxY >= target.maxY - 220 {
                // Tabs + address bar only: the window can be taller (bookmark
                // bar row, shadow) and the bookmark bar is usually hidden.
                let height = min(frame.height, 92)
                return CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
            }
        }
        return nil
    }

    /// The strips float above every window, so a strip belonging to a window
    /// that another window (e.g. a second Chrome window) sits in front of would
    /// be painted over that front window. Skip such strips.
    private func isCoveredByWindowInFront(_ strip: CGRect, pid: pid_t, windowElement: AXUIElement) -> Bool {
        guard let axFrame = AXWindowLookup.axFrame(of: windowElement),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let target = DisplayCoordinates.axToNS(axFrame)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {  // front to back
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner != ownPID,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  cg.width > 40, cg.height > 40
            else { continue }
            let frame = DisplayCoordinates.axToNS(cg)
            let isTarget = owner == pid
                && abs(frame.minX - target.minX) <= 2 && abs(frame.minY - target.minY) <= 2
                && abs(frame.width - target.width) <= 2 && abs(frame.height - target.height) <= 2
            if isTarget { return false }  // reached the target: nothing in front covers it
            // In macOS full screen the browser's own tab strip + toolbar is a
            // separate full-width window in front of the main one: not a cover.
            if owner == pid, frame.width >= target.width - 4, frame.height <= strip.height + 60 { continue }
            let overlap = frame.intersection(strip)
            if !overlap.isNull, overlap.width > 4, overlap.height > 4 { return true }
        }
        return false
    }

    /// Remembers which screen a just-focused window landed on, so
    /// `.perMonitor` mode can later ask "what was last active on screen X"
    /// independently of whatever's frontmost system-wide right now.
    private func recordPerScreenTarget(pid: pid_t, windowElement: AXUIElement?) {
        guard let nsFrame = exclusionFrame(pid: pid, element: windowElement) else { return }
        // A window can straddle two displays; it is then the visible window of
        // every display it meaningfully covers, not just the first one found.
        // Otherwise the other display keeps a stale target (e.g. Slack stays
        // the "active" window there while you work in the straddling one).
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(nsFrame)
            guard !overlap.isNull, overlap.width > 60, overlap.height > 60,
                  let id = Self.displayID(for: screen)
            else { continue }
            perScreenTargets[id] = PerScreenTarget(pid: pid, windowElement: windowElement)
        }
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
