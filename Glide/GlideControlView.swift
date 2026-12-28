import AppKit
import Combine
import SwiftUI

struct OverviewCard: Identifiable {
    let window: AXWindow
    let title: String
    let icon: NSImage
    let width: CGFloat
    let isPinned: Bool

    var id: AXWindow { window }
}

struct OverviewLane {
    let workspace: Int
    var cards: [OverviewCard]
    var scroll: CGFloat
}

final class OverviewModel: ObservableObject {
    struct Drag {
        let window: AXWindow
        let grab: CGSize
        var location: CGPoint
        var lane: Int
        var index: Int
    }

    struct Slot {
        let card: OverviewCard
        let x: CGFloat
        let width: CGFloat
        let isGap: Bool
    }

    static let horizontalMargin: CGFloat = 80
    static let verticalMargin: CGFloat = 56
    static let labelHeight: CGFloat = 40
    static let laneSpacing: CGFloat = 26
    static let cardSpacing: CGFloat = 18
    static let cardRadius: CGFloat = 10
    static let trackPadding: CGFloat = 14
    static let edgeZone: CGFloat = 90
    static let laneHeightRatio: CGFloat = 0.22
    static let reflow = Animation.spring(response: 0.32, dampingFraction: 0.86)

    @Published var lanes: [OverviewLane] = []
    @Published var activeWorkspace = 0
    @Published var canAddLane = false
    @Published var offsets: [CGFloat] = []
    @Published var verticalOffset: CGFloat = 0
    @Published var thumbnails: [AXWindow: NSImage] = [:]
    @Published var wallpaper: NSImage?
    @Published var presented = false
    @Published var drag: Drag?
    @Published var pressed: AXWindow?
    @Published var hovered: AXWindow?
    @Published var hoveredLane: Int?

    var size: CGSize = .zero
    var viewport: CGRect = .zero
    var gap: CGFloat = 0
    var onMove: (AXWindow, Int, Int) -> Void = { _, _, _ in }
    var onFocus: (AXWindow) -> Void = { _ in }
    var onSwitch: (Int) -> Void = { _ in }
    var onDismiss: () -> Void = {}

    private var autoScrollTimer: Timer?

    // MARK: Geometry

    // While dragging, an extra lane at the bottom takes windows to an empty workspace.
    var newLane: Int? { drag != nil && canAddLane ? lanes.count : nil }

    var laneCount: Int { lanes.count + (newLane == nil ? 0 : 1) }

    var cardHeight: CGFloat { max(40, (size.height * Self.laneHeightRatio).rounded()) }

    private var pitch: CGFloat { Self.labelHeight + cardHeight + Self.laneSpacing }

    private var contentHeight: CGFloat { CGFloat(laneCount) * pitch - Self.laneSpacing }

    private var maxVerticalOffset: CGFloat { max(0, contentHeight + Self.verticalMargin * 2 - size.height) }

    // Lanes are centred while they fit; once they overflow, they start at the top and scroll vertically.
    private var contentTop: CGFloat {
        maxVerticalOffset > 0 ? Self.verticalMargin - min(verticalOffset, maxVerticalOffset) : (size.height - contentHeight) / 2
    }

    private var scale: CGFloat { cardHeight / max(viewport.height, 1) }

    func laneRect(_ lane: Int) -> CGRect {
        let y = contentTop + CGFloat(lane) * pitch + Self.labelHeight
        return CGRect(x: Self.horizontalMargin, y: y, width: size.width - Self.horizontalMargin * 2, height: cardHeight)
    }

    func trackRect(_ lane: Int) -> CGRect {
        laneRect(lane).insetBy(dx: -Self.trackPadding, dy: -Self.trackPadding)
    }

    var trackRadius: CGFloat { Self.cardRadius + Self.trackPadding }

    func cardWidth(_ card: OverviewCard) -> CGFloat {
        max(card.width * scale, cardHeight * 0.35)
    }

