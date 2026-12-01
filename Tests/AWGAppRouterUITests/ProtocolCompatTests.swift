import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-1 (ветка A): GUI↔демон сверялись СТРОКОЙ версии. Предрелизные сборки
/// с равными версиями, но разным XPC-протоколом — класс живых неприятностей
/// (4099, «Cannot find implementation», молчаливые расхождения снимков).
/// Теперь снимок приносит proto; GUI обязан: (1) считать демона устаревшим
/// при ≠ протоколе, даже если версии совпали; (2) отсутствие proto («0»/пусто,
/// доисторический демон) — не мгновенный приговор, а возврат к гейту версий;
/// (3) переводить низкоуровневые ошибки NSXPC в «Обновить демон».
final class ProtocolCompatTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    // MARK: снимок приносит протокол

    func testSnapshotCarriesProtoAndOldJSONDecodesZero() throws {
        let s = DaemonState(proto: appRouterProtocolVersion)
        let data = try JSONEncoder().encode(s)
        XCTAssertEqual(try JSONDecoder().decode(DaemonState.self, from: data).proto,
                       appRouterProtocolVersion, "proto доезжает round-trip")
        // снимок демона ДО появления поля — декодируется, proto «0» (неизвестен)
        let old = #"{"generation":1,"bootID":"b","mode":"running","protoabsent":true}"#
        let d = try JSONDecoder().decode(DaemonState.self, from: Data(old.utf8))
        XCTAssertEqual(d.proto, "0", "старый демон без поля — «0» = неизвестен")
    }

    // MARK: needsUpdate по протоколу

    func testEqualVersionsButForeignProtoIsStale() {
        let c = DaemonClient.shared
        // предрелизный дрейф: строка версии равная, протокол чужой — устарел
        XCTAssertTrue(c.daemonNeedsUpdate(reportedVersion: minDaemonVersion,
                                          reportedProto: "17"))
    }

    func testOwnProtoSameVersionIsFresh() {
        let c = DaemonClient.shared
        XCTAssertFalse(c.daemonNeedsUpdate(reportedVersion: minDaemonVersion,
                                           reportedProto: appRouterProtocolVersion))
    }

    func testUnknownProtoFallsBackToVersionGate() {
        let c = DaemonClient.shared
        // «0»/пусто/nil — доисторический демон: решать версии (min гейт),
        // иначе каждый старый демон получал бы приговор без причины
        XCTAssertFalse(c.daemonNeedsUpdate(reportedVersion: minDaemonVersion,
                                           reportedProto: "0"))
        XCTAssertFalse(c.daemonNeedsUpdate(reportedVersion: minDaemonVersion,
                                           reportedProto: ""))
        XCTAssertTrue(c.daemonNeedsUpdate(reportedVersion: "0.0.1",
                                          reportedProto: "0"))
    }

    // MARK: sync-гейт по протоколу

    func testBlocksSyncHonorsProto() {
        XCTAssertTrue(DaemonClient.blocksV17Sync(daemonVersion: minDaemonVersion,
                                                 proto: "17"),
                      "версия ок, протокол чужой — sync опасен")
        XCTAssertFalse(DaemonClient.blocksV17Sync(daemonVersion: minDaemonVersion,
                                                  proto: appRouterProtocolVersion))
        XCTAssertFalse(DaemonClient.blocksV17Sync(daemonVersion: minDaemonVersion,
                                                  proto: "0"),
                       "неизвестный протокол — решает версия")
        XCTAssertFalse(DaemonClient.blocksV17Sync(daemonVersion: minDaemonVersion),
                       "старая сигнатура жива (nil proto)")
    }

    // MARK: перевод XPC-ошибок

    func testForeignProtocolXPCErrorSaysUpdateDaemon() {
        let t = DaemonClient.xpcFailureText("The operation couldn’t be completed. "
            + "Couldn't communicate with a helper application. (4099)")
        XCTAssertTrue(t.contains("Обновить демон"),
                      "4099 должен вести пользователя к кнопке, got «\(t)»")
        let t2 = DaemonClient.xpcFailureText("Cannot find implementation for AWGAppRouterKit")
        XCTAssertTrue(t2.contains("Обновить демон"))
        // посторонняя ошибка — не врать про обновление
        let t3 = DaemonClient.xpcFailureText("SomeOtherFailure")
        XCTAssertTrue(t3.contains("SomeOtherFailure"))
    }
}
