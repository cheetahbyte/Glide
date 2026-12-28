import AppKit
@preconcurrency import ScreenCaptureKit
import SwiftUI

final class GlideControl {
    private static let presentTimeout: TimeInterval = 0.25
    private static let dismissDuration: TimeInterval = 0.34

    private let manager: TilingManager
    private let model = OverviewModel()
    private var panel: OverviewPanel?
    private var displayID: CGDirectDisplayID?
    private var captureTask: Task<Void, Never>?
    private var scrollMonitor: Any?
    private var wallpapers: [URL: NSImage] = [:]

    var isOpen: Bool { panel != nil }

    init(manager: TilingManager) {
        self.manager = manager
        model.onMove = { [weak self] window, lane, index in self?.move(window, toWorkspace: lane, at: index) }
        model.onFocus = { [weak self] window in self?.close(focusing: window) }
        model.onSwitch = { [weak self] workspace in self?.close(switchingTo: workspace) }
        model.onDismiss = { [weak self] in self?.close() }
    }

    func toggle() {
        isOpen ? close() : open()
    }

    func open() {
        guard !isOpen, let overview = manager.overview(),
              let screen = NSScreen.screens.first(where: { $0.displayID == overview.displayID }) else { return }
        displayID = overview.displayID
        model.cancelDrag()
        model.presented = false
        model.hovered = nil
        model.hoveredLane = nil
        model.thumbnails = [:]
        model.size = screen.frame.size
        model.viewport = overview.viewport.offsetBy(dx: -overview.displayFrame.minX, dy: -overview.displayFrame.minY)
        model.gap = overview.gap
        model.wallpaper = wallpaper(for: screen)
        load(overview, resetOffsets: true)

        let panel = OverviewPanel(screen: screen, content: NSHostingView(rootView: OverviewView(model: model)))
        panel.onCancel = { [weak self] in self?.close() }
        panel.orderFrontRegardless()
        panel.makeKey()
        self.panel = panel
        monitorScrolling(in: panel)

        guard #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() else {
            present()
            return
        }
        // Previews of the current workspace load first so the opening zoom starts from real pixels.
        let active = Set(overview.lanes[overview.activeIndex].windows)
        let first = overview.frames.filter { active.contains($0.key) }
        let rest = overview.frames.filter { !active.contains($0.key) }
        captureTask = Task { [weak self, model] in
            await WindowThumbnails.capture(first) { model.thumbnails[$0] = NSImage(cgImage: $1, size: .zero) }
            self?.present()
            await WindowThumbnails.capture(rest) { model.thumbnails[$0] = NSImage(cgImage: $1, size: .zero) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.presentTimeout) { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel else { return }
            self.present()
        }
    }

    func close() {
        dismiss()
    }

    private func close(focusing window: AXWindow) {
        manager.focusFromOverview(window)
        dismiss()
    }

    private func close(switchingTo workspace: Int) {
        if let displayID { manager.switchFromOverview(toWorkspace: workspace, on: displayID) }
        dismiss()
    }

