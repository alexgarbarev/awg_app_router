import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Инцидент 30.11: FileManager.urls(for: .applicationSupportDirectory)
/// игнорирует setenv("HOME") — автотест «в песочнице» тихо перезаписал боевой
/// state.json пользователя фикстурами с мусорными ключами. Песочница теперь
/// задаётся ЯВНО через Paths.appSupportOverride; этот тест — постоянный
/// сторож: любой прогон обязан резолвиться в tmp, а Store обязан писать туда.
final class StoreIsolationTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private let goodConf = """
    [Interface]
    PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
    Address = 10.66.0.2/32
    DNS = 172.29.172.254
    MTU = 1420

    [Peer]
    PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
    PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
    Endpoint = 93.115.19.153:31101
    PersistentKeepalive = 25
    """

    func testStoreDirResolvesToSandbox() {
        let dir = Paths.appSupport.path
        XCTAssertTrue(dir.hasPrefix(NSTemporaryDirectory()),
                      "store вне песочницы — тесты тронут боевые данные: \(dir)")
    }

    func testStoreWritesLandInsideSandbox() throws {
        let store = Store.shared
        for s in store.servers { store.removeServer(id: s.id) }
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("iso-\(UUID().uuidString).conf")
        try goodConf.write(to: src, atomically: true, encoding: .utf8)
        let spec = try store.importServer(from: src)
        defer { store.removeServer(id: spec.id); try? FileManager.default.removeItem(at: src) }
        let profile = Paths.appSupport
            .appendingPathComponent("profiles").appendingPathComponent(spec.id + ".conf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.path),
                      "копия конфига уехала вне песочницы: \(profile.path)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: Paths.appSupport.appendingPathComponent("state.json").path))
    }
}
