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

    private func brightPixels(in image: NSImage?) throws -> Int {
        let rep = try #require(image?.representations.first as? NSBitmapImageRep)
        return brightPixels(in: rep)
    }

    private func brightMinimapPixels(_ annotations: [AnnotationView]) throws -> Int {
        let minimap = MinimapView(frame: CGRect(x: 0, y: 0, width: 192, height: 120))
        minimap.update(viewport: Viewport(), windows: [], annotations: annotations)
        minimap.flashTerminal(id: UUID())   // renders synchronously, past the throttle
        let rep = try #require(minimap.bitmapImageRepForCachingDisplay(in: minimap.bounds))
        minimap.cacheDisplay(in: minimap.bounds, to: rep)
        return brightPixels(in: rep)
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

    @Test func culledAnnotationIsCapturedOnce() throws {
        let view = stroke()
        view.isHidden = true
        let first = try #require(view.minimapImage())
        #expect(view.minimapImage() === first)
    }

    @Test func showingAnAnnotationDropsItsCulledCapture() throws {
        let view = stroke()
        view.isHidden = true
        #expect(try brightPixels(in: view.minimapImage()) > 0)

        view.isHidden = false
        view.strokeColor = .black
        view.isHidden = true
        #expect(try brightPixels(in: view.minimapImage()) == 0)
    }

    @Test func rethemingACulledAnnotationRecapturesIt() throws {
        let view = stroke()
        view.isHidden = true
        #expect(try brightPixels(in: view.minimapImage()) > 0)

        var theme = Theme.dark
        theme.annotationColor = .black
        view.applyTheme(theme)
        #expect(try brightPixels(in: view.minimapImage()) == 0)
    }

    @Test func resizingACulledAnnotationRecapturesIt() throws {
        let view = stroke()
        view.isHidden = true
        _ = view.minimapImage()
        view.frame.size.width += 50
        #expect(try #require(view.minimapImage()).size == view.bounds.size)
    }

    @Test func culledTextAnnotationIsDrawn() throws {
        let view = TextAnnotationView(at: .zero, text: "Hello")
        view.isHidden = true
        #expect(try brightPixels(in: view.minimapImage()) > 0)
    }
}
