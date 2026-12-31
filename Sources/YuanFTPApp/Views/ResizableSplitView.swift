import SwiftUI
import AppKit

enum SplitAxis {
    case horizontal
    case vertical
}

/// Deterministic plain AppKit split container (`NSView`, NOT `NSSplitView`) owning 3 explicit
/// subviews (`leadingContainer`, `trailingContainer`, `dividerLineView`) and laying out frames
/// directly in `layout()`. Immune to `NSSplitView.arrangedSubviews` promotion bugs, guarantees
/// non-zero pane frames on first layout, and moves the 1pt divider at 120Hz in lockstep.
struct ResizableSplitView<Leading: View, Trailing: View>: View {
    let axis: SplitAxis
    let initialRatio: CGFloat
    let minLeading: CGFloat
    let minTrailing: CGFloat
    let fixedTrailingSize: CGFloat?
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    init(
        axis: SplitAxis,
        initialRatio: CGFloat = 0.5,
        minLeading: CGFloat = 120,
        minTrailing: CGFloat = 120,
        fixedTrailingSize: CGFloat? = nil,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.axis = axis
        self.initialRatio = initialRatio
        self.minLeading = minLeading
        self.minTrailing = minTrailing
        self.fixedTrailingSize = fixedTrailingSize
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        PlainSplitViewRepresentable(
            axis: axis,
            initialRatio: initialRatio,
            minLeading: minLeading,
            minTrailing: minTrailing,
            fixedTrailingSize: fixedTrailingSize,
            leading: leading(),
            trailing: trailing()
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static func computeLeadingSize(available: CGFloat, ratio: CGFloat, minLeading: CGFloat, minTrailing: CGFloat) -> CGFloat {
        guard available > 0 else { return 0 }
        let proposed = available * ratio
        if available <= minLeading + minTrailing {
            return available * (minLeading / max(1, minLeading + minTrailing))
        }
        return min(max(proposed, minLeading), available - minTrailing)
    }
}

/// Opaque hardware-clipped pane container observed by `PaneWidthTierReader` so responsive
/// layouts always read the TRUE allocated pane width instead of SwiftUI `HStack` intrinsic width.
final class PaneClipContainerView: NSView {
    weak var hostedView: NSView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureAppearance()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureAppearance()
    }

    private func configureAppearance() {
        wantsLayer = true
        clipsToBounds = true
        postsFrameChangedNotifications = true
        layer?.masksToBounds = true
        refreshBackgroundColor()
    }

    override func layout() {
        super.layout()
        if let hostedView, hostedView.frame != bounds {
            hostedView.frame = bounds
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackgroundColor()
    }

    private func refreshBackgroundColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }

    override var isFlipped: Bool { true }
}

private final class DividerHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        refreshColor()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        refreshColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColor()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func refreshColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

final class PlainSplitContainerNSView: NSView {
    var axis: SplitAxis = .horizontal
    var initialRatio: CGFloat = 0.5
    var minLeading: CGFloat = 120
    var minTrailing: CGFloat = 120
    var fixedTrailingSize: CGFloat? = nil
    var storedRatio: CGFloat = 0.5
    var hasUserDragged = false
    let dividerThickness: CGFloat = 1.0

    let leadingContainer = PaneClipContainerView()
    let trailingContainer = PaneClipContainerView()
    private let dividerLineView = DividerHairlineView()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupContainer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupContainer()
    }

    private func setupContainer() {
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true
        leadingContainer.autoresizingMask = []
        trailingContainer.autoresizingMask = []
        dividerLineView.autoresizingMask = []
        addSubview(leadingContainer)
        addSubview(trailingContainer)
        addSubview(dividerLineView)
    }

    override func layout() {
        super.layout()
        applySplitLayout()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        applySplitLayout()
    }

    func applySplitLayout() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let nextLeadingFrame: NSRect
        let nextDividerFrame: NSRect
        let nextTrailingFrame: NSRect
        if axis == .horizontal {
            let available = max(0, w - dividerThickness)
            let l: CGFloat
            if let fixedTrailingSize {
                let t = min(available, max(0, fixedTrailingSize))
                l = floor(max(0, available - t))
            } else {
                l = floor(ResizableSplitView<EmptyView, EmptyView>.computeLeadingSize(
                    available: available,
                    ratio: storedRatio,
                    minLeading: minLeading,
                    minTrailing: minTrailing
                ))
            }
            let t = max(0, available - l)
            nextLeadingFrame = NSRect(x: 0, y: 0, width: l, height: h)
            nextDividerFrame = NSRect(x: l, y: 0, width: dividerThickness, height: h)
            nextTrailingFrame = NSRect(x: l + dividerThickness, y: 0, width: t, height: h)
        } else {
            let available = max(0, h - dividerThickness)
            let l: CGFloat
            if let fixedTrailingSize {
                let t = min(available, max(0, fixedTrailingSize))
                l = floor(max(0, available - t))
            } else {
                l = floor(ResizableSplitView<EmptyView, EmptyView>.computeLeadingSize(
                    available: available,
                    ratio: storedRatio,
                    minLeading: minLeading,
                    minTrailing: minTrailing
                ))
            }
            let t = max(0, available - l)
            nextLeadingFrame = NSRect(x: 0, y: 0, width: w, height: l)
            nextDividerFrame = NSRect(x: 0, y: l, width: w, height: dividerThickness)
            nextTrailingFrame = NSRect(x: 0, y: l + dividerThickness, width: w, height: t)
        }

