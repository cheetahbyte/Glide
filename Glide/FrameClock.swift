import AppKit
import QuartzCore

// Ticks once per refresh of the screen so animation steps land on frames instead of drifting against vsync.
final class FrameClock: NSObject {
    private let tick: @MainActor () -> Void
    private var stop: () -> Void = {}

    init(screen: NSScreen?, tick: @escaping @MainActor () -> Void) {
        self.tick = tick
        super.init()
        if #available(macOS 14.0, *), let screen {
            let link = screen.displayLink(target: self, selector: #selector(step))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            stop = { link.invalidate() }
        } else {
            let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            stop = { timer.invalidate() }
        }
    }

    @objc private func step() {
        tick()
    }

    func invalidate() {
        stop()
        stop = {}
    }
}