    func slots(_ lane: Int) -> [Slot] {
        guard lane < laneCount else { return [] }
        var entries = lanes.indices.contains(lane) ? lanes[lane].cards.map { ($0, false) } : []
        if let drag, let dragged = card(drag.window) {
            entries.removeAll { $0.0.window == drag.window }
            if drag.lane == lane { entries.insert((dragged, true), at: min(drag.index, entries.count)) }
        }
        var x: CGFloat = 0
        return entries.map { card, isGap in
            let width = cardWidth(card)
            defer { x += width + Self.cardSpacing }
            return Slot(card: card, x: x, width: width, isGap: isGap)
        }
    }

    func card(_ window: AXWindow) -> OverviewCard? {
        for lane in lanes {
            if let card = lane.cards.first(where: { $0.window == window }) { return card }
        }
        return nil
    }

    func laneIndex(of window: AXWindow) -> Int? {
        lanes.firstIndex { $0.cards.contains { $0.window == window } }
    }

    func frame(of window: AXWindow) -> CGRect {
        if let drag, drag.window == window, let card = card(window) {
            return CGRect(x: drag.location.x - drag.grab.width, y: drag.location.y - drag.grab.height,
                          width: cardWidth(card), height: cardHeight)
        }
        guard let lane = laneIndex(of: window),
              let slot = slots(lane).first(where: { $0.card.window == window && !$0.isGap }) else { return .zero }
        let rect = laneRect(lane)
        return CGRect(x: rect.minX + slot.x - offset(lane), y: rect.minY, width: slot.width, height: rect.height)
    }

    func gapFrame(_ lane: Int) -> CGRect? {
        guard let slot = slots(lane).first(where: \.isGap) else { return nil }
        let rect = laneRect(lane)
        return CGRect(x: rect.minX + slot.x - offset(lane), y: rect.minY, width: slot.width, height: rect.height)
    }

    // Where the real window sits on screen, so opening and closing zoom between the desktop and the lane.
    func windowFrame(of window: AXWindow) -> CGRect? {
        guard thumbnails[window] != nil, let lane = lanes.first(where: { $0.workspace == activeWorkspace }) else { return nil }
        var left: CGFloat = 0
        for card in lane.cards {
            if card.window == window {
                return CGRect(x: viewport.minX + left - lane.scroll, y: viewport.minY, width: card.width, height: viewport.height)
            }
            left += card.width + gap
        }
        return nil
    }

    private func offset(_ lane: Int) -> CGFloat {
        offsets.indices.contains(lane) ? offsets[lane] : 0
    }

    private func maxOffset(_ lane: Int) -> CGFloat {
        guard let last = slots(lane).last else { return 0 }
        return max(0, last.x + last.width - laneRect(lane).width)
    }

    private func clamped(_ value: CGFloat, _ lane: Int) -> CGFloat {
        min(max(value, 0), maxOffset(lane))
    }

    // MARK: State

    func load(_ lanes: [OverviewLane], activeWorkspace: Int, canAddLane: Bool, resetOffsets: Bool) {
        let previous = Dictionary(zip(self.lanes.map(\.workspace), offsets), uniquingKeysWith: { first, _ in first })
        self.lanes = lanes
        self.activeWorkspace = activeWorkspace
        self.canAddLane = canAddLane
        offsets = lanes.indices.map { lane in
            guard !resetOffsets, let offset = previous[lanes[lane].workspace] else { return initialOffset(lane) }
            return clamped(offset, lane)
        }
        if resetOffsets, let active = lanes.firstIndex(where: { $0.workspace == activeWorkspace }) {
            let bottom = CGFloat(active + 1) * pitch - Self.laneSpacing + Self.verticalMargin * 2
            verticalOffset = min(max(0, bottom - size.height), maxVerticalOffset)
        } else {
            verticalOffset = min(verticalOffset, maxVerticalOffset)
        }
    }

