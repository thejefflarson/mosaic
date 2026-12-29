import Foundation
import Testing
@testable import Mosaic

/// Culling keeps the compositor's per-pan-frame workload proportional to what's
/// on screen, not to how much the canvas holds. A canvas full of annotations
/// (JEF: a child's 266-stroke drawing) regressed panning because every
/// off-screen, alpha-blended annotation layer was still composited each frame;
/// `updateCulling` now hides annotations as well as terminals. These exercise
/// the pure predicate that decides visibility.
struct CanvasCullingTests {
    private let visible = CanvasView.paddedVisibleRect(CGRect(x: 0, y: 0, width: 1000, height: 800))

    @Test func padsVisibleRectByAQuarterViewportEachSide() {
        let padded = CanvasView.paddedVisibleRect(CGRect(x: 0, y: 0, width: 1000, height: 800))
        // A quarter of 1000 is 250; of 800 is 200 — grown on every side.
        #expect(padded == CGRect(x: -250, y: -200, width: 1500, height: 1200))
    }

    @Test func itemOnScreenStaysVisible() {
        let frame = CGRect(x: 100, y: 100, width: 50, height: 50)
        #expect(CanvasView.shouldRemainVisible(frame: frame, in: visible, isEditing: false))
    }

    @Test func itemWellOffScreenIsCulled() {
        let frame = CGRect(x: 5000, y: 5000, width: 50, height: 50)
        #expect(!CanvasView.shouldRemainVisible(frame: frame, in: visible, isEditing: false))
    }

    @Test func itemInThePadMarginSurvives() {
        // Just past the real edge (x=1000) but inside the padded rect (to x=1250):
        // kept, so it doesn't pop in and out during a pan.
        let frame = CGRect(x: 1100, y: 100, width: 20, height: 20)
        #expect(CanvasView.shouldRemainVisible(frame: frame, in: visible, isEditing: false))
    }

    @Test func offScreenItemBeingEditedIsNeverCulled() {
        // A text annotation scrolled off-screen while the user types must stay
        // alive, or culling would end the edit session.
        let frame = CGRect(x: 5000, y: 5000, width: 200, height: 40)
        #expect(CanvasView.shouldRemainVisible(frame: frame, in: visible, isEditing: true))
    }
}
