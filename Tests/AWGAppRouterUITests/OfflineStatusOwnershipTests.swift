import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// B-1 (аудит 05.12): applyStatus(nil) ставил офлайн-текст, а вызванный следом
/// updateControls() мгновенно перерисовывал его из СТАРОГО снимка — при
/// зависшем демоне GUI показывал «🟢 … live» с протухшими счётчиками и
/// дописывал устаревший lastError. Флаг daemonOffline — единственный
/// владелец строки в офлайне; содержимое снимка не показывается, цвет
/// оранжевый (не «всё secondary»). В песочнице AWG_NO_DAEMON production-ветка
/// applyStatus(nil) не исполняется (daemonInstalled()==ложь), поэтому тест
/// выставляет флаг ровно так, как делает это applyStatus, и гоняет рендер.
final class OfflineStatusOwnershipTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate(); TestSandbox.resetStore() }

    private func makeVC() -> (MainViewController, NSWindow) {
        _ = NSApplication.shared
        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)
        return (vc, win)
    }

    private func liveSnapshot() -> DaemonState {
        DaemonState(generation: 1, bootID: "b-1", mode: .running, boxRunning: true,
                    tunUp: true, lastError: "битый conf: srv-9 — не будет подключён",
                    servers: [ServerState(id: "srv-1", name: "а", enabled: true,
                                          phase: .up, endpoint: "")],
                    daemonVersion: daemonVersion, proto: appRouterProtocolVersion,
                    globalChoice: "srv-1", globalActual: "srv-1")
    }

    func testOfflineFlagOwnsLineAndColor() {
        let (vc, win) = makeVC(); _ = win
        vc.applyStatus(liveSnapshot())
        XCTAssertFalse(vc.statusTextForTests.isEmpty, "на живом снимке строка есть")
        vc.daemonOffline = true
        vc.updateControls()
        XCTAssertEqual(vc.statusTextForTests, NSLocalizedString("демон не отвечает", comment: ""),
                       "офлайн не может быть перечеркнут старым снимком")
        XCTAssertEqual(vc.statusTextColorForTests, .systemOrange,
                       "цвет — часть правды об офлайне")
    }

    func testStaleSnapshotContentHiddenWhileOffline() {
        let (vc, win) = makeVC(); _ = win
        // running + lastError: прежде строка «🟢 …» + дописка «· ⚠ битый conf…»;
        // теперь ни live-текста, ни протухшей ошибки — до возвращения демона
        vc.daemonOffline = true
        vc.applyStatus(liveSnapshot())
        // applyStatus со СВЕЖИМ снимком снимает офлайн — проверим обратное:
        // пока флаг стоит, рендер обязан молчать о прошлом
        vc.daemonOffline = true
        vc.updateControls()
        XCTAssertFalse(vc.statusTextForTests.contains("битый conf"),
                       "устаревший lastError из протухшего снимка не дописывается")
        XCTAssertFalse(vc.statusTextForTests.contains("🟢"))
        // и ядро .off из старого снимка не перекрикивает офлайн
        vc.daemonOffline = true
        vc.applyStatus(DaemonState(generation: 0, bootID: ""))
        vc.daemonOffline = true   // applyStatus с bootID=="" отвергнут (U-2), флаг цел
        vc.updateControls()
        XCTAssertEqual(vc.statusTextForTests, NSLocalizedString("демон не отвечает", comment: ""),
                       "офлайн сильнее любого содержимого снимка")
    }
}