    // Starts each lane at the window that is first in view on screen.
    private func initialOffset(_ lane: Int) -> CGFloat {
        var left: CGFloat = 0
        for slot in slots(lane) {
            if left + slot.card.width / 2 >= lanes[lane].scroll { return clamped(slot.x, lane) }
            left += slot.card.width + gap
        }
        return maxOffset(lane)
    }

    // Sideways scrolling moves the lane under the pointer; up and down scrolls through the lanes once they overflow.
    func scroll(dx: CGFloat, dy: CGFloat, at point: CGPoint) {
        guard presented else { return }
        if abs(dy) > abs(dx), maxVerticalOffset > 0 {
            verticalOffset = min(max(verticalOffset + dy, 0), maxVerticalOffset)
        } else if let lane = lanes.indices.first(where: { band($0).contains(point) }) {
            offsets[lane] = clamped(offsets[lane] + (abs(dx) >= abs(dy) ? dx : dy), lane)
        }
        retarget()
    }

    private func band(_ lane: Int) -> CGRect {
        let rect = laneRect(lane)
        return CGRect(x: 0, y: rect.minY - Self.labelHeight, width: size.width, height: rect.height + Self.labelHeight + Self.laneSpacing)
    }

    func hover(_ window: AXWindow, _ inside: Bool) {
        withAnimation(.easeOut(duration: 0.12)) {
            if inside { hovered = window } else if hovered == window { hovered = nil }
        }
    }

    func hoverLane(_ lane: Int, _ inside: Bool) {
        withAnimation(.easeOut(duration: 0.12)) {
            if inside { hoveredLane = lane } else if hoveredLane == lane { hoveredLane = nil }
        }
    }

    // MARK: Dragging

    func dragChanged(_ window: AXWindow, start: CGPoint, location: CGPoint) {
        guard presented else { return }
        guard drag != nil else {
            if pressed != window { withAnimation(.easeOut(duration: 0.1)) { pressed = window } }
            guard hypot(location.x - start.x, location.y - start.y) > 4,
                  let lane = laneIndex(of: window),
                  let index = lanes[lane].cards.firstIndex(where: { $0.window == window }) else { return }
            let frame = frame(of: window)
            withAnimation(Self.reflow) {
                drag = Drag(window: window, grab: CGSize(width: start.x - frame.minX, height: start.y - frame.minY),
                            location: location, lane: lane, index: index)
                pressed = nil
            }
            startAutoScroll()
            return
        }
        drag?.location = location
        retarget()
    }

    func dragEnded(_ window: AXWindow) {
        stopAutoScroll()
        if let drag {
            withAnimation(Self.reflow) {
                self.drag = nil
                onMove(drag.window, drag.lane, drag.index)
            }
        } else if pressed == window {
            pressed = nil
            onFocus(window)
        }
    }

    func cancelDrag() {
        stopAutoScroll()
        drag = nil
        pressed = nil
    }

    private func retarget() {
        guard let drag, let target = target(for: drag), target != (drag.lane, drag.index) else { return }
        withAnimation(Self.reflow) {
            self.drag?.lane = target.lane
            self.drag?.index = target.index
        }
    }

    private func target(for drag: Drag) -> (lane: Int, index: Int)? {
        guard let dragged = card(drag.window) else { return nil }
        let center = CGPoint(x: drag.location.x - drag.grab.width + cardWidth(dragged) / 2,
                             y: drag.location.y - drag.grab.height + cardHeight / 2)
        guard let lane = (0..<laneCount).min(by: { abs(laneRect($0).midY - center.y) < abs(laneRect($1).midY - center.y) })
        else { return nil }
        guard lanes.indices.contains(lane) else { return (lane, 0) }
        let x = center.x - laneRect(lane).minX + offset(lane)
        var left: CGFloat = 0
        var index = 0
        for card in lanes[lane].cards where card.window != drag.window {
            let width = cardWidth(card)
            if left + width / 2 < x { index += 1 }
            left += width + Self.cardSpacing
        }
        return (lane, index)
    }

