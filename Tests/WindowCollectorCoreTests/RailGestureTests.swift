import CoreGraphics
import WindowCollectorCore
import XCTest

final class RailGestureTests: XCTestCase {
    func testQuickTapTriggersClick() {
        var gesture = RailCellGesture()
        XCTAssertEqual(gesture.mouseDown(at: CGPoint(x: 30, y: 30)), .armLongPress)
        // 轻微手抖仍在容差内，松手应视为点击。
        XCTAssertEqual(gesture.mouseMoved(to: CGPoint(x: 36, y: 34)), .none)
        XCTAssertEqual(gesture.mouseUp(insideCell: true), .click)
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testQuickMoveBeyondSlopCancelsWithoutDraggingOrClicking() {
        var gesture = RailCellGesture()
        XCTAssertEqual(gesture.mouseDown(at: CGPoint(x: 30, y: 30)), .armLongPress)
        XCTAssertEqual(gesture.mouseMoved(to: CGPoint(x: 50, y: 30)), .cancelPress)
        XCTAssertEqual(gesture.phase, .cancelled)
        // 计时器迟到也不能起拖，抬手也不能触发点击。
        XCTAssertEqual(gesture.longPressFired(currentPoint: CGPoint(x: 50, y: 30)), .none)
        XCTAssertEqual(gesture.mouseUp(insideCell: true), .none)
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testLongPressStartsDragAndDropsOnRelease() {
        var gesture = RailCellGesture()
        let start = CGPoint(x: 30, y: 30)
        XCTAssertEqual(gesture.mouseDown(at: start), .armLongPress)
        XCTAssertEqual(gesture.mouseMoved(to: CGPoint(x: 33, y: 32)), .none)
        XCTAssertEqual(gesture.longPressFired(currentPoint: CGPoint(x: 33, y: 32)), .beginDrag(origin: start))
        XCTAssertTrue(gesture.isDragging)
        XCTAssertEqual(gesture.mouseMoved(to: CGPoint(x: 33, y: 120)), .updateDrag)
        XCTAssertEqual(gesture.mouseUp(insideCell: false), .drop)
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testLongPressDoesNotFireWhenPointerDriftedBeyondLongPressSlop() {
        var gesture = RailCellGesture()
        XCTAssertEqual(gesture.mouseDown(at: CGPoint(x: 30, y: 30)), .armLongPress)
        // 移动了 12pt：超过 longPressSlop(10) 但未超过 clickSlop(14)。
        XCTAssertEqual(gesture.mouseMoved(to: CGPoint(x: 42, y: 30)), .none)
        XCTAssertEqual(gesture.longPressFired(currentPoint: CGPoint(x: 42, y: 30)), .none)
        XCTAssertFalse(gesture.isDragging)
        XCTAssertEqual(gesture.mouseUp(insideCell: true), .click)
    }

    func testCancelDuringDragResetsCleanly() {
        var gesture = RailCellGesture()
        _ = gesture.mouseDown(at: CGPoint(x: 20, y: 20))
        XCTAssertEqual(gesture.longPressFired(currentPoint: CGPoint(x: 20, y: 20)), .beginDrag(origin: CGPoint(x: 20, y: 20)))
        XCTAssertEqual(gesture.cancel(), .cancelDrag)
        XCTAssertEqual(gesture.phase, .idle)
        XCTAssertEqual(gesture.mouseUp(insideCell: true), .none)
    }

    func testReleasingOutsideCellCancelsClick() {
        var gesture = RailCellGesture()
        _ = gesture.mouseDown(at: CGPoint(x: 20, y: 20))
        XCTAssertEqual(gesture.mouseUp(insideCell: false), .cancelPress)
        XCTAssertEqual(gesture.phase, .idle)
    }
}
