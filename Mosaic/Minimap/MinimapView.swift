import AppKit

/// A canvas overlay that owns its cursor even while the global hover monitor
/// consumes `mouseMoved` (to stop hover leaking to a terminal beneath it). When
/// the monitor consumes the event, AppKit's `cursorUpdate` is suppressed, so the
/// monitor asks the topmost conforming view for the cursor and sets it directly.
@MainActor protocol HoverCursorProviding: AnyObject {
    /// Cursor for `localPoint` (in this view's own coordinates), or nil for the
    /// system default.
    func hoverCursor(at localPoint: NSPoint) -> NSCursor?
}

/// A fixed overlay that renders a bird's-eye view of the entire canvas,
/// updated synchronously whenever the canvas state changes.
/// The top-left corner is a drag handle for resizing.
final class MinimapView: FlippedView, HoverCursorProviding {

    var onPanToWorld: ((CGPoint) -> Void)?
    var onResized: (() -> Void)?
    weak var canvasView: CanvasView?

    // Resize handle in the top-left corner
    private static let handleSize: CGFloat = 12
    private var resizeDragStart: NSPoint?
    private var sizeAtDragStart: CGSize?

    private var snapshot: NSImage?
    private var renderPending = false
    private var lastRenderTime: CFTimeInterval = 0
    private static let renderInterval: CFTimeInterval = 1.0 / 30.0

    // Updated by update(), consumed by renderSnapshot()
    private var terminalWindows: [TerminalWindowView] = []
    private var annotationViews: [AnnotationView] = []
    private var currentViewport = Viewport()
    private var focusedWindowID: UUID?
    private var flashingWindows: [UUID: NSColor] = [:]