    private func startAutoScroll() {
        stopAutoScroll()
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoScroll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoScrollTimer = timer
    }

    private func stopAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
    }

    // Holding a dragged window near a lane's edge scrolls that lane, faster the closer it gets.
    private func autoScroll() {
        guard let drag else { return stopAutoScroll() }
        let y = drag.location.y
        var lift: CGFloat = 0
        if y < Self.edgeZone {
            lift = -min(1, (Self.edgeZone - y) / Self.edgeZone)
        } else if y > size.height - Self.edgeZone {
            lift = min(1, (y - size.height + Self.edgeZone) / Self.edgeZone)
        }
        if lift != 0, maxVerticalOffset > 0 {
            let next = min(max(verticalOffset + lift * lift.magnitude * 12, 0), maxVerticalOffset)
            if next != verticalOffset {
                verticalOffset = next
                retarget()
            }
        }
        guard offsets.indices.contains(drag.lane) else { return }
        let rect = laneRect(drag.lane)
        let x = drag.location.x
        var push: CGFloat = 0
        if x < rect.minX + Self.edgeZone {
            push = -min(1, (rect.minX + Self.edgeZone - x) / Self.edgeZone)
        } else if x > rect.maxX - Self.edgeZone {
            push = min(1, (x - rect.maxX + Self.edgeZone) / Self.edgeZone)
        }
        guard push != 0 else { return }
        let next = clamped(offsets[drag.lane] + push * push.magnitude * 12, drag.lane)
        guard next != offsets[drag.lane] else { return }
        offsets[drag.lane] = next
        retarget()
    }
}

// Only the part of a card inside its lane takes clicks, so cards never cover their neighbours.
struct CardHitShape: Shape {
    var clip: CGRect

    func path(in rect: CGRect) -> Path {
        let visible = rect.intersection(clip)
        return visible.isNull ? Path() : Path(roundedRect: visible, cornerRadius: OverviewModel.cardRadius, style: .continuous)
    }
}

struct LaneClip: Shape {
    var rect: CGRect
    var radius: CGFloat

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat>> {
        get { AnimatablePair(AnimatablePair(rect.minX, rect.minY), AnimatablePair(AnimatablePair(rect.width, rect.height), radius)) }
        set {
            rect = CGRect(x: newValue.first.first, y: newValue.first.second,
                          width: newValue.second.first.first, height: newValue.second.first.second)
            radius = newValue.second.second
        }
    }

    func path(in _: CGRect) -> Path {
        Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
    }
}

struct OverviewView: View {
    @ObservedObject var model: OverviewModel

