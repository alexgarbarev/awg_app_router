import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-34 (инструмент «пощупать XPC самому», запрос хостки 02.12): каждая
/// XPC-команда GUI обязана оставлять строку в gui.log — и при отправке, и
/// при отказе («что я кликнул и что дошло до демона»). Тесты проверяют
/// минимальную гарантию: команда записана даже в песочнице без демона
/// (AWG_NO_DAEMON) — журнал не зависит от транспорта.
final class DaemonClientTraceTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private var tmp: String!
    override func setUpWithError() throws {
        tmp = NSTemporaryDirectory() + "xpc-trace-\(UUID().uuidString).log"
        GuiLog.pathOverride = tmp
        // LR-40: трасса молчит без флага диагностики — тесты формата пишут
        // при включённом (молчание по умолчанию проверяет GuiLogTests)
        UserDefaults.standard.set(true, forKey: GuiLog.diagKey)
    }
    override func tearDown() {
        GuiLog.flush()
        GuiLog.pathOverride = nil
        UserDefaults.standard.removeObject(forKey: GuiLog.diagKey)
        try? FileManager.default.removeItem(atPath: tmp)
    }

    func testSetGlobalTunnelIsTracedEvenWhenRefused() throws {
        var code: Bool?
        DaemonClient.shared.setGlobalTunnel("srv-7") { ok, _ in code = ok }
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        XCTAssertTrue(raw.contains("xpc → setGlobalTunnel(srv-7)"), raw)
        XCTAssertEqual(code, false)   // в песочнице демона нет
    }

    func testStatusIsTraced() throws {
        var got: DaemonState?
        DaemonClient.shared.status { got = $0 }
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        XCTAssertTrue(raw.contains("xpc → status"), raw)
        XCTAssertNil(got)
    }

    func testStatusTraceCarriesCallerTag() throws {
        // живой трек 02.12 (лог 13:08): на pull «через 5 мс после команды»
        // было ТРИ кандидата (heartbeat / tray / push-цепочка) и лог не умел
        // их различать — теперь источник пишется прямо в строку трассы
        DaemonClient.shared.status(from: "heartbeat") { _ in }
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        XCTAssertTrue(raw.contains("xpc → status[heartbeat]"), raw)
    }

    func testRefusedCommandIsTracedWithReason() throws {
        DaemonClient.shared.setServer(id: "srv-3", enabled: true) { _, _ in }
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        XCTAssertTrue(raw.contains("xpc → setServer(srv-3"), raw)
        XCTAssertTrue(raw.contains("xpc ✗ setServer"),
                      "отказ команды обязан быть виден: \(raw)")
    }

    func testPushIsTracedWithGeneration() throws {
        // тайна 10:02 (двойная «(синхронизация)»): GUI обязан видеть КАЖДЫЙ
        // снимок с его generation — кто что прислал и в каком порядке
        let s = DaemonState(generation: 77, bootID: "lr34", mode: .running,
                            boxRunning: true, tunUp: true,
                            globalChoice: "srv-1", globalActual: "srv-1")
        let json = String(data: try JSONEncoder().encode(s), encoding: .utf8)!
        DaemonClient.Observer().stateChanged(json)
        GuiLog.flush()
        let raw = try String(contentsOfFile: tmp, encoding: .utf8)
        XCTAssertTrue(raw.contains("xpc ← push gen=77"), raw)
    }
}
