import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Гейт «новый GUI → старый демон»: v17-selector sync для v16-демона =
/// unrecognized selector = падение демона (ревью lists L-1). Чистый
/// предикат (без XPC: живой демон под тестами недоступен по правилам
/// песочницы), sync() обязан использовать ровно его.
final class SyncStaleGateTests: XCTestCase {
    func testBlocksBelowThreshold() {
        XCTAssertTrue(DaemonClient.blocksV17Sync(daemonVersion: "0.9.0"))
        XCTAssertTrue(DaemonClient.blocksV17Sync(daemonVersion: "1.0.0"))
    }
    func testAllowsFresh() {
        XCTAssertFalse(DaemonClient.blocksV17Sync(daemonVersion: minDaemonVersion))
        XCTAssertFalse(DaemonClient.blocksV17Sync(daemonVersion: "99.0.0"))
    }
    /// unknown (снимка ещё не было, install-флоу) — не блокируем вслепую
    func testAllowsUnknown() {
        XCTAssertFalse(DaemonClient.blocksV17Sync(daemonVersion: nil))
    }
}
