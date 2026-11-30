import XCTest
@testable import AWGAppRouterKit

/// Инцидент 30.11: в боевой store попали conf'ы с мусорными ключами
/// (PrivateKey с пробелом, base64 битой длины) — ядро отвергло конфиг, туннель
/// залип на СТАРОМ конфиге, а UI показал новый выбор. Кривые ключи обязаны
/// умирать ещё в парсере: ни импорт, ни sync демона их не должны пропускать.
final class ConfValidationTests: XCTestCase {
    // валидные случайные 32-байтные ключи (валидны base64, длина ровно 32)
    private let goodPriv = "rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84="
    private let goodPub  = "RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw="
    private let goodPsk  = "jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s="

    private func conf(priv: String, pub: String, psk: String? = nil) -> String {
        var s = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.66.0.2/32
        DNS = 172.29.172.254
        MTU = 1420

        [Peer]
        PublicKey = \(pub)
        Endpoint = 93.115.19.153:31101
        PersistentKeepalive = 25
        """
        if let psk { s += "\nPresharedKey = \(psk)" }
        return s
    }

    func testValidKeysParse() throws {
        _ = try ConfParser.parse(text: conf(priv: goodPriv, pub: goodPub, psk: goodPsk),
                                 name: "good")
    }

    func testMissingPskStillAllowed() throws {   // PSK опционален
        _ = try ConfParser.parse(text: conf(priv: goodPriv, pub: goodPub), name: "good")
    }

    func testPrivateKeyWithSpaceRejected() {
        XCTAssertThrowsError(try ConfParser.parse(
            text: conf(priv: "rc6dMoHMOV7YmgT1u4bShwJ TH4gt+ZQeERsIRfnou84=", pub: goodPub),
            name: "s"))
    }

    func testPrivateKeyNotBase64Rejected() {
        XCTAssertThrowsError(try ConfParser.parse(
            text: conf(priv: "не base64 совсем", pub: goodPub), name: "s"))
    }

    func testKeyDecodingTo31BytesRejected() {    // валидный base64, но 31 байт
        XCTAssertThrowsError(try ConfParser.parse(
            text: conf(priv: "ijXF4Uvt1Ri/ncuXvio1EPHeVnxCC5RZEMB93y4j2A==", pub: goodPub),
            name: "s"))
    }

    func testKeyDecodingTo33BytesRejected() {    // валидный base64, но 33 байта
        XCTAssertThrowsError(try ConfParser.parse(
            text: conf(priv: goodPriv, pub: "w3zpP01coG/ON3xKCkRNFWKqk/0sQZ4wXgUvz9zs45Vi"),
            name: "s"))
    }

    func testPskGarbageRejected() {              // «Excess padding» — 45 символов
        XCTAssertThrowsError(try ConfParser.parse(
            text: conf(priv: goodPriv, pub: goodPub,
                       psk: "jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5sAA="),
            name: "s"))
    }

    func testErrorMessageNamesTheOffendingField() {
        do {
            _ = try ConfParser.parse(text: conf(priv: "мусор-ключ", pub: goodPub), name: "s")
            XCTFail("кривой privatekey обязан бросать")
        } catch let e as ConfError {
            XCTAssertTrue("\(e)".lowercased().contains("privatekey"), "\(e)")
        } catch {
            XCTFail("ожидался ConfError, получен \(error)")
        }
    }
}
