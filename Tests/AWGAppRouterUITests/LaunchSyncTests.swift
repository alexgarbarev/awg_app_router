import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Инцидент 30.11: перезапуск GUI НЕ высылал демону полную синхронизацию —
/// демон жил старым servers.json, ядро — старым конфигом, а UI показывал
/// новые выборы пользователя («direct» выбран, трафик идёт через «Альфу»).
/// Первый полученный снимок демона обязан ровно один раз триггерить полный
/// sync состояния GUI → демон.
final class LaunchSyncTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private func makeVC() -> (MainViewController, NSWindow) {
        _ = NSApplication.shared
        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)   // грузит view, как в проде
        return (vc, win)
    }

    func testFirstSnapshotTriggersExactlyOneFullSync() {
        let (vc, win) = makeVC(); _ = win
        var hits = 0
        vc.initialSyncAction = { hits += 1 }
        vc.daemonPresent = { true }
        vc.applyStatus(nil)                                    // нет снимка — нечего слать
        XCTAssertEqual(hits, 0)
        vc.applyStatus(DaemonState(generation: 1, bootID: "t-1"))
        XCTAssertEqual(hits, 1, "первый снимок — ровно один полный sync")
        vc.applyStatus(DaemonState(generation: 2, bootID: "t-1"))
        vc.applyStatus(DaemonState(generation: 3, bootID: "t-1", globalChoice: "srv-1"))
        XCTAssertEqual(hits, 1, "heartbeat/пуш не должны гонять sync каждый раз")
    }

    func testNoSyncWhenDaemonNotInstalled() {
        let (vc, win) = makeVC(); _ = win
        var hits = 0
        vc.initialSyncAction = { hits += 1 }
        vc.daemonPresent = { false }
        vc.applyStatus(DaemonState(generation: 1, bootID: "t-2"))
        XCTAssertEqual(hits, 0, "демона нет — sync слать некуда и незачем")
    }
}
