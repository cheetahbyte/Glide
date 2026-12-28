import AppKit
@preconcurrency import ScreenCaptureKit

// Slow apps (mostly Electron) apply each AX move late, so mid-animation their windows trail the layout.
// While the row moves, such a window waits off screen and a snapshot drawn by Glide takes its place.
final class WindowProxies {
    private struct Target {
        let display: CGDirectDisplayID
        let displayFrame: CGRect
        let frame: CGRect
    }

    private var overlays: [CGDirectDisplayID: NSPanel] = [:]
    private var layers: [AXWindow: CALayer] = [:]
    private var targets: [AXWindow: Target] = [:]
    private var capturing: Set<AXWindow> = []

    static var isAvailable: Bool {
        guard #available(macOS 14.0, *) else { return false }
        return CGPreflightScreenCaptureAccess()
    }

    func isShowing(_ window: AXWindow) -> Bool {
        layers[window] != nil
    }

    func move(_ window: AXWindow, to frame: CGRect, displayID: CGDirectDisplayID, displayFrame: CGRect) {
        let target = Target(display: displayID, displayFrame: displayFrame, frame: frame)
        targets[window] = target
        guard let layer = layers[window] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = layerFrame(target)
        CATransaction.commit()
    }

    // `shouldShow` runs once the snapshot is ready, so a capture that lands after the motion ended is dropped.
    func capture(
        _ windows: [(window: AXWindow, expected: CGRect)],
        shouldShow: @escaping @MainActor (AXWindow) -> Bool,
        onShown: @escaping @MainActor (AXWindow) -> Void
    ) {
        guard #available(macOS 14.0, *), Self.isAvailable else { return }
        let jobs = windows.filter { !capturing.contains($0.window) && layers[$0.window] == nil }
        guard !jobs.isEmpty else { return }
        jobs.forEach { capturing.insert($0.window) }
        let titles = Dictionary(uniqueKeysWithValues: jobs.map { ($0.window, $0.window.title) })
        Task { @MainActor [weak self] in
            defer { jobs.forEach { self?.capturing.remove($0.window) } }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return }
            await withTaskGroup(of: (AXWindow, CGImage?).self) { group in
                for job in jobs {
                    guard let match = Self.match(job.window, expected: job.expected, title: titles[job.window] ?? nil, in: content.windows) else { continue }
                    group.addTask { (job.window, await WindowThumbnails.image(of: match, size: job.expected.size)) }
                }
                for await (window, image) in group {
                    guard let self, let image, shouldShow(window), self.show(window, image) else { continue }
                    onShown(window)
                }
            }
        }
    }

    // The real window is back in place; the snapshot lingers a moment so a slow app can repaint under it.
    func releaseAll(on displayID: CGDirectDisplayID? = nil, after delay: TimeInterval = 0.06) {
        let released = layers.filter { window, _ in displayID == nil || targets[window]?.display == displayID }
        for (window, layer) in released {
            layers.removeValue(forKey: window)
            targets.removeValue(forKey: window)
            guard delay > 0 else {
                remove(layer)
                continue
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.fadeOut(layer) }
            }
        }
    }

    private func show(_ window: AXWindow, _ image: CGImage) -> Bool {
        guard layers[window] == nil, let target = targets[window], let overlay = overlay(for: target) else { return false }
        let layer = CALayer()
        layer.contents = image
        layer.contentsGravity = .resize
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: -4)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = layerFrame(target)
        layer.shadowPath = CGPath(roundedRect: layer.bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)
        overlay.contentView?.layer?.addSublayer(layer)
        CATransaction.commit()
        layers[window] = layer
        overlay.orderFrontRegardless()
        return true
    }

    private func fadeOut(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated { self?.remove(layer) }
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.12
        layer.opacity = 0
        layer.add(fade, forKey: "fade")
        CATransaction.commit()
    }

    private func remove(_ layer: CALayer) {
        let host = layer.superlayer
        layer.removeFromSuperlayer()
        guard host?.sublayers?.isEmpty ?? true else { return }
        overlays.values.first { $0.contentView?.layer === host }?.orderOut(nil)
    }

    // AX frames are top-left based; the overlay's root layer is bottom-left based.
    private func layerFrame(_ target: Target) -> CGRect {
        CGRect(
            x: target.frame.minX - target.displayFrame.minX,
            y: target.displayFrame.maxY - target.frame.maxY,
            width: target.frame.width,
            height: target.frame.height
        )
    }

    private func overlay(for target: Target) -> NSPanel? {
        if let existing = overlays[target.display] { return existing }
        guard let screen = NSScreen.screens.first(where: { $0.displayID == target.display }) else { return nil }
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.layer = CALayer()
        view.wantsLayer = true
        panel.contentView = view
        panel.setFrame(screen.frame, display: false)
        overlays[target.display] = panel
        return panel
    }

    // A trailing window's position is stale, so candidates are matched by owner and size, then title, then distance.
    @available(macOS 14.0, *)
    private static func match(_ window: AXWindow, expected: CGRect, title: String?, in windows: [SCWindow]) -> SCWindow? {
        let candidates = windows.filter { candidate in
            candidate.owningApplication?.processID == window.pid && candidate.windowLayer == 0
                && abs(candidate.frame.width - expected.width) < 2 && abs(candidate.frame.height - expected.height) < 2
        }
        let titled = candidates.filter { $0.title == title }
        let distance = { (candidate: SCWindow) in hypot(candidate.frame.minX - expected.minX, candidate.frame.minY - expected.minY) }
        return (titled.isEmpty ? candidates : titled).min { distance($0) < distance($1) }
    }
}