    private static let space = "overview"
    private var open: Animation { .spring(response: 0.42, dampingFraction: 0.86) }
    private var close: Animation { .spring(response: 0.3, dampingFraction: 0.95) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            backdrop
            ForEach(Array(model.lanes.enumerated()), id: \.element.workspace) { index, _ in
                lane(index)
                    .transition(.opacity)
            }
            if let newLane = model.newLane {
                newLaneZone(newLane)
                    .transition(.opacity)
            }
            ForEach(model.lanes.flatMap(\.cards)) { card in
                cardView(card)
            }
        }
        .frame(width: model.size.width, height: model.size.height, alignment: .topLeading)
        .coordinateSpace(name: Self.space)
    }

    private var backdrop: some View {
        ZStack {
            if let wallpaper = model.wallpaper {
                Image(nsImage: wallpaper)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(colors: [Color(white: 0.16), Color(white: 0.06)], startPoint: .top, endPoint: .bottom)
            }
            Color.black.opacity(0.5)
        }
        .frame(width: model.size.width, height: model.size.height)
        .clipped()
        .opacity(model.presented ? 1 : 0)
        .animation(.easeOut(duration: model.presented ? 0.3 : 0.24), value: model.presented)
        .contentShape(Rectangle())
        .onTapGesture { model.onDismiss() }
    }

    private func entrance(_ lane: Int) -> Animation {
        model.presented ? open.delay(0.03 + Double(lane) * 0.035) : close
    }

    private func lane(_ index: Int) -> some View {
        let track = model.trackRect(index)
        let isActive = model.lanes[index].workspace == model.activeWorkspace
        let isHovered = model.hoveredLane == index
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: model.trackRadius, style: .continuous)
                .fill(Color.white.opacity(isActive ? 0.1 : isHovered ? 0.075 : 0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: model.trackRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(isActive ? 0.14 : 0.06))
                )
                .frame(width: track.width, height: track.height)
                .offset(y: OverviewModel.labelHeight - OverviewModel.trackPadding)
                .contentShape(RoundedRectangle(cornerRadius: model.trackRadius, style: .continuous))
                .onTapGesture { model.onSwitch(model.lanes[index].workspace) }
                .onHover { model.hoverLane(index, $0) }

            HStack(spacing: 7) {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .opacity(isActive ? 1 : 0)
                Text("Workspace \(model.lanes[index].workspace + 1)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(isActive ? 0.95 : 0.6))
            }
            .padding(.leading, 6)
            .frame(height: OverviewModel.labelHeight - OverviewModel.trackPadding - 4, alignment: .center)

            if model.lanes[index].cards.allSatisfy({ $0.window == model.drag?.window }) && model.gapFrame(index) == nil {
                emptyPlaceholder
                    .frame(width: model.cardHeight * 1.4, height: model.cardHeight)
                    .offset(x: OverviewModel.trackPadding, y: OverviewModel.labelHeight)
                    .transition(.opacity)
            }

            if let gap = model.gapFrame(index) {
                RoundedRectangle(cornerRadius: OverviewModel.cardRadius, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: OverviewModel.cardRadius, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    )
                    .frame(width: gap.width, height: gap.height)
                    .offset(x: gap.minX - track.minX, y: gap.minY - track.minY + OverviewModel.labelHeight - OverviewModel.trackPadding)
                    .clipShape(LaneClip(rect: CGRect(x: 0, y: OverviewModel.labelHeight - OverviewModel.trackPadding,
                                                     width: track.width, height: track.height), radius: model.trackRadius))
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: track.width, height: track.height + OverviewModel.labelHeight - OverviewModel.trackPadding, alignment: .topLeading)
        .offset(x: track.minX, y: track.minY - OverviewModel.labelHeight + OverviewModel.trackPadding)
        .opacity(model.presented ? 1 : 0)
        .offset(y: model.presented ? 0 : 14)
        .animation(entrance(index), value: model.presented)
    }

    private func newLaneZone(_ index: Int) -> some View {
        let track = model.trackRect(index)
        let isTarget = model.drag?.lane == index
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: model.trackRadius, style: .continuous)
                .fill(Color.white.opacity(isTarget ? 0.08 : 0.03))
                .overlay(
                    RoundedRectangle(cornerRadius: model.trackRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(isTarget ? 0.4 : 0.18), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                )
                .frame(width: track.width, height: track.height)
                .offset(y: OverviewModel.labelHeight - OverviewModel.trackPadding)
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                Text("New workspace")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(Color.white.opacity(isTarget ? 0.95 : 0.6))
            .padding(.leading, 6)
            .frame(height: OverviewModel.labelHeight - OverviewModel.trackPadding - 4, alignment: .center)

            if let gap = model.gapFrame(index) {
                RoundedRectangle(cornerRadius: OverviewModel.cardRadius, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: OverviewModel.cardRadius, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    )
                    .frame(width: gap.width, height: gap.height)
                    .offset(x: gap.minX - track.minX, y: gap.minY - track.minY + OverviewModel.labelHeight - OverviewModel.trackPadding)
                    .transition(.opacity)
            }
        }
        .frame(width: track.width, height: track.height + OverviewModel.labelHeight - OverviewModel.trackPadding, alignment: .topLeading)
        .offset(x: track.minX, y: track.minY - OverviewModel.labelHeight + OverviewModel.trackPadding)
        .allowsHitTesting(false)
    }

    private var emptyPlaceholder: some View {
        RoundedRectangle(cornerRadius: OverviewModel.cardRadius, style: .continuous)
            .strokeBorder(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            .overlay(
                Text("No windows")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.4))
            )
            .allowsHitTesting(false)
    }

    private func cardView(_ card: OverviewCard) -> some View {
        let window = card.window
        let lane = model.laneIndex(of: window) ?? 0
        let isDragging = model.drag?.window == window
        let zoomFrame = model.windowFrame(of: window)
        let shown = model.presented || zoomFrame != nil
        let frame = model.presented ? model.frame(of: window) : (zoomFrame ?? model.frame(of: window))
        let clip: CGRect = isDragging
            ? CGRect(x: -2000, y: -2000, width: 8000, height: 8000)
            : model.presented || zoomFrame == nil ? model.trackRect(lane) : CGRect(origin: .zero, size: model.size)
        let localClip = clip.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let clipRadius = isDragging || !(model.presented || zoomFrame == nil) ? 0 : model.trackRadius

        return CardFace(
            card: card,
            thumbnail: model.thumbnails[window],
            height: frame.height,
            isHovered: model.hovered == window && model.drag == nil,
            isDragging: isDragging,
            chrome: model.presented ? 1 : 0
        )
        .frame(width: frame.width, height: frame.height)
        .scaleEffect(isDragging ? 1.04 : model.pressed == window ? 0.97 : 1)
        .clipShape(LaneClip(rect: localClip, radius: clipRadius))
        .contentShape(CardHitShape(clip: localClip))
        .onHover { model.hover(window, $0) }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
                .onChanged { model.dragChanged(window, start: $0.startLocation, location: $0.location) }
                .onEnded { _ in model.dragEnded(window) }
        )
        .position(x: frame.midX, y: frame.midY)
        .opacity(shown ? 1 : 0)
        .offset(y: shown || model.presented ? 0 : 14)
        .animation(zoomFrame != nil ? (model.presented ? open : close) : entrance(lane), value: model.presented)
        .zIndex(isDragging ? 10 : 1)
    }
}

