//
//  WorkspaceService.swift
//  Docky
//
//  Observes NSWorkspace for live workspace state. First pass: running apps
//  (regular activation policy only, background agents and menu-bar-only
//  apps are filtered out since they don't belong in a dock). Running apps
//  are exposed in a stable order: still-running apps keep their position,
//  newly-launched apps append to the end. Designed to grow: frontmost app,
//  space changes, display changes, etc. can land here as new @Published
//  properties.
//

import AppKit
import ApplicationServices
import Combine
import CoreImage
import CoreMedia
import ScreenCaptureKit

enum AppFolderTileLayout {
    case leftRight, rightLeft, topBottom, bottomTop, quarters
}

struct RunningApp: Hashable, Identifiable {
    let bundleIdentifier: String
    let localizedName: String
    let processIdentifier: pid_t
    let bundleURL: URL?
    let launchDate: Date?
    let isHidden: Bool

    var id: String { bundleIdentifier }
}

struct AppWindowPreviewCapture {
    let windowIdentifier: String
    let image: NSImage
}

final class WorkspaceService: ObservableObject {
    static let shared = WorkspaceService()

    /// Ordered list: still-running apps keep their position across refreshes,
    /// newly-launched apps append. Terminated apps are removed in place.
    @Published private(set) var runningApps: [RunningApp] = []
    @Published private(set) var minimizedWindows: [AppWindow] = []
    @Published private(set) var minimizedWindowPreviews: [String: NSImage] = [:]
    /// Cached app-window thumbnails. Not `@Published`: every dock tile observes
    /// this service, so publishing here would re-render the whole dock for each
    /// capture. Surfaces that show thumbnails listen to `appWindowPreviewCaptures`.
    private(set) var appWindowPreviews: [String: NSImage] = [:]
    /// Sends each app-window thumbnail as soon as it is captured.
    let appWindowPreviewCaptures = PassthroughSubject<AppWindowPreviewCapture, Never>()
    /// Apps that currently have at least one tracked window. Lets tiles know
    /// whether an app is idle without observing every window change.
    @Published private(set) var bundleIdentifiersWithWindows: Set<String> = []
    /// Bundle identifier of the app that currently owns the system
    /// activation (foreground), or `nil` when nothing is frontmost
    /// (rare, typically transient during space switches).
    @Published private(set) var frontmostBundleIdentifier: String?

    private var runningByBundleID: [String: RunningApp] = [:]

    var runningBundleIdentifiers: Set<String> { Set(runningByBundleID.keys) }

    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []
    private var attemptedMinimizedWindowPreviewIDs: Set<String> = []
    /// Windows whose thumbnail is being captured right now.
    private var pendingAppWindowPreviewIDs: Set<String> = []
    private var liveFocusPreviewSession: LiveWindowPreviewSession?

    /// A minimized-window capture can miss on its first try — the genie
    /// animation leaves the offscreen content briefly unavailable, or the
    /// SCWindow match hasn't settled. Rather than mark the window done
    /// after one miss (which left it permanently thumbnail-less), retry a
    /// few times with a short delay before giving up.
    private let maxMinimizedPreviewAttempts = 3
    private let minimizedPreviewRetryDelay: Duration = .milliseconds(400)

    /// Delay between focusing a window and grabbing a fresh thumbnail of
    /// it. Long enough for the window to finish coming forward and render
    /// its current content, short enough to land before the user flips
    /// back to the switcher.
    private let postFocusPreviewCaptureDelay: Duration = .milliseconds(250)

    /// How long a thumbnail is reused before a surface that shows it asks for
    /// a new one. Captures only run on request, so this just keeps quick
    /// reopenings of the switcher or the hover preview from repeating them.
    private let appWindowPreviewTTL: TimeInterval = 5
    /// Shortest time between two passes over the running apps and windows
    /// while window events stream in, e.g. during a window drag.
    private let registryRefreshInterval: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(100)
    private struct PreviewMetadata {
        let capturedAt: Date
        let capturedTitle: String
    }
    private var appWindowPreviewMetadata: [String: PreviewMetadata] = [:]

    private init() {
        refresh()
        subscribe()
        subscribeToPermissions()
        subscribeToRegistry()
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    func isRunning(bundleIdentifier: String) -> Bool {
        runningByBundleID[bundleIdentifier] != nil
    }

    func isFrontmost(bundleIdentifier: String) -> Bool {
        frontmostBundleIdentifier == bundleIdentifier
    }

    func isHidden(bundleIdentifier: String) -> Bool {
        runningByBundleID[bundleIdentifier]?.isHidden == true
    }

    func hasOpenWindows(bundleIdentifier: String) -> Bool {
        bundleIdentifiersWithWindows.contains(bundleIdentifier)
    }

    func minimizedWindowPreview(for window: AppWindow) -> NSImage? {
        minimizedWindowPreviews[window.windowIdentifier]
    }

    func activateOrOpen(bundleIdentifier: String) {
        guard let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            // Not running: launch it.
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
                openApplication(at: appURL)
            }
            return
        }

        let accessibilityGranted = PermissionsService.shared.accessibility == .granted
        let allWindows = accessibilityGranted ? appWindows(bundleIdentifier: bundleIdentifier) : []
        let visibleWindows = allWindows.filter { !$0.isMinimized }
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier
            && !runningApp.isHidden