    private func present() {
        guard let panel, !model.presented else { return }
        // Let the starting frames render once before animating away from them.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel === panel else { return }
            self.model.presented = true
        }
    }

    private func dismiss() {
        guard let panel else { return }
        captureTask?.cancel()
        captureTask = nil
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        model.cancelDrag()
        if let displayID, let overview = manager.overview(of: displayID) {
            load(overview, resetOffsets: false)
        }
        model.presented = false
        self.panel = nil
        displayID = nil
        panel.ignoresMouseEvents = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dismissDuration) {
            panel.orderOut(nil)
        }
    }

    private func move(_ window: AXWindow, toWorkspace lane: Int, at index: Int) {
        guard let displayID, let before = manager.overview(of: displayID) else { return }
        let workspace = model.lanes.indices.contains(lane) ? model.lanes[lane].workspace : spareWorkspace(in: before)
        guard let workspace else { return }
        manager.moveFromOverview(window, toWorkspace: workspace, at: index)
        guard let overview = manager.overview(of: displayID) else { return }
        load(overview, resetOffsets: false)
    }

    // An empty workspace that has no lane yet, or a new one past the end.
    private func spareWorkspace(in overview: TilingManager.Overview) -> Int? {
        let shown = Set(model.lanes.map(\.workspace))
        if let empty = overview.lanes.indices.first(where: { overview.lanes[$0].windows.isEmpty && !shown.contains($0) }) {
            return empty
        }
        return overview.lanes.count < Preferences.maxWorkspaces ? overview.lanes.count : nil
    }

    // Empty workspaces get no lane; dragging offers one at the bottom instead.
    private func load(_ overview: TilingManager.Overview, resetOffsets: Bool) {
        let lanes = overview.lanes.enumerated().compactMap { workspace, lane -> OverviewLane? in
            guard !lane.windows.isEmpty else { return nil }
            return OverviewLane(
                workspace: workspace,
                cards: zip(lane.windows, lane.widths).map { window, width in
                    let app = NSRunningApplication(processIdentifier: window.pid)
                    return OverviewCard(
                        window: window,
                        title: window.title.flatMap { $0.isEmpty ? nil : $0 } ?? app?.localizedName ?? "",
                        icon: app?.icon ?? NSWorkspace.shared.icon(for: .application),
                        width: width,
                        isPinned: overview.pinned.contains(window)
                    )
                },
                scroll: lane.scroll
            )
        }
        let shown = Set(lanes.map(\.workspace))
        let canAddLane = overview.lanes.count < Preferences.maxWorkspaces
            || overview.lanes.indices.contains { overview.lanes[$0].windows.isEmpty && !shown.contains($0) }
        model.load(lanes, activeWorkspace: overview.activeIndex, canAddLane: canAddLane, resetOffsets: resetOffsets)
    }

    private func monitorScrolling(in panel: NSPanel) {
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak panel] event in
            guard let self, let panel, event.window === panel else { return event }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let point = CGPoint(x: event.locationInWindow.x, y: panel.frame.height - event.locationInWindow.y)
            self.model.scroll(dx: -dx * scale, dy: -dy * scale, at: point)
            return nil
        }
    }

    private func wallpaper(for screen: NSScreen) -> NSImage? {
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        if let cached = wallpapers[url] { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        wallpapers[url] = image
        return image
    }
}

@available(macOS 14.0, *)
enum WindowThumbnails {
    nonisolated static let maxWidth: CGFloat = 1600

    // Windows have no public AX-to-CGWindowID mapping, so they are matched by owner, frame, and then title.
    static func capture(_ frames: [AXWindow: CGRect], onImage: (AXWindow, CGImage) -> Void) async {
        guard !frames.isEmpty,
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return }
        var jobs: [(AXWindow, SCWindow, CGRect)] = []
        for (window, frame) in frames {
            let candidates = content.windows.filter { candidate in
                candidate.owningApplication?.processID == window.pid && candidate.windowLayer == 0
                    && abs(candidate.frame.minX - frame.minX) < 2 && abs(candidate.frame.minY - frame.minY) < 2
                    && abs(candidate.frame.width - frame.width) < 2 && abs(candidate.frame.height - frame.height) < 2
            }
            let title = window.title
            if let match = candidates.first(where: { $0.title == title }) ?? candidates.first {
                jobs.append((window, match, frame))
            }
        }
        await withTaskGroup(of: (AXWindow, CGImage?).self) { group in
            for (window, match, frame) in jobs {
                group.addTask { (window, await image(of: match, size: frame.size)) }
            }
            for await (window, image) in group {
                guard !Task.isCancelled else { return }
                if let image { onImage(window, image) }
            }
        }
    }

    nonisolated static func image(of window: SCWindow, size: CGSize) async -> CGImage? {
        let config = SCStreamConfiguration()
        let scale = min(1, maxWidth / max(size.width, 1)) * 2
        config.width = Int(size.width * scale)
        config.height = Int(size.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        return try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window),
            configuration: config
        )
    }
}

final class OverviewPanel: NSPanel {
    var onCancel: () -> Void = {}

    init(screen: NSScreen, content: NSView) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        contentView = content
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel()
    }
}
