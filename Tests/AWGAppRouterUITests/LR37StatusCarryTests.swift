import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-37 (живой лог 02.12): heartbeat-окно → applyStatus → onStatusUpdate →
/// AppDelegate.refreshIndicator дёргал ЕЩЁ ОДИН status() — на каждый пуш
/// пара XPC вместо одного (13:08: push gen=4 → пулы .735/.737). Безвредно,
/// но раздувает трассировку и окно рассогласования. Контракт: колбэк несёт
/// ТОТ ЖЕ снимок, что уже применён; при offline — nil (иконка трея = выкл).
final class LR37StatusCarryTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate(); TestSandbox.resetStore() }

    private func makeVC() -> MainViewController {
        _ = NSApplication.shared
        let vc = MainViewController()
        _ = vc.view
        return vc
    }

    private func snap(_ g: Int, mode: TunnelMode = .running) -> DaemonState {
        DaemonState(generation: g, bootID: "lr37", mode: mode,
                    boxRunning: true, tunUp: true,
                    servers: [ServerState(id: "srv-1", name: "Альфа",
                                          enabled: true, phase: .up)],
                    globalChoice: "srv-1", globalActual: "srv-1")
    }

    func testCallbackCarriesTheAppliedSnapshot() {
        let vc = makeVC()
        var captured: DaemonState?
        var fired = 0
        vc.onStatusUpdate = { _, _, s in fired += 1; captured = s }
        let s = snap(7)
        vc.applyStatus(s)
        XCTAssertEqual(fired, 1)
        XCTAssertEqual(captured?.generation, 7,
                       "колбэк обязан нести применённый снимок — трей строится из него без второго pull")
        // не «почти такой же из нового похода», а ровно этот объект-состояние
        XCTAssertEqual(captured?.bootID, "lr37")
    }

    func testCallbackCarriesNewerGenerationAfterPush() {
        let vc = makeVC()
        vc.applyStatus(snap(7))
        var captured: DaemonState?
        vc.onStatusUpdate = { _, _, s in captured = s }
        vc.applyStatus(snap(8))
        XCTAssertEqual(captured?.generation, 8)
    }
}