        // No AX windows can also mean every window is on another Space (AX
        // can't see those): activate to switch Spaces instead of reopening.
        if accessibilityGranted, allWindows.isEmpty {
            if hasWindowOnAnotherSpace(pid: runningApp.processIdentifier) {
                runningApp.unhide()
                runningApp.activateTransferringFrontmost(options: [.activateAllWindows])
            } else if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
                openApplication(at: appURL)
            }
            return
        }

        // Running but every window is minimized: restore the most-recently-minimized.
        if accessibilityGranted, visibleWindows.isEmpty, !allWindows.isEmpty,
           let lastMinimized = minimizedWindows.last(where: { $0.bundleIdentifier == bundleIdentifier }) {
            _ = restoreMinimizedWindow(lastMinimized)
            return
        }

        // Already frontmost with at least one visible window: apply user preference.
        if isFrontmost, !visibleWindows.isEmpty {
            applyFrontmostAppTileClickBehavior(
                runningApp: runningApp,
                visibleWindows: visibleWindows
            )
            return
        }

        // Default: bring the app forward.
        runningApp.unhide()
        runningApp.activateTransferringFrontmost(options: [.activateAllWindows])
    }

    /// Whether the window server knows a live, ordinary window for `pid` that
    /// isn't on the active Space (ordered-in filters stale closed-window entries).
    private func hasWindowOnAnotherSpace(pid: pid_t) -> Bool {
        guard let entries = CGWindowListCopyWindowInfo([], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let connection = CGSMainConnectionID()
        return entries.contains { entry in
            guard (entry[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (entry[kCGWindowLayer as String] as? Int) == 0,
                  ((entry[kCGWindowAlpha as String] as? Double) ?? 0) > 0,
                  (entry[kCGWindowIsOnscreen as String] as? Bool) != true,
                  let windowID = entry[kCGWindowNumber as String] as? CGWindowID else {
                return false
            }
            return SLSWindowIsOrderedIn(connection, windowID)
        }
    }

    private func applyFrontmostAppTileClickBehavior(
        runningApp: NSRunningApplication,
        visibleWindows: [AppWindow]
    ) {
        let resolved = DockyPreferences.shared.appTileFrontmostClickBehavior

        switch resolved {
        case .none:
            return
        case .hide:
            runningApp.hide()
        case .cycleWindows:
            cycleFrontmostAppWindows(visibleWindows)
        case .minimizeAll:
            minimizeAllWindows(visibleWindows)
        }
    }

    private func cycleFrontmostAppWindows(_ visibleWindows: [AppWindow]) {
        guard visibleWindows.count > 1, let next = visibleWindows.last else { return }
        _ = focus(window: next)
    }

    private func minimizeAllWindows(_ visibleWindows: [AppWindow]) {
        for window in visibleWindows {
            _ = minimize(window: window)
        }
    }

    func open(fileURLs: [URL], withApplicationBundleIdentifier bundleIdentifier: String) {
        guard !fileURLs.isEmpty,
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(fileURLs, withApplicationAt: appURL, configuration: configuration) { _, error in
            guard let error else {
                return
            }

            NSLog("[Docky] Failed to open dropped files with app %@: %@ (%@)", bundleIdentifier, fileURLs.map(\.path).joined(separator: ", "), error.localizedDescription)
        }
    }

    func appWindows(bundleIdentifier: String) -> [AppWindow] {
        WindowRegistry.shared.windows(forBundleIdentifier: bundleIdentifier)
    }

    func switchableWindows(forceRefresh: Bool = false) -> [AppWindow] {
        // Registry is event-driven; the cached snapshot is always fresh, so
        // `forceRefresh` is now a no-op kept for source-compat.
        _ = forceRefresh
        return WindowRegistry.shared.visible
    }

    func appWindowPreview(for window: AppWindow) -> NSImage? {
        let appWindowPreview = appWindowPreviews[window.windowIdentifier]
        // The minimized thumbnail is taken when the window is minimized, so it
        // is newer than whatever was last captured on request.
        return window.isMinimized
            ? minimizedWindowPreviews[window.windowIdentifier] ?? appWindowPreview
            : appWindowPreview
    }

    func liveFocusPreviewImage(for window: AppWindow) async -> NSImage? {
        guard PermissionsService.shared.screenCapture == .granted else {
            return appWindowPreviews[window.windowIdentifier]
        }

        if let cgWindowID = window.cgWindowID,
           let cgImage = CGWindowListCreateImagePrivate(
               .null,
               [.optionIncludingWindow],
               cgWindowID,
               [.boundsIgnoreFraming, .bestResolution]
           ) {
            return makeFullSizeImage(from: cgImage)
        }

        return await captureFullSizeAppWindowImage(for: window) ?? appWindowPreviews[window.windowIdentifier]
    }

    func startLiveFocusPreview(
        for window: AppWindow,
        onFrame: @escaping @MainActor (NSImage?) -> Void
    ) async -> Bool {
        stopLiveFocusPreview()

        guard PermissionsService.shared.screenCapture == .granted else {
            return false
        }

        do {
            let shareableContent = try await shareableContentIncludingOffscreenWindows()
            guard let shareableWindow = matchingShareableWindow(for: window, in: shareableContent.windows) else {
                return false
            }

            let session = LiveWindowPreviewSession(
                shareableWindow: shareableWindow,
                captureSize: fullSizeCaptureSize(for: shareableWindow.frame.size, screenBounds: window.screenBounds),
                onFrame: onFrame
            )
            try await session.start()
            liveFocusPreviewSession = session
            return true
        } catch {
            NSLog("[Docky] Live focus preview stream failed for \(window.windowIdentifier): \(error.localizedDescription)")
            liveFocusPreviewSession = nil
            return false
        }
    }

    func stopLiveFocusPreview() {
        liveFocusPreviewSession?.stop()
        liveFocusPreviewSession = nil
    }

    @discardableResult
    func focus(window: AppWindow) -> Bool {
        let didFocus = WindowRegistry.shared.focus(window)
        if didFocus {
            refreshPreviewAfterFocus(for: window)
        }
        return didFocus
    }

    /// Grabs a fresh thumbnail right after a window is focused so the
    /// switcher and hover popover show current content the next time they
    /// open, instead of a stale cached frame. The window is on screen and
    /// frontmost at this point, so this is the best chance for an accurate
    /// capture. Overwrites any cached preview unconditionally.
    private func refreshPreviewAfterFocus(for window: AppWindow) {
        guard PermissionsService.shared.screenCapture == .granted else {
            return
        }

        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.postFocusPreviewCaptureDelay)
            guard let preview = await self.captureAppWindowPreview(for: window) else { return }

            self.storeAppWindowPreview(preview, for: window)

            // The window is no longer minimized; drop any stale minimized
            // thumbnail so it doesn't linger once the window is back up.
            if self.minimizedWindowPreviews[window.windowIdentifier] != nil {
                var minimized = self.minimizedWindowPreviews
                minimized.removeValue(forKey: window.windowIdentifier)
                self.minimizedWindowPreviews = minimized
            }
        }
    }

    func focusApplication(bundleIdentifier: String) {
        guard let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return
        }

        runningApp.unhide()
        runningApp.activateTransferringFrontmost()
    }

    @discardableResult
    func minimize(window: AppWindow) -> Bool {
        WindowRegistry.shared.minimize(window)
    }

    @discardableResult
    func close(window: AppWindow) -> Bool {
        WindowRegistry.shared.close(window)
    }

    // MARK: - Window geometry actions

    @discardableResult
    func zoom(window: AppWindow) -> Bool {
        let ok = WindowRegistry.shared.zoom(window)
        if ok { _ = focus(window: window) }
        return ok
    }

    @discardableResult
    func fill(window: AppWindow) -> Bool {
        guard let screen = currentScreen(for: window) else { return false }
        let ok = resize(window, toNSFrame: screen.visibleFrame)
        if ok { _ = focus(window: window) }
        return ok
    }

    @discardableResult
    func center(window: AppWindow) -> Bool {
        guard let screen = currentScreen(for: window),
              let size = window.frame?.size, size.width > 0, size.height > 0 else {
            return false
        }
        let v = screen.visibleFrame
        let target = CGRect(
            x: v.midX - size.width / 2,
            y: v.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        let ok = resize(window, toNSFrame: target)
        if ok { _ = focus(window: window) }
        return ok
    }

    @discardableResult
    func fillLeftHalf(window: AppWindow) -> Bool {
        fillRect(of: window) { v in
            CGRect(x: v.minX, y: v.minY, width: v.width / 2, height: v.height)
        }
    }

    @discardableResult
    func fillRightHalf(window: AppWindow) -> Bool {
        fillRect(of: window) { v in
            CGRect(x: v.midX, y: v.minY, width: v.width / 2, height: v.height)
        }
    }

    @discardableResult
    func fillTopHalf(window: AppWindow) -> Bool {
        // NSScreen Y grows upward; "top half" sits at higher Y.
        fillRect(of: window) { v in
            CGRect(x: v.minX, y: v.midY, width: v.width, height: v.height / 2)
        }
    }

    @discardableResult
    func fillBottomHalf(window: AppWindow) -> Bool {
        fillRect(of: window) { v in
            CGRect(x: v.minX, y: v.minY, width: v.width, height: v.height / 2)
        }
    }

    @discardableResult
    func fillTopLeftQuarter(window: AppWindow) -> Bool {
        fillRect(of: window) { v in
            CGRect(x: v.minX, y: v.midY, width: v.width / 2, height: v.height / 2)
        }
    }

    @discardableResult
    func fillTopRightQuarter(window: AppWindow) -> Bool {
        fillRect(of: window) { v in
            CGRect(x: v.midX, y: v.midY, width: v.width / 2, height: v.height / 2)
        }
    }

    @discardableResult
    func fillBottomLeftQuarter(window: AppWindow) -> Bool {
        fillRect(of: window) { v in
            CGRect(x: v.minX, y: v.minY, width: v.width / 2, height: v.height / 2)
        }
    }

    @discardableResult
    func fillBottomRightQuarter(window: AppWindow) -> Bool {
        fillRect(of: window) { v in
            CGRect(x: v.midX, y: v.minY, width: v.width / 2, height: v.height / 2)
        }
    }

    private func fillRect(of window: AppWindow, _ make: (CGRect) -> CGRect) -> Bool {
        guard let screen = currentScreen(for: window) else { return false }
        let ok = resize(window, toNSFrame: make(screen.visibleFrame))
        if ok { _ = focus(window: window) }
        return ok
    }

    /// Tiles up to four windows on the screen of the first window (the
    /// "anchor"). Order matters: the first window in `windows` takes the
    /// first-named position in the layout (e.g., for `.leftRight`, windows[0]
    /// is the left half). Caller is expected to pass windows in the order
    /// the user understands as "first" (typically WindowRegistry MRU).
    @discardableResult
    func tile(windows: [AppWindow], layout: AppFolderTileLayout) -> Bool {
        guard windows.count >= 2,
              let screen = currentScreen(for: windows[0]) else { return false }
        let v = screen.visibleFrame
        let leftHalf = CGRect(x: v.minX, y: v.minY, width: v.width / 2, height: v.height)
        let rightHalf = CGRect(x: v.midX, y: v.minY, width: v.width / 2, height: v.height)
        let topHalf = CGRect(x: v.minX, y: v.midY, width: v.width, height: v.height / 2)
        let bottomHalf = CGRect(x: v.minX, y: v.minY, width: v.width, height: v.height / 2)
        let quarters: [CGRect] = [
            CGRect(x: v.minX, y: v.midY, width: v.width / 2, height: v.height / 2), // TL
            CGRect(x: v.midX, y: v.midY, width: v.width / 2, height: v.height / 2), // TR
            CGRect(x: v.minX, y: v.minY, width: v.width / 2, height: v.height / 2), // BL
            CGRect(x: v.midX, y: v.minY, width: v.width / 2, height: v.height / 2), // BR
        ]

        let placements: [(AppWindow, CGRect)]
        switch layout {
        case .leftRight:
            placements = [(windows[0], leftHalf), (windows[1], rightHalf)]
        case .rightLeft:
            placements = [(windows[0], rightHalf), (windows[1], leftHalf)]
        case .topBottom:
            placements = [(windows[0], topHalf), (windows[1], bottomHalf)]
        case .bottomTop:
            placements = [(windows[0], bottomHalf), (windows[1], topHalf)]
        case .quarters:
            let n = min(windows.count, 4)
            placements = (0..<n).map { (windows[$0], quarters[$0]) }
        }

        var allOk = true
        for (window, frame) in placements {
            allOk = resize(window, toNSFrame: frame) && allOk
        }
        // Surface every tiled window, windows on inactive Spaces won't be
        // visible after resize until SLPS pulls them forward. Focus in order
        // so the first-in-the-layout-name window ends up frontmost / key.
        for (window, _) in placements.reversed() {
            _ = focus(window: window)
        }
        return allOk
    }

    /// Routes an NSScreen-space target rect through the AX-space (Y-flipped
    /// against the primary display) coordinates that `WindowRegistry.resize`
    /// expects. Same flip used by `WindowReservationService`.
    private func resize(_ window: AppWindow, toNSFrame nsFrame: CGRect) -> Bool {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return false }
        let axFrame = CGRect(
            x: nsFrame.minX,
            y: primaryHeight - nsFrame.maxY,
            width: nsFrame.width,
            height: nsFrame.height
        )
        return WindowRegistry.shared.resize(window, to: axFrame)
    }

    /// Picks the NSScreen the window mostly occupies. Falls back to the main
    /// screen when AX has no frame for the window (some apps return zero).
    private func currentScreen(for window: AppWindow) -> NSScreen? {
        guard let axFrame = window.frame,
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return NSScreen.main
        }
        let nsFrame = CGRect(
            x: axFrame.minX,
            y: primaryHeight - axFrame.maxY,
            width: axFrame.width,
            height: axFrame.height
        )
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in NSScreen.screens {
            let intersection = screen.frame.intersection(nsFrame)
            let area = intersection.width * intersection.height
            if area > 0, area > (best?.area ?? 0) {
                best = (screen, area)
            }
        }
        return best?.screen ?? NSScreen.main
    }

    private func openApplication(at appURL: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(
            at: appURL,
            configuration: configuration,
            completionHandler: nil
        )
    }

    func revealApplicationInFinder(bundleIdentifier: String) {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return
        }

        NSWorkspace.shared.activateFileViewerSelecting([appURL])
    }

    func showAllWindows(bundleIdentifier: String) {
        guard let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return
        }

        runningApp.unhide()
        runningApp.activateTransferringFrontmost()
        // The Dock targets App Exposé at whatever app is frontmost when the
        // call arrives. The small delay lets activation land first so Exposé
        // surfaces the correct app's windows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            CoreDockSendNotification("com.apple.expose.front.awake")
        }
    }

    @discardableResult
    func restoreMinimizedWindow(_ window: AppWindow) -> Bool {
        WindowRegistry.shared.focus(window)
    }

    @discardableResult
    func closeMinimizedWindow(_ window: AppWindow) -> Bool {
        WindowRegistry.shared.close(window)
    }

    func hide(bundleIdentifier: String) {
        guard let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return
        }

        runningApp.hide()
    }

    func quit(bundleIdentifier: String, force: Bool = false) {
        guard let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return
        }

        if force {
            runningApp.forceTerminate()
        } else {
            runningApp.terminate()
        }
    }

    func refresh() {
        // Docky is invisible to itself: filtering at this source removes
        // it from every downstream surface (dock tiles, settings pickers,
        // grouped running apps in folders, etc.) without needing per-site
        // exclusions. Matched by bundle ID so debug launches from Xcode
        // are filtered too.
        let dockyBundleID = Bundle.main.bundleIdentifier
        let regular = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleIdentifier != dockyBundleID
        }
        var newMap: [String: RunningApp] = [:]
        for app in regular {
            guard let bundleID = app.bundleIdentifier else { continue }
            newMap[bundleID] = RunningApp(
                bundleIdentifier: bundleID,
                localizedName: app.localizedName ?? bundleID,
                processIdentifier: app.processIdentifier,
                bundleURL: app.bundleURL,
                launchDate: app.launchDate,
                isHidden: app.isHidden
            )
        }

        let ordered = newMap.values.sorted(by: Self.byLaunchDate)

        runningByBundleID = newMap
        if runningApps != ordered {
            runningApps = ordered
        }
        refreshWindowDerivedState()
    }

    /// Oldest → newest. Apps without a launchDate (rare; system apps launched
    /// before our process) are treated as oldest. Bundle identifier is used
    /// as a deterministic tiebreaker.
    nonisolated private static func byLaunchDate(_ lhs: RunningApp, _ rhs: RunningApp) -> Bool {
        switch (lhs.launchDate, rhs.launchDate) {
        case let (l?, r?):
            return l == r
                ? lhs.bundleIdentifier < rhs.bundleIdentifier
                : l < r
        case (nil, _?): return true
        case (_?, nil): return false
        case (nil, nil): return lhs.bundleIdentifier < rhs.bundleIdentifier
        }
    }

    private func subscribe() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        for name in names {
            let token = center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refresh()
            }
            observers.append(token)
        }

        // Track the frontmost (foreground) app independently of the
        // running-apps list so the "active tile background" can paint
        // under just the focused tile, not every running one.
        let frontmostToken = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.updateFrontmost(app ?? NSWorkspace.shared.frontmostApplication)
        }
        observers.append(frontmostToken)

        // Seed once so the first render after launch already reflects
        // whichever app was foreground when Docky came up.
        updateFrontmost(NSWorkspace.shared.frontmostApplication)
    }

    private func updateFrontmost(_ app: NSRunningApplication?) {
        let next = app?.bundleIdentifier
        guard next != frontmostBundleIdentifier else { return }
        frontmostBundleIdentifier = next
    }

    private func subscribeToPermissions() {
        PermissionsService.shared.$screenCapture
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshWindowDerivedState()
            }
            .store(in: &cancellables)
    }

    /// Mirrors the registry's window list into the published `minimizedWindows`
    /// array and drives preview captures. Called whenever the registry's
    /// snapshot, the running-apps list, or the screen-capture permission
    /// changes.
    ///
    /// Also re-runs the full `refresh()` so the published running-apps list
    /// catches apps whose `activationPolicy` promotes to `.regular` *after*
    /// `didLaunchApplicationNotification` (some apps launch as `.prohibited`
    /// or `.accessory` and only become dock-eligible once their first
    /// window appears). The `runningApps` setter is diff-guarded so this
    /// extra pass costs nothing when no app changed eligibility.
    ///
    /// Throttled because dragging or resizing a window changes the registry
    /// many times a second. The `receive(on:)` hop after it matters: `$windows`
    /// fires before the new value is stored, and `refresh()` reads the registry.
    private func subscribeToRegistry() {
        WindowRegistry.shared.$windows
            .throttle(for: registryRefreshInterval, scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
            .store(in: &cancellables)

        // Targeted preview invalidations from the registry: resize-aspect
        // changes and the outgoing window on focus switches. Only marks the
        // cached image as stale; nothing is captured until it is needed.
        WindowRegistry.shared.previewInvalidations
            .receive(on: DispatchQueue.main)
            .sink { [weak self] windowIdentifier in
                // The old image stays available until the next request
                // replaces it.
                self?.appWindowPreviewMetadata.removeValue(forKey: windowIdentifier)
            }
            .store(in: &cancellables)
    }

    /// Debug-only: treat every cached thumbnail as stale and capture all
    /// windows again.
    func forceRefreshWindowPreviews() {
        appWindowPreviewMetadata.removeAll()
        attemptedMinimizedWindowPreviewIDs.removeAll()
        refreshWindowDerivedState()
        requestAppWindowPreviews(for: WindowRegistry.shared.visible)
    }

    private func refreshWindowDerivedState() {
        let registry = WindowRegistry.shared
        let nextMinimized = registry.minimized
        if nextMinimized != minimizedWindows {
            minimizedWindows = nextMinimized
        }
        let nextWithWindows = Set(registry.windows.map(\.bundleIdentifier))
        if nextWithWindows != bundleIdentifiersWithWindows {
            bundleIdentifiersWithWindows = nextWithWindows
        }
        refreshMinimizedWindowPreviews(for: nextMinimized)
        pruneAppWindowPreviews(keeping: registry.windows)
    }

    private func refreshMinimizedWindowPreviews(for windows: [AppWindow]) {
        guard PermissionsService.shared.screenCapture == .granted else {
            if !minimizedWindowPreviews.isEmpty {
                minimizedWindowPreviews = [:]
            }
            attemptedMinimizedWindowPreviewIDs = []
            return
        }

        let activeWindowIdentifiers = Set(windows.map(\.windowIdentifier))
        var updatedPreviews = minimizedWindowPreviews
        var didChange = false

        for windowIdentifier in updatedPreviews.keys where !activeWindowIdentifiers.contains(windowIdentifier) {
            updatedPreviews.removeValue(forKey: windowIdentifier)
            didChange = true
        }

        attemptedMinimizedWindowPreviewIDs = attemptedMinimizedWindowPreviewIDs.intersection(activeWindowIdentifiers)

        for window in windows {
            guard updatedPreviews[window.windowIdentifier] == nil,
                  !attemptedMinimizedWindowPreviewIDs.contains(window.windowIdentifier) else {
                continue
            }

            attemptedMinimizedWindowPreviewIDs.insert(window.windowIdentifier)
            captureMinimizedWindowPreviewIfNeeded(for: window, attempt: 1)
        }

        if didChange {
            minimizedWindowPreviews = updatedPreviews
        }
    }

    private func captureMinimizedWindowPreviewIfNeeded(for window: AppWindow, attempt: Int) {
        Task { [weak self] in
            guard let self else { return }
            let preview = await self.captureMinimizedWindowPreview(for: window)

            // Bail if the window came back on screen while we were
            // capturing; `refreshMinimizedWindowPreviews` has already
            // pruned its id, so a new chain can start cleanly next time.
            guard self.minimizedWindows.contains(where: { $0.windowIdentifier == window.windowIdentifier }) else {
                return
            }

            if let preview {
                guard self.minimizedWindowPreviews[window.windowIdentifier] == nil else { return }
                var updatedPreviews = self.minimizedWindowPreviews
                updatedPreviews[window.windowIdentifier] = preview
                self.minimizedWindowPreviews = updatedPreviews
                return
            }

            // Capture missed (commonly a genie-animation race where the
            // offscreen content isn't ready yet). Retry a bounded number
            // of times before giving up instead of leaving the window
            // permanently thumbnail-less after a single miss.
            guard attempt < self.maxMinimizedPreviewAttempts else { return }
            try? await Task.sleep(for: self.minimizedPreviewRetryDelay)
            guard self.minimizedWindows.contains(where: { $0.windowIdentifier == window.windowIdentifier }),
                  self.minimizedWindowPreviews[window.windowIdentifier] == nil else {
                return
            }
            self.captureMinimizedWindowPreviewIfNeeded(for: window, attempt: attempt + 1)
        }
    }

    /// Drops thumbnails of windows that are gone, or all of them once the
    /// screen-recording permission is.
    private func pruneAppWindowPreviews(keeping windows: [AppWindow]) {
        guard PermissionsService.shared.screenCapture == .granted else {
            appWindowPreviews = [:]
            appWindowPreviewMetadata = [:]
            return
        }

        let liveIdentifiers = Set(windows.map(\.windowIdentifier))
        appWindowPreviews = appWindowPreviews.filter { liveIdentifiers.contains($0.key) }
        appWindowPreviewMetadata = appWindowPreviewMetadata.filter { liveIdentifiers.contains($0.key) }
    }

    /// Captures thumbnails for `windows` that are missing or out of date. Call
    /// it when a surface showing thumbnails opens: capturing in the background
    /// on every window change is what used to slow the dock down. Each result
    /// arrives through `appWindowPreviewCaptures`, and the previous image stays
    /// in the cache until then.
    ///
    /// Minimized windows are skipped, they have no live content to capture.
    func requestAppWindowPreviews(for windows: [AppWindow]) {
        guard PermissionsService.shared.screenCapture == .granted else { return }

        let now = Date()
        let windowsToCapture = windows.filter { window in
            guard !window.isMinimized,
                  !pendingAppWindowPreviewIDs.contains(window.windowIdentifier) else {
                return false
            }
            guard appWindowPreviews[window.windowIdentifier] != nil,
                  let metadata = appWindowPreviewMetadata[window.windowIdentifier] else {
                return true
            }
            return metadata.capturedTitle != window.windowTitle
                || now.timeIntervalSince(metadata.capturedAt) > appWindowPreviewTTL
        }
        guard !windowsToCapture.isEmpty else { return }
        pendingAppWindowPreviewIDs.formUnion(windowsToCapture.map(\.windowIdentifier))

        Task { [weak self] in
            guard let self else { return }

            let shareableContentCache = ShareableContentCache()
            for window in windowsToCapture {
                let preview = await self.captureAppWindowPreview(
                    for: window,
                    shareableContentCache: shareableContentCache
                )
                self.pendingAppWindowPreviewIDs.remove(window.windowIdentifier)
                if let preview {
                    self.storeAppWindowPreview(preview, for: window)
                }
            }
        }
    }

    private func storeAppWindowPreview(_ preview: NSImage, for window: AppWindow) {
        appWindowPreviews[window.windowIdentifier] = preview
        appWindowPreviewMetadata[window.windowIdentifier] = PreviewMetadata(
            capturedAt: Date(),
            capturedTitle: window.windowTitle
        )
        appWindowPreviewCaptures.send(
            AppWindowPreviewCapture(windowIdentifier: window.windowIdentifier, image: preview)
        )
    }

    private func captureAppWindowPreview(
        for window: AppWindow,
        shareableContentCache: ShareableContentCache? = nil
    ) async -> NSImage? {
        guard PermissionsService.shared.screenCapture == .granted else {
            return nil
        }

        let thumbnailSize = CGSize(width: 480, height: 300)
        if let cgWindowID = window.cgWindowID,
           let thumbnail = await Self.captureThumbnail(
               of: cgWindowID,
               expectedFrame: window.frame,
               maxSize: thumbnailSize
           ) {
            return thumbnail
        }

        do {
            let shareableContent: SCShareableContent
            if let shareableContentCache {
                if let cachedContent = shareableContentCache.content {
                    shareableContent = cachedContent
                } else {
                    let fetchedContent = try await shareableContentIncludingOffscreenWindows()
                    shareableContentCache.content = fetchedContent
                    shareableContent = fetchedContent
                }
            } else {
                shareableContent = try await shareableContentIncludingOffscreenWindows()
            }

            guard let shareableWindow = matchingShareableWindow(for: window, in: shareableContent.windows) else {
                NSLog(
                    "[Docky] App window preview: no shareable window for \(window.windowIdentifier) title=\(window.windowTitle) totalShareableWindows=\(shareableContent.windows.count)"
                )
                return nil
            }

            if let thumbnail = await Self.captureThumbnail(
                of: shareableWindow.windowID,
                expectedFrame: window.frame,
                maxSize: thumbnailSize
            ) {
                return thumbnail
            }

            let configuration = SCStreamConfiguration()
            let captureSize = constrainedCaptureSize(for: shareableWindow.frame.size)
            configuration.width = Int(captureSize.width)
            configuration.height = Int(captureSize.height)
            configuration.capturesAudio = false
            if FeatureGate.shared.isAvailable(.streamMicrophoneCapture), #available(macOS 15.0, *) {
                configuration.captureMicrophone = false
            }
            configuration.showsCursor = false
            configuration.scalesToFit = true
            configuration.ignoreShadowsSingleWindow = true
            configuration.ignoreGlobalClipSingleWindow = true

            let filter = SCContentFilter(desktopIndependentWindow: shareableWindow)
            let cgImage = try await captureImage(contentFilter: filter, configuration: configuration)
            return Self.makeThumbnail(from: cgImage, maxSize: thumbnailSize)
        } catch {
            NSLog("[Docky] App window preview capture failed for \(window.windowIdentifier): \(error.localizedDescription)")
            return nil
        }
    }

    private func captureFullSizeAppWindowImage(for window: AppWindow) async -> NSImage? {
        guard PermissionsService.shared.screenCapture == .granted else {
            return nil
        }

        do {
            let shareableContent = try await shareableContentIncludingOffscreenWindows()
            guard let shareableWindow = matchingShareableWindow(for: window, in: shareableContent.windows) else {
                return nil
            }

            let configuration = SCStreamConfiguration()
            let captureSize = fullSizeCaptureSize(for: shareableWindow.frame.size, screenBounds: window.screenBounds)
            configuration.width = Int(captureSize.width)
            configuration.height = Int(captureSize.height)
            configuration.capturesAudio = false
            if FeatureGate.shared.isAvailable(.streamMicrophoneCapture), #available(macOS 15.0, *) {
                configuration.captureMicrophone = false
            }
            configuration.showsCursor = false
            configuration.scalesToFit = false
            configuration.ignoreShadowsSingleWindow = true
            configuration.ignoreGlobalClipSingleWindow = true

            let filter = SCContentFilter(desktopIndependentWindow: shareableWindow)
            let cgImage = try await captureImage(contentFilter: filter, configuration: configuration)
            return makeFullSizeImage(from: cgImage)
        } catch {
            NSLog("[Docky] Live focus preview capture failed for \(window.windowIdentifier): \(error.localizedDescription)")
            return nil
        }
    }

    private func captureMinimizedWindowPreview(for window: AppWindow) async -> NSImage? {
        guard PermissionsService.shared.screenCapture == .granted else {
            return nil
        }

        do {
            let shareableContent = try await shareableContentIncludingOffscreenWindows()
            guard let shareableWindow = matchingShareableWindow(for: window, in: shareableContent.windows) else {
                NSLog(
                    "[Docky] Minimized window preview: no shareable window for \(window.windowIdentifier) title=\(window.windowTitle) totalShareableWindows=\(shareableContent.windows.count)"
                )
                return nil
            }

            if let thumbnail = await Self.captureThumbnail(
                of: shareableWindow.windowID,
                expectedFrame: window.frame,
                maxSize: CGSize(width: 320, height: 200)
            ) {
                return thumbnail
            }

            let configuration = SCStreamConfiguration()
            let captureSize = constrainedCaptureSize(for: shareableWindow.frame.size)
            configuration.width = Int(captureSize.width)
            configuration.height = Int(captureSize.height)
            configuration.capturesAudio = false
            if FeatureGate.shared.isAvailable(.streamMicrophoneCapture), #available(macOS 15.0, *) {
                configuration.captureMicrophone = false
            }
            configuration.showsCursor = false
            configuration.scalesToFit = true
            configuration.ignoreShadowsSingleWindow = true
            configuration.ignoreGlobalClipSingleWindow = true

            let filter = SCContentFilter(desktopIndependentWindow: shareableWindow)
            let cgImage = try await captureImage(contentFilter: filter, configuration: configuration)
            return Self.makeThumbnail(from: cgImage, maxSize: CGSize(width: 320, height: 200))
        } catch {
            NSLog("[Docky] Minimized window preview capture failed for \(window.windowIdentifier): \(error.localizedDescription)")
            return nil
        }
    }

    private func matchingShareableWindow(for window: AppWindow, in windows: [SCWindow]) -> SCWindow? {
        // Exact identity match on the CGWindowID. `SCWindow.windowID` is a
        // CGWindowID, as is `cgWindowID` (resolved via `_AXUIElementGetWindow`).
        // The old code compared `windowNumber` here — that's the `AXWindowNumber`
        // attribute, a *different* value — so the exact match silently failed and
        // two same-titled windows (e.g. two Helium windows) fell through to the
        // title+index fallback and got swapped.
        if let cgWindowID = window.cgWindowID,
           let exactMatch = windows.first(where: { $0.windowID == cgWindowID }) {
            return exactMatch
        }

        let candidates = windows.filter { shareableWindow in
            guard let owningApplication = shareableWindow.owningApplication else {
                return false
            }

            return owningApplication.processID == window.processIdentifier
                || owningApplication.bundleIdentifier == window.bundleIdentifier
        }

        // Frame-shape filter: when AX gave us a frame, prefer
        // SCWindows whose own frame matches that frame's size
        // within a reasonable tolerance. This eliminates sliver
        // overlays (chrome strips, dynamic-island shims, etc.)
        // that an app owns alongside its real content window —
        // a single Simulator process can publish a thin "control"
        // window plus the actual iPhone content window, and the
        // legacy match-by-title/index path would happily pick the
        // strip and we'd capture a 4-pixel-tall thumbnail.
        let shapeMatched = candidates.filter { sc in
            isFrameApproximatelyEqual(sc.frame, to: window.frame)
        }
        let primaryPool = shapeMatched.isEmpty ? candidates : shapeMatched

        let titledCandidates = primaryPool.filter { shareableWindow in
            normalizedWindowTitle(shareableWindow.title) == normalizedWindowTitle(window.windowTitle)
        }

        // Fallback index: position of `window` within its app's window list.
        // The registry maintains stable ordering, so this is consistent across
        // calls within a process run.
        let lookupIndex = WindowRegistry.shared
            .windows(forBundleIdentifier: window.bundleIdentifier)
            .firstIndex(where: { $0.id == window.id }) ?? 0

        if titledCandidates.indices.contains(lookupIndex) {
            return titledCandidates[lookupIndex]
        }

        if let titleMatch = titledCandidates.first {
            return titleMatch
        }

        if primaryPool.indices.contains(lookupIndex) {
            return primaryPool[lookupIndex]
        }

        return primaryPool.first ?? candidates.first
    }

    /// True when both rectangles have positive sizes and each
    /// dimension is within 20% of the other. Used to reject
    /// sliver / chrome SCWindows that don't resemble the AX
    /// element's reported window.
    private func isFrameApproximatelyEqual(_ a: CGRect, to b: CGRect?) -> Bool {
        guard let b, a.width > 0, a.height > 0, b.width > 0, b.height > 0 else {
            return false
        }
        let dw = abs(a.width - b.width) / b.width
        let dh = abs(a.height - b.height) / b.height
        return dw < 0.20 && dh < 0.20
    }

    /// Sanity check on a `CGWindowListCreateImagePrivate` result:
    /// the legacy API will happily hand back a 4-px-tall strip when
    /// the supplied window ID points at a chrome / overlay window
    /// rather than the AX element's actual content. If the captured
    /// CGImage's aspect ratio is more than 3× off from the AX frame
    /// we discard it and let the call site fall through to the SC
    /// path.
    nonisolated private static func isCaptureShapeReasonable(_ cgImage: CGImage, expectedFrame: CGRect?) -> Bool {
        guard let expectedFrame, expectedFrame.width > 0, expectedFrame.height > 0,
              cgImage.width > 0, cgImage.height > 0 else {
            return true
        }
        let imageRatio = CGFloat(cgImage.width) / CGFloat(cgImage.height)
        let frameRatio = expectedFrame.width / expectedFrame.height
        let ratio = imageRatio / frameRatio
        return ratio < 3 && ratio > (1.0 / 3.0)
    }

    private func normalizedWindowTitle(_ title: String?) -> String {
        (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func shareableContentIncludingOffscreenWindows() async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { continuation in
            SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let content else {
                    continuation.resume(throwing: NSError(domain: "Docky.WindowPreview", code: -2, userInfo: nil))
                    return
                }

                continuation.resume(returning: content)
            }
        }
    }

    private func constrainedCaptureSize(for sourceSize: CGSize) -> CGSize {
        guard sourceSize.width > 0, sourceSize.height > 0 else {
            return CGSize(width: 320, height: 200)
        }

        let maxSize = CGSize(width: 640, height: 400)
        let scale = min(maxSize.width / sourceSize.width, maxSize.height / sourceSize.height, 1)
        return CGSize(
            width: max(1, floor(sourceSize.width * scale)),
            height: max(1, floor(sourceSize.height * scale))
        )
    }

    private func fullSizeCaptureSize(for sourceSize: CGSize, screenBounds: CGRect?) -> CGSize {
        guard sourceSize.width > 0, sourceSize.height > 0 else {
            return CGSize(width: 1, height: 1)
        }

        let scaleFactor = backingScaleFactor(for: screenBounds)

        return CGSize(
            width: max(1, ceil(sourceSize.width * scaleFactor)),
            height: max(1, ceil(sourceSize.height * scaleFactor))
        )
    }

    private func backingScaleFactor(for screenBounds: CGRect?) -> CGFloat {
        guard let screenBounds else {
            return NSScreen.main?.backingScaleFactor ?? 2
        }

        let bestScreen = NSScreen.screens.max { lhs, rhs in
            intersectionArea(lhs.frame, with: screenBounds) < intersectionArea(rhs.frame, with: screenBounds)
        }

        return bestScreen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func intersectionArea(_ lhs: CGRect, with rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, !intersection.isEmpty else {
            return 0
        }

        return intersection.width * intersection.height
    }

    private func captureImage(
        contentFilter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        return try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(contentFilter: contentFilter, configuration: configuration) { image, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let image else {
                    continuation.resume(throwing: NSError(domain: "Docky.WindowPreview", code: -1, userInfo: nil))
                    return
                }

                continuation.resume(returning: image)
            }
        }
    }

    /// Captures a window and scales it down off the main thread. A capture is
    /// a full-resolution bitmap, so doing this on main drops dock frames.
    nonisolated private static func captureThumbnail(
        of windowID: CGWindowID,
        expectedFrame: CGRect?,
        maxSize: CGSize
    ) async -> NSImage? {
        await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let cgImage = CGWindowListCreateImagePrivate(
                .null,
                [.optionIncludingWindow],
                windowID,
                [.boundsIgnoreFraming, .bestResolution]
            ), isCaptureShapeReasonable(cgImage, expectedFrame: expectedFrame) else {
                return nil
            }
            return makeThumbnail(from: cgImage, maxSize: maxSize)
        }.value
    }

    /// Scales `cgImage` to fit `maxSize` points, with two pixels per point so
    /// it stays sharp on Retina displays.
    nonisolated private static func makeThumbnail(from cgImage: CGImage, maxSize: CGSize) -> NSImage? {
        guard cgImage.width > 0, cgImage.height > 0 else {
            return nil
        }

        let sourceSize = CGSize(width: cgImage.width, height: cgImage.height)
        let scale = min(maxSize.width / sourceSize.width, maxSize.height / sourceSize.height, 1)
        let thumbnailSize = CGSize(
            width: max(1, floor(sourceSize.width * scale)),
            height: max(1, floor(sourceSize.height * scale))
        )
        let pixelWidth = min(cgImage.width, Int(thumbnailSize.width) * 2)
        let pixelHeight = min(cgImage.height, Int(thumbnailSize.height) * 2)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard let scaled = context.makeImage() else { return nil }

        let thumbnail = NSImage(cgImage: scaled, size: thumbnailSize)
        thumbnail.isTemplate = false
        return thumbnail
    }

    private func makeFullSizeImage(from cgImage: CGImage) -> NSImage? {
        guard cgImage.width > 0, cgImage.height > 0 else {
            return nil
        }

        let image = NSImage(
            cgImage: cgImage,
            size: CGSize(width: cgImage.width, height: cgImage.height)
        )
        image.isTemplate = false
        return image
    }

}

