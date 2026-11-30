import XCTest
@testable import AWGAppRouterKit

/// Контрольный ключ (MAJ-1): генерация, сверка, GUI-хранилище.
final class ControlKeyTests: XCTestCase {

    func testGenerateShape() {
        let k = ControlKey.generate()
        XCTAssertEqual(k.count, 64)
        XCTAssertTrue(k.allSatisfy { $0.isHexDigit })
        XCTAssertNotEqual(k, ControlKey.generate())   // случайный каждый раз
    }

    func testMatches() {
        let k = ControlKey.generate()
        XCTAssertTrue(ControlKey.matches(stored: k, offered: k))
        XCTAssertFalse(ControlKey.matches(stored: k, offered: String(k.dropFirst())))
        var other = k
        let last = other.removeLast()
        other.append(last == "a" ? "b" : "a")   // заведомо != исходного хвоста
        XCTAssertFalse(ControlKey.matches(stored: k, offered: other))
        XCTAssertFalse(ControlKey.matches(stored: "", offered: ""))       // мусор
        XCTAssertFalse(ControlKey.matches(stored: k, offered: ""))
        XCTAssertFalse(ControlKey.matches(stored: "shorter-than-32", offered: "shorter-than-32"))
    }

    func testLoadOrCreateRoundTrip() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ctlkey-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(ControlKey.fileName)
        let first = try XCTUnwrap(ControlKey.loadOrCreate(at: url))
        let again = try XCTUnwrap(ControlKey.loadOrCreate(at: url))
        XCTAssertEqual(first, again)   // стабильный между вызовами
        let perms = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms.uint16Value & 0o777, 0o600)
    }
}
