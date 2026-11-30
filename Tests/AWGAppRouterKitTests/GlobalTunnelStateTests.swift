import XCTest
@testable import AWGAppRouterKit

/// Снимок с новыми полями глобального режима: старый демон (без ключей)
/// должен декодироваться в «direct»/пусто — обратная совместимость GUI,
/// а fingerprint — различать состояния глобального режима.
final class GlobalTunnelStateTests: XCTestCase {

    func testDecodeOldDaemonJSONWithoutGlobalFields() throws {
        let legacy = """
        {"generation":5,"bootID":"b","mode":"running","boxRunning":true,
         "tunUp":true,"sealed":false,"lastError":"","servers":[],
         "appRoutes":[],"autostartConnect":false,"daemonVersion":"1.0.7"}
        """
        let s = try JSONDecoder().decode(DaemonState.self,
                                         from: Data(legacy.utf8))
        XCTAssertEqual(s.globalChoice, "direct", "старый демон = прежнее поведение")
        XCTAssertEqual(s.globalActual, "")
    }

    func testRoundTripKeepsGlobalFields() throws {
        let s = DaemonState(globalChoice: "srv-2", globalActual: "srv-2")
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(DaemonState.self, from: data)
        XCTAssertEqual(back.globalChoice, "srv-2")
        XCTAssertEqual(back.globalActual, "srv-2")
    }

    func testFingerprintDistinguishesGlobalMode() {
        let direct = DaemonState(globalChoice: "direct", globalActual: "direct")
        let tun = DaemonState(globalChoice: "srv-1", globalActual: "srv-1")
        let dead = DaemonState(globalChoice: "srv-1", globalActual: "block")
        XCTAssertNotEqual(direct.fingerprint, tun.fingerprint)
        XCTAssertNotEqual(tun.fingerprint, dead.fingerprint,
                          "смерть глобального режима должна публиковаться")
    }
}