private final class ShareableContentCache {
    var content: SCShareableContent?
}

private final class LiveWindowPreviewSession: NSObject, SCStreamOutput {
    private let stream: SCStream
    private let outputQueue = DispatchQueue(label: "Docky.LiveWindowPreview", qos: .userInteractive)
    private let ciContext = CIContext(options: nil)
    private let onFrame: @MainActor (NSImage?) -> Void
    private var isStopped = false

    init(
        shareableWindow: SCWindow,
        captureSize: CGSize,
        onFrame: @escaping @MainActor (NSImage?) -> Void
    ) {
        let configuration = SCStreamConfiguration()
        configuration.width = Int(captureSize.width)
        configuration.height = Int(captureSize.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 3
        configuration.capturesAudio = false
        if FeatureGate.shared.isAvailable(.streamMicrophoneCapture), #available(macOS 15.0, *) {
            configuration.captureMicrophone = false
        }
        configuration.showsCursor = false
        configuration.scalesToFit = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true

        self.stream = SCStream(
            filter: SCContentFilter(desktopIndependentWindow: shareableWindow),
            configuration: configuration,
            delegate: nil
        )
        self.onFrame = onFrame

        super.init()
    }

    func start() async throws {
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
        try await stream.startCapture()
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true

        try? stream.removeStreamOutput(self, type: .screen)
        Task {
            try? await stream.stopCapture()
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let cgImage = ciContext.createCGImage(ciImage, from: rect) else {
            return
        }

        let image = NSImage(cgImage: cgImage, size: CGSize(width: cgImage.width, height: cgImage.height))
        image.isTemplate = false

        Task { @MainActor in
            self.onFrame(image)
        }
    }
}