private struct CardFace: View {
    let card: OverviewCard
    let thumbnail: NSImage?
    let height: CGFloat
    let isHovered: Bool
    let isDragging: Bool
    let chrome: CGFloat

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: OverviewModel.cardRadius, style: .continuous)
    }

    var body: some View {
        let badge = min(30, max(18, height * 0.13))
        ZStack {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                shape.fill(Color(white: 0.17))
                Image(nsImage: card.icon)
                    .resizable()
                    .frame(width: min(56, height * 0.32), height: min(56, height * 0.32))
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.1)))
        .overlay(alignment: .topTrailing) {
            if card.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .rotationEffect(.degrees(45))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.black.opacity(0.62)))
                    .padding(6)
                    .opacity(chrome)
                    .help("Pinned by the app order in Settings")
            }
        }
        .overlay(
            shape.inset(by: -3.5)
                .strokeBorder(Color.accentColor, lineWidth: 3)
                .opacity(isHovered ? 1 : 0)
        )
        .shadow(color: .black.opacity(isDragging ? 0.38 : 0.26), radius: isDragging ? 22 : 8, y: isDragging ? 14 : 5)
        .shadow(color: .black.opacity(0.16), radius: 1.5, y: 1)
        .overlay(alignment: .bottom) {
            VStack(spacing: 6) {
                Text(card.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.black.opacity(0.72)))
                    .opacity(isHovered || isDragging ? 1 : 0)
                    .offset(y: isHovered || isDragging ? 0 : 4)
                if thumbnail != nil {
                    Image(nsImage: card.icon)
                        .resizable()
                        .frame(width: badge, height: badge)
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                }
            }
            .padding(.horizontal, 8)
            .offset(y: thumbnail != nil ? badge * 0.35 : -10)
            .opacity(chrome)
        }
    }
}
