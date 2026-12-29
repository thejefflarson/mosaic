import AppKit
import Testing
@testable import Mosaic

/// Culling hides off-screen annotations from the compositor, but the minimap
/// shows the whole canvas, so it must still draw them.
@MainActor struct MinimapDrawingTests {
    private func stroke(at origin: CGPoint = .zero) -> FreehandAnnotationView {
        let view = FreehandAnnotationView(frame: .zero)
        view.strokeWidth = 40
        view.strokeColor = .white
        view.loadWorldPoints([origin, CGPoint(x: origin.x + 400, y: origin.y + 300)])
        return view
    }

    private func brightPixels(in rep: NSBitmapImageRep) -> Int {
        var count = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if c.alphaComponent > 0.5, c.redComponent > 0.6, c.greenComponent > 0.6 { count += 1 }
            }
        }
        return count
    }

    private func brightPixels(in rep: NSBitmapImageRep?) throws -> Int {
        brightPixels(in: try #require(rep))
    }

    private func render(_ minimap: MinimapView, _ annotations: [AnnotationView],
                        viewport: Viewport = Viewport()) throws -> NSBitmapImageRep {
        minimap.update(viewport: viewport, windows: [], annotations: annotations)
        minimap.flashTerminal(id: UUID())   // renders synchronously, past the throttle
        let rep = try #require(minimap.bitmapImageRepForCachingDisplay(in: minimap.bounds))
        minimap.cacheDisplay(in: minimap.bounds, to: rep)
        return rep
    }

    private func minimap() -> MinimapView { MinimapView(frame: CGRect(x: 0, y: 0, width: 192, height: 120)) }

    private func brightMinimapPixels(_ annotations: [AnnotationView]) throws -> Int {
        brightPixels(in: try render(minimap(), annotations))
    }

    @Test func minimapDrawsAnnotationsCulledFromTheCanvas() throws {
        let canvas = CanvasView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let view = stroke(at: CGPoint(x: 50_000, y: 50_000))
        canvas.worldView.addSubview(view)

        view.isHidden = false
        let whenVisible = try brightMinimapPixels([view])
        canvas.updateCulling()
        #expect(view.isHidden)

        #expect(whenVisible > 0)
        #expect(try brightMinimapPixels([view]) == whenVisible)
        #expect(view.isHidden, "capturing must leave the annotation culled")
    }

    @Test func unchangedAnnotationIsCapturedOnce() throws {
        let view = stroke()
        view.isHidden = true
        let first = try #require(view.minimapPicture(scale: 1))
        #expect(view.minimapPicture(scale: 1) === first)
    }

    @Test func recoloringAnAnnotationRecapturesIt() throws {
        let view = stroke()
        view.isHidden = true
        #expect(try brightPixels(in: view.minimapPicture(scale: 1)) > 0)

        view.strokeColor = .black
        #expect(try brightPixels(in: view.minimapPicture(scale: 1)) == 0)
    }

    @Test func rethemingACulledAnnotationRecapturesIt() throws {
        let view = stroke()
        view.isHidden = true
        #expect(try brightPixels(in: view.minimapPicture(scale: 1)) > 0)

        var theme = Theme.dark
        theme.annotationColor = .black
        view.applyTheme(theme)
        #expect(try brightPixels(in: view.minimapPicture(scale: 1)) == 0)
    }

    @Test func resizingACulledAnnotationRecapturesIt() throws {
        let view = stroke()
        view.isHidden = true
        _ = view.minimapPicture(scale: 1)
        view.frame.size.width += 50
        #expect(try #require(view.minimapPicture(scale: 1)).size == view.bounds.size)
    }

    @Test func culledTextAnnotationIsDrawn() throws {
        let view = TextAnnotationView(at: .zero, text: "Hello")
        view.isHidden = true
        #expect(try brightPixels(in: view.minimapPicture(scale: 1)) > 0)
    }

    @Test func extendingAStrokeOrArrowRecapturesIt() throws {
        let pen = stroke()
        let penBefore = try #require(pen.minimapPicture(scale: 1))
        pen.addWorldPoint(CGPoint(x: 200, y: 100))   // inside the frame: size is unchanged
        #expect(pen.minimapPicture(scale: 1) !== penBefore)

        let arrow = ArrowAnnotationView(start: .zero, end: CGPoint(x: 100, y: 50))
        let arrowBefore = try #require(arrow.minimapPicture(scale: 1))
        arrow.updateEnd(CGPoint(x: 100, y: 50))
        #expect(arrow.minimapPicture(scale: 1) !== arrowBefore)
    }

    @Test func typingRecapturesAndReportsTheChange() throws {
        let note = StickyNoteView(at: .zero, text: "a")
        let label = TextAnnotationView(at: .zero, text: "a")
        for (view, textView) in [(note as AnnotationView, note.textView), (label, label.textView)] {
            var changes = 0
            view.onChanged = { changes += 1 }
            let before = try #require(view.minimapPicture(scale: 1))
            textView.insertText("b", replacementRange: NSRange(location: 1, length: 0))
            #expect(textView.string == "ab")
            #expect(changes == 1)
            #expect(view.minimapPicture(scale: 1) !== before)
        }
    }

    @Test func minimapKeepsAnnotationsRightSideUp() throws {
        let view = FreehandAnnotationView(frame: .zero)
        view.strokeWidth = 60
        view.loadWorldPoints([CGPoint(x: 0, y: 0), CGPoint(x: 400, y: 0), CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 400)])
        let rep = try render(minimap(), [view])   // an L turned to have its bar on top
        let half = rep.pixelsHigh / 2
        var top = 0, bottom = 0
        for y in 0..<rep.pixelsHigh {
            for x in rep.pixelsWide / 2..<rep.pixelsWide {
                let c = try #require(rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                if c.redComponent > 0.6 { if y < half { top += 1 } else { bottom += 1 } }
            }
        }
        #expect(top > bottom)
    }

    @Test func movedAndRemovedAnnotationsUpdateACachedMinimap() throws {
        let map = minimap()
        let fixed = stroke(), moving = stroke(at: CGPoint(x: 600, y: 0))
        let before = try render(map, [fixed, moving]).tiffRepresentation
        #expect(try render(map, [fixed, moving]).tiffRepresentation == before)

        moving.frame.origin.x -= 100
        #expect(try render(map, [fixed, moving]).tiffRepresentation != before)
        #expect(try brightPixels(in: render(map, [])) == 0)
    }

    @Test func captureScaleOversamplesToAPowerOfTwo() {
        #expect(MinimapView.captureScale(for: 0.04) == 0.25)
        #expect(MinimapView.captureScale(for: 0.125) == 0.5)
        #expect(MinimapView.captureScale(for: 9) == 2)
        #expect(MinimapView.captureScale(for: 0) == 1)
    }
}