        let framesChanged =
            leadingContainer.frame != nextLeadingFrame ||
            dividerLineView.frame != nextDividerFrame ||
            trailingContainer.frame != nextTrailingFrame
        if framesChanged {
            leadingContainer.frame = nextLeadingFrame
            dividerLineView.frame = nextDividerFrame
            trailingContainer.frame = nextTrailingFrame
        }

        if let lh = leadingContainer.hostedView, lh.frame != leadingContainer.bounds {
            lh.frame = leadingContainer.bounds
        }
        if let th = trailingContainer.hostedView, th.frame != trailingContainer.bounds {
            th.frame = trailingContainer.bounds
        }
        if framesChanged {
            window?.invalidateCursorRects(for: self)
        }
    }

    private func dividerGrabRect(padding: CGFloat = 4.5) -> NSRect? {
        guard fixedTrailingSize == nil else { return nil }
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let df = dividerLineView.frame
        if axis == .horizontal {
            return NSRect(x: df.minX - padding, y: 0, width: dividerThickness + padding * 2, height: bounds.height)
        } else {
            return NSRect(x: 0, y: df.minY - padding, width: bounds.width, height: dividerThickness + padding * 2)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let grabRect = dividerGrabRect() {
            addCursorRect(grabRect, cursor: axis == .horizontal ? .resizeLeftRight : .resizeUpDown)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let grabRect = dividerGrabRect(), grabRect.contains(local) {
            return self
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let grabRect = dividerGrabRect(), grabRect.contains(local) else {
            super.mouseDown(with: event)
            return
        }
        PersistentTooltipController.shared.dismissForInteraction()
        if event.clickCount == 2 {
            hasUserDragged = false
            storedRatio = initialRatio
            applySplitLayout()
            return
        }
        let dividerOrigin = axis == .horizontal ? dividerLineView.frame.minX : dividerLineView.frame.minY
        let offset = (axis == .horizontal ? local.x : local.y) - dividerOrigin
        window?.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration, mode: .eventTracking) { [weak self] ev, stop in
            guard let self, let ev else {
                stop.pointee = true
                return
            }
            if ev.type == .leftMouseUp {
                stop.pointee = true
                return
            }
            let pt = self.convert(ev.locationInWindow, from: nil)
            let total = self.axis == .horizontal ? self.bounds.width : self.bounds.height
            let available = max(0, total - self.dividerThickness)
            guard available > 1 else { return }
            let minPos: CGFloat
            let maxPos: CGFloat
            if available <= self.minLeading + self.minTrailing {
                let ratio = self.minLeading / max(1, self.minLeading + self.minTrailing)
                minPos = floor(available * ratio)
                maxPos = ceil(available * ratio)
            } else {
                minPos = self.minLeading
                maxPos = available - self.minTrailing
            }
            let proposed = (self.axis == .horizontal ? pt.x : pt.y) - offset
            let clamped = floor(min(max(proposed, minPos), maxPos))
            self.hasUserDragged = true
            self.storedRatio = max(0.05, min(0.95, clamped / available))
            self.applySplitLayout()
        }
    }
}

private struct PlainSplitViewRepresentable<Leading: View, Trailing: View>: NSViewRepresentable {
    let axis: SplitAxis
    let initialRatio: CGFloat
    let minLeading: CGFloat
    let minTrailing: CGFloat
    let fixedTrailingSize: CGFloat?
    let leading: Leading
    let trailing: Trailing

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PlainSplitContainerNSView {
        let container = PlainSplitContainerNSView()
        container.axis = axis
        container.initialRatio = initialRatio
        container.storedRatio = initialRatio
        container.minLeading = minLeading
        container.minTrailing = minTrailing
        container.fixedTrailingSize = fixedTrailingSize

        let leadingHost = NSHostingView(rootView: leading)
        leadingHost.sizingOptions = []
        leadingHost.autoresizingMask = [.width, .height]
        container.leadingContainer.addSubview(leadingHost)
        container.leadingContainer.hostedView = leadingHost

        let trailingHost = NSHostingView(rootView: trailing)
        trailingHost.sizingOptions = []
        trailingHost.autoresizingMask = [.width, .height]
        container.trailingContainer.addSubview(trailingHost)
        container.trailingContainer.hostedView = trailingHost

        context.coordinator.leadingHost = leadingHost
        context.coordinator.trailingHost = trailingHost

        return container
    }

    func updateNSView(_ nsView: PlainSplitContainerNSView, context: Context) {
        let oldAxis = nsView.axis
        let oldInitialRatio = nsView.initialRatio
        nsView.axis = axis
        nsView.minLeading = minLeading
        nsView.minTrailing = minTrailing
        nsView.fixedTrailingSize = fixedTrailingSize
        nsView.initialRatio = initialRatio

        if oldAxis != axis {
            nsView.hasUserDragged = false
            nsView.storedRatio = initialRatio
        } else if abs(oldInitialRatio - initialRatio) > 0.001 && !nsView.hasUserDragged {
            nsView.storedRatio = initialRatio
        }

        context.coordinator.leadingHost?.rootView = leading
        context.coordinator.trailingHost?.rootView = trailing
        nsView.applySplitLayout()
    }

    final class Coordinator {
        weak var leadingHost: NSHostingView<Leading>?
        weak var trailingHost: NSHostingView<Trailing>?
    }
}