    // Computed during render; used for click-to-pan
    private var worldExtent = CGRect(x: -200, y: -200, width: 2000, height: 1600)
    private var renderScale: CGFloat = 1
    private var renderOffset = CGPoint.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 1).cgColor
        layer?.cornerRadius = 6
        layer?.borderColor = NSColor(white: 0.3, alpha: 1).cgColor
        layer?.borderWidth = 1
    }

    // MARK: - Status dots (ADR 007)

    /// What kind of status dot `ActivityState` maps to, independent of color — a pure,
    /// testable classification. `renderSnapshot()` maps this to an actual `NSColor`
    /// (busy needs the terminal's theme foreground, which this type doesn't know).
    enum StatusDotKind: Equatable {
        case none
        case busy
        case waiting
        case error
    }

    /// Pure state→dot-kind mapping (ADR 007's fixed semantic palette): `quiet` draws
    /// nothing, `busy` dims, `needsAttention` is waiting (amber) unless it carries a
    /// nonzero exit code, which promotes it to error (red).
    nonisolated static func statusDotKind(for state: ActivityState) -> StatusDotKind {
        switch state {
        case .quiet:
            return .none
        case .busy:
            return .busy
        case .needsAttention(let exitCode):
            if let exitCode, exitCode != 0 {
                return .error
            }
            return .waiting
        }
    }

    /// Pure color + size spec for a rect's status dot, or `nil` to draw nothing —
    /// `renderSnapshot()` just turns this into a flat `NSBezierPath` fill. A **uniform**
    /// 4pt on every rect (matches the uniform close dot); `busy` is decorative dimming
    /// and drops out on rects too small to seat the dot, while the load-bearing
    /// waiting/error dot always draws.
    nonisolated static let statusDotDiameter: CGFloat = 4
    nonisolated static func statusDotSpec(for state: ActivityState, rectSize: CGSize,
                                          foreground: NSColor) -> (color: NSColor, diameter: CGFloat)? {
        let d = statusDotDiameter
        switch statusDotKind(for: state) {
        case .none:
            return nil
        case .busy:
            return nil   // busy is not surfaced anywhere — only attention (amber/red) shows
        case .waiting:
            return (.systemOrange, d)
        case .error:
            return (.systemRed, d)
        }
    }

    /// Flash a terminal's minimap representation briefly.
    /// Bypasses the render throttle so the flash is visible immediately.
    func flashTerminal(id: UUID, color: NSColor = .systemGreen) {
        flashingWindows[id] = color
        renderSnapshot()
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self else { return }
            self.flashingWindows.removeValue(forKey: id)
            self.renderSnapshot()
            self.needsDisplay = true
        }
    }

    // MARK: - Update

    func update(viewport: Viewport, windows: [TerminalWindowView], annotations: [AnnotationView] = [],
                focusedWindow: TerminalWindowView? = nil) {
        currentViewport = viewport
        terminalWindows = windows
        annotationViews = annotations
        focusedWindowID = focusedWindow?.id
        guard !renderPending else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - lastRenderTime
        if elapsed < Self.renderInterval {
            // Schedule a trailing render so the final state is always drawn.
            renderPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (Self.renderInterval - elapsed)) { [weak self] in
                guard let self else { return }
                self.lastRenderTime = CACurrentMediaTime()
                self.renderSnapshot()
                self.needsDisplay = true
                self.renderPending = false
            }
            return
        }
        lastRenderTime = now
        renderPending = true
        DispatchQueue.main.async { [weak self] in
            self?.renderSnapshot()
            self?.needsDisplay = true
            self?.renderPending = false
        }
    }

    // MARK: - Rendering

    private func renderSnapshot() {
        let windows = terminalWindows
        let viewport = currentViewport

        // Compute world extent from all content (with margin)
        let allFrames = windows.map(\.frame) + annotationViews.map(\.frame)
        if !allFrames.isEmpty {
            let union = allFrames.dropFirst().reduce(allFrames[0]) { $0.union($1) }
            worldExtent = union.insetBy(dx: -120, dy: -80)
        }

        let scale = min(bounds.width / worldExtent.width,
                        bounds.height / worldExtent.height)
        renderScale = scale

        let scaledSize = CGSize(width: worldExtent.width * scale,
                                height: worldExtent.height * scale)
        let offsetX = (bounds.width  - scaledSize.width)  / 2
        let offsetY = (bounds.height - scaledSize.height) / 2
        renderOffset = CGPoint(x: offsetX, y: offsetY)

        // Annotations are captured as images; terminals are drawn as simple boxes to
        // avoid GPU contention with SwiftTerm's Metal renderer.
        let annotations = annotationImage(scale: scale, offset: renderOffset)
        let focusedID = focusedWindowID
        let flashing = flashingWindows
        let windowFrames = windows.map { (
            frame: $0.frame,
            title: $0.currentTitle,
            isActive: $0.id == focusedID,
            flashColor: flashing[$0.id],
            bgColor: $0.theme.terminalBackground,
            fgColor: $0.theme.terminalForeground,
            activityState: $0.activityState
        ) }

        // Compose the minimap image using simple shapes — no layer.render() calls
        // so we don't interfere with SwiftTerm's Metal rendering pipeline.
        let canvasRef = canvasView
        let we = worldExtent
        let out = NSImage(size: bounds.size, flipped: true) { _ in
            // Background
            NSColor(white: 0.08, alpha: 1).setFill()
            NSRect(origin: .zero, size: self.bounds.size).fill()

            annotations?.draw(in: NSRect(origin: .zero, size: self.bounds.size), from: .zero,
                              operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)

            // Terminal windows — themed body color with a small close dot, no title bar strip
            for wf in windowFrames {
                let frame = wf.frame
                let dest = NSRect(
                    x: (frame.minX - we.minX) * scale + offsetX,
                    y: (frame.minY - we.minY) * scale + offsetY,
                    width:  max(frame.width  * scale, 4),
                    height: max(frame.height * scale, 4)
                )
                // Body — use the terminal's actual theme background
                wf.bgColor.setFill()
                let bodyPath = NSBezierPath(roundedRect: dest, xRadius: 2, yRadius: 2)
                bodyPath.fill()

                // Traffic-light cluster, top-left, in a horizontal row sharing one
                // vertical center: the red close dot, then the attention status dot to
                // its right at the same size (a triangle for a nonzero-exit error, a
                // circle otherwise — matching the title-bar shape channel).
                let dotD: CGFloat = 4
                let dotY = (dest.minY + dotD * 0.8).rounded()   // pixel-snap so both dots align
                let closeX = (dest.minX + dotD * 0.8).rounded()
                NSColor(red: 0.9, green: 0.3, blue: 0.3, alpha: 0.9).setFill()
                NSBezierPath(ovalIn: NSRect(x: closeX, y: dotY, width: dotD, height: dotD)).fill()

                if let spec = Self.statusDotSpec(for: wf.activityState, rectSize: dest.size,
                                                 foreground: wf.fgColor) {
                    let r = NSRect(x: closeX + dotD + dotD * 0.5,
                                   y: dotY + (dotD - spec.diameter) / 2,   // center on the close dot's line
                                   width: spec.diameter, height: spec.diameter)
                    spec.color.setFill()
                    if case .needsAttention(let code?) = wf.activityState, code != 0 {
                        let tri = NSBezierPath()               // apex at top (flipped view: minY)
                        tri.move(to: NSPoint(x: r.midX, y: r.minY))
                        tri.line(to: NSPoint(x: r.maxX, y: r.maxY))
                        tri.line(to: NSPoint(x: r.minX, y: r.maxY))
                        tri.close()
                        tri.fill()
                    } else {
                        NSBezierPath(ovalIn: r).fill()
                    }
                }
                // Border — flash color when flashing, bright for focused, subtle otherwise
                if let flash = wf.flashColor {
                    bodyPath.lineWidth = 2.0
                    flash.setStroke()
                } else if wf.isActive {
                    bodyPath.lineWidth = 0.5
                    let dark = wf.bgColor.isPerceivedDark
                    NSColor(white: dark ? 1.0 : 0.0, alpha: 0.9).setStroke()
                } else {
                    bodyPath.lineWidth = 0.5
                    wf.fgColor.withAlphaComponent(0.2).setStroke()
                }
                bodyPath.stroke()
            }

            // Viewport indicator
            if let cv = canvasRef {
                let vis = viewport.visibleWorldRect(screenSize: cv.bounds.size)
                let vp = NSRect(
                    x: (vis.minX - we.minX) * scale + offsetX,
                    y: (vis.minY - we.minY) * scale + offsetY,
                    width:  vis.width  * scale,
                    height: vis.height * scale
                )
                NSColor(white: 1, alpha: 0.12).setFill()
                vp.fill()
                NSColor(white: 1, alpha: 0.7).setStroke()
                let border = NSBezierPath(rect: vp)
                border.lineWidth = 1.5
                border.stroke()
            }
            return true
        }
        snapshot = out
    }

    /// Everything the composed annotation image depends on.
    private struct AnnotationLayout: Equatable {
        let pictures: [ObjectIdentifier]
        let frames: [CGRect]
        let extent: CGRect
        let size: CGSize
        let backing: CGFloat
    }
    /// Holds the pictures so their identities in `layout` can't be reused by new ones.
    private var annotationCache: (layout: AnnotationLayout, pictures: [NSBitmapImageRep], image: NSImage)?

    /// Every annotation composed at minimap size. A pan changes none of its inputs, so
    /// it reuses the last image rather than resampling hundreds of pictures per frame.
    private func annotationImage(scale: CGFloat, offset: CGPoint) -> NSImage? {
        let backing = window?.backingScaleFactor ?? 2
        let captureScale = Self.captureScale(for: scale * backing)
        let captured = annotationViews.compactMap { av in
            av.minimapPicture(scale: captureScale).map { (picture: $0, frame: av.frame) }
        }
        guard !captured.isEmpty else { return nil }

        let layout = AnnotationLayout(pictures: captured.map { ObjectIdentifier($0.picture) }, frames: captured.map(\.frame),
                                      extent: worldExtent, size: bounds.size, backing: backing)
        if let annotationCache, annotationCache.layout == layout { return annotationCache.image }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(Int(bounds.width * backing), 1), pixelsHigh: max(Int(bounds.height * backing), 1),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = bounds.size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        for (picture, frame) in captured {
            let height = max(frame.height * scale, 2)
            // The bitmap's origin is bottom-left; world Y grows downward.
            let dest = NSRect(x: (frame.minX - worldExtent.minX) * scale + offset.x,
                              y: bounds.height - (frame.minY - worldExtent.minY) * scale - offset.y - height,
                              width: max(frame.width * scale, 2),
                              height: height)
            picture.draw(in: dest, from: .zero, operation: .sourceOver,
                         fraction: 1, respectFlipped: true, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        annotationCache = (layout, captured.map(\.picture), image)
        return image
    }

    /// Oversamples 4×, or strokes a few points long fade out. Rounds up to a power of two
    /// so pictures aren't recaptured each time the canvas grows slightly.
    nonisolated static func captureScale(for needed: CGFloat) -> CGFloat {
        guard needed > 0, needed.isFinite else { return 1 }
        return min(pow(2, ceil(log2(needed * 4))), 2)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        if let snap = snapshot {
            snap.draw(in: bounds, from: .zero, operation: .sourceOver,
                      fraction: 1, respectFlipped: true, hints: nil)
        } else {
            NSColor(white: 0.08, alpha: 1).setFill()
            bounds.fill()
        }
    }

    // MARK: - Cursor

    /// Resize cursor for the top-left handle (system frame-resize on macOS 15+).
    private static var cornerCursor: NSCursor {
        if #available(macOS 15, *) {
            return NSCursor.frameResize(position: .topLeft, directions: .all)
        }
        return .crosshair
    }

    /// True when `point` (view coordinates) is inside the top-left resize handle.
    private func isInHandle(_ point: NSPoint) -> Bool {
        point.x < Self.handleSize && point.y < Self.handleSize
    }

    override func resetCursorRects() {
        let handle = NSRect(x: 0, y: 0, width: Self.handleSize, height: Self.handleSize)
        addCursorRect(handle, cursor: Self.cornerCursor)
        let rest = NSRect(x: Self.handleSize, y: 0,
                          width: bounds.width - Self.handleSize, height: bounds.height)
        addCursorRect(rest, cursor: .pointingHand)
    }

    func hoverCursor(at localPoint: NSPoint) -> NSCursor? {
        isInHandle(localPoint) ? Self.cornerCursor : .pointingHand
    }

    // MARK: - Mouse: resize (top-left handle) or pan (everywhere else)

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if loc.x < Self.handleSize && loc.y < Self.handleSize {
            resizeDragStart = NSEvent.mouseLocation
            sizeAtDragStart = bounds.size
        } else {
            resizeDragStart = nil
            panToLocation(loc)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if let start = resizeDragStart, let startSize = sizeAtDragStart {
            let current = NSEvent.mouseLocation
            // Drive width from the diagonal drag delta; derive height at exactly 16:9.
            let dx = -(current.x - start.x)
            let dy =  (current.y - start.y)
            let newW = (startSize.width + (dx + dy) / 2).clamped(to: 120...600)
            setMinimapSize(CGSize(width: newW, height: (newW * 10 / 16).rounded()))
            onResized?()
        } else {
            panToLocation(loc)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if resizeDragStart != nil {
            resizeDragStart = nil
            sizeAtDragStart = nil
            onResized?()
        }
    }

    private func panToLocation(_ loc: CGPoint) {
        let worldX = (loc.x - renderOffset.x) / renderScale + worldExtent.minX
        let worldY = (loc.y - renderOffset.y) / renderScale + worldExtent.minY
        onPanToWorld?(CGPoint(x: worldX, y: worldY))
    }

    /// Called by the parent to apply a persisted or programmatic size.
    /// Height is always derived from width at 16:9, ignoring any stored height.
    func setMinimapSize(_ size: CGSize) {
        let w = size.width.clamped(to: 120...600)
        widthConstraint?.constant  = w
        heightConstraint?.constant = (w * 10 / 16).rounded()
    }

    var widthConstraint:  NSLayoutConstraint?
    var heightConstraint: NSLayoutConstraint?
}
