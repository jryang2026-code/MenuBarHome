import Testing
import SwiftUI
@testable import MenuBarMijiaApp

struct StackedCardGeometryTests {
    @Test func classicPeekLayersClampAndKeepMonotonicScale() {
        #expect(ClassicStackedCardGeometry.transform(depth: 0) == (1, 0, 1))
        #expect(ClassicStackedCardGeometry.transform(depth: 1) == (0.94, 8, 0.78))
        #expect(ClassicStackedCardGeometry.transform(depth: 2) == (0.88, 15, 0.55))
        #expect(ClassicStackedCardGeometry.transform(depth: 8) == ClassicStackedCardGeometry.transform(depth: 2))
        #expect(ClassicStackedCardGeometry.peekReserve == 15)
    }

    @Test func transientStackExpansionAndCountdownPause() {
        #expect(!TransientStackExpansion.isExpanded(isHovered: true, cardCount: 1))
        #expect(TransientStackExpansion.isExpanded(isHovered: true, cardCount: 2))
        #expect([2, 1, 2].map { TransientStackExpansion.isExpanded(isHovered: true, cardCount: $0) } == [true, false, true])
        #expect(!TransientStackExpansion.isExpanded(isHovered: false, cardCount: 2))
        #expect(TransientStackExpansion.isExpanded(isHovered: false, isManuallyExpanded: true, cardCount: 2))
        #expect(!TransientStackExpansion.isExpanded(isHovered: false, isManuallyExpanded: true, cardCount: 1))
        #expect(TransientStackExpansion.sanitizedManualExpansion(isManuallyExpanded: true, cardCount: 2))
        #expect(!TransientStackExpansion.sanitizedManualExpansion(isManuallyExpanded: true, cardCount: 1))
        #expect(TransientStackExpansion.pausesUndoCountdown(isHovered: false, isManuallyExpanded: true, cardCount: 2))
        #expect(!TransientStackExpansion.pausesUndoCountdown(isHovered: false, isManuallyExpanded: true, cardCount: 1))
        #expect(TransientStackExpansion.pausesUndoCountdown(isHovered: true, isManuallyExpanded: false, cardCount: 1))
    }
}
