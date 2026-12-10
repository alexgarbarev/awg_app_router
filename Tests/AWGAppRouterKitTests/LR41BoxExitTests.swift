import XCTest
@testable import AWGAppRouterKit

/// LR-41: «box завершился rc=9» при ШТАТНОМ переключении настроек врал
/// читателю — это был плановый kill предшественника, а не падение.
/// Оратор разделён; поведение разделения проверяется здесь (wire-сторона —
/// разметка pid в Supervisor, живой оракул — soak-строка LR-41 в плане).
final class LR41BoxExitTests: XCTestCase {
    func testPlannedKillIsNotFailureAndSaysSo() {
        let d = BoxExit.describe(rc: 9, planned: true)
        XCTAssertFalse(d.isFailure, "плановое снятие не сбой — lastError не отравляется")
        XCTAssertTrue(d.log.contains("по плану"), d.log)
        XCTAssertTrue(d.log.contains("rc=9"), "код возврата не прячем: \(d.log)")
    }

    func testUnexpectedDeathKeepsCrashWording() {
        let d = BoxExit.describe(rc: 9, planned: false)
        XCTAssertTrue(d.isFailure)
        XCTAssertEqual(d.log, "box завершился rc=9")   // регресс: прежняя строка цела
    }

    func testUnexpectedSIGTERMAlsoFailure() {
        let d = BoxExit.describe(rc: 15, planned: false)
        XCTAssertTrue(d.isFailure)
    }

    /// P-14: вид снятия ядра — от него зависит судьба fakeip-стора.
    /// Foundation отдаёт номер сигнала в terminationStatus только при
    /// terminationReason == .uncaughtSignal.
    func testClassifyGracefulKilledCrashed() {
        XCTAssertEqual(BoxExit.classify(uncaughtSignal: false, status: 0), .graceful)
        XCTAssertEqual(BoxExit.classify(uncaughtSignal: true, status: 9), .killed)
        XCTAssertEqual(BoxExit.classify(uncaughtSignal: true, status: 15), .killed)
        XCTAssertEqual(BoxExit.classify(uncaughtSignal: false, status: 1), .crashed)
    }
}
