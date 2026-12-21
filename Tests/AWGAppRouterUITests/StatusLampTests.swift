import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// 21.12 (живой случай): шапка показывала зелёную лампочку при «0/1 туннелей
/// активно», хотя точка рядом с туннелем была красной. Лампочка обязана быть
/// агрегатом фаз включённых серверов снимка — той же модели, что и dotColor.
final class StatusLampTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate(); TestSandbox.resetStore() }

    private func srv(_ id: String, _ phase: ServerPhase, enabled: Bool = true) -> ServerState {
        ServerState(id: id, name: id, enabled: enabled, phase: phase)
    }

    private func state(_ servers: [ServerState]) -> DaemonState {
        DaemonState(generation: 1, bootID: "lamp", mode: .running,
                    boxRunning: true, tunUp: true, servers: servers)
    }

    func testAllEnabledUpIsGreen() {
        let s = state([srv("srv-1", .up), srv("srv-2", .up)])
        XCTAssertEqual(MainViewController.statusLamp(s), "🟢")
    }

    func testAnyEnabledDownIsRed() {
        let s = state([srv("srv-1", .up), srv("srv-2", .down)])
        XCTAssertEqual(MainViewController.statusLamp(s), "🔴",
                       "мёртвый включённый туннель — красная лампочка, как и точка в строке")
    }

    func testStartingWithoutDownIsYellow() {
        let s = state([srv("srv-1", .up), srv("srv-2", .starting)])
        XCTAssertEqual(MainViewController.statusLamp(s), "🟡")
    }

    func testDownWinsOverStarting() {
        let s = state([srv("srv-1", .starting), srv("srv-2", .down)])
        XCTAssertEqual(MainViewController.statusLamp(s), "🔴")
    }

    func testNoSnapshotIsGray() {
        XCTAssertEqual(MainViewController.statusLamp(nil), "⚪",
                       "без снимка состояние неизвестно — зелёным врать нельзя")
    }

    func testNoEnabledServersIsGray() {
        let s = state([srv("srv-1", .off, enabled: false)])
        XCTAssertEqual(MainViewController.statusLamp(s), "⚪")
    }

    func testDisabledServerPhaseIsIgnored() {
        let s = state([srv("srv-1", .up), srv("srv-2", .down, enabled: false)])
        XCTAssertEqual(MainViewController.statusLamp(s), "🟢",
                       "выключенный сервер в лампочку не входит")
    }

    /// сквозной: снимок с мёртвым туннелем рисует в шапке красную лампочку
    func testHeaderLineCarriesLampFromSnapshot() {
        _ = NSApplication.shared
        let vc = MainViewController()
        _ = vc.view
        vc.applyStatus(state([srv("srv-1", .down)]))
        let line = (vc.view.descendantMarked("status") as? NSTextField)?.stringValue ?? ""
        XCTAssertTrue(line.hasPrefix("🔴"), "шапка обязана совпадать с точкой: «" + line + "»")
        XCTAssertFalse(line.contains("🟢"), "зелёная лампочка при мёртвом туннеле: «" + line + "»")
    }

    func testHeaderLineGreenWhenAllUp() {
        _ = NSApplication.shared
        let vc = MainViewController()
        _ = vc.view
        vc.applyStatus(state([srv("srv-1", .up)]))
        let line = (vc.view.descendantMarked("status") as? NSTextField)?.stringValue ?? ""
        XCTAssertTrue(line.hasPrefix("🟢"), "«" + line + "»")
    }
}
