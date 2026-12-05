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
        Endpoint = 192.0.2.10:31101
        PersistentKeepalive = 25
        """
        if let psk { s += "\nPresharedKey = \(psk)" }
        return s
    }

    // K-2/K-3/K-4 (аудит 05.12): значения, доходящие до ядра как FATAL
    // (тот же класс F-7, что закрыт для DNS/ip_cidr) или как «вводящий в
    // заблуждение отказ резолва», отсекаются на входе парсера

    func testEndpointPortRange() {
        func withPort(_ port: String) -> Result<AWGProfile, Error> {
            let text = conf(priv: goodPriv, pub: goodPub)
                .replacingOccurrences(of: "192.0.2.10:31101", with: "192.0.2.10:\(port)")
            return Result { try ConfParser.parse(text: text, name: "s") }
        }
        XCTAssertNoThrow(try withPort("31101").get())      // штатный
        XCTAssertThrowsError(try withPort("0").get())
        XCTAssertThrowsError(try withPort("70000").get())
        XCTAssertThrowsError(try withPort("-1").get())
        XCTAssertNoThrow(try withPort("65535").get())
    }

    func testMTURange() {
        func withMTU(_ m: String) -> Result<AWGProfile, Error> {
            let text = conf(priv: goodPriv, pub: goodPub)
                .replacingOccurrences(of: "MTU = 1420", with: "MTU = \(m)")
            return Result { try ConfParser.parse(text: text, name: "s") }
        }
        XCTAssertNoThrow(try withMTU("1420").get())
        XCTAssertThrowsError(try withMTU("-5").get())
        XCTAssertThrowsError(try withMTU("0").get())
        XCTAssertThrowsError(try withMTU("70000").get())
        // опциональность не сломана: без строки MTU — профиль валиден, nil
        let noMtu = conf(priv: goodPriv, pub: goodPub)
            .replacingOccurrences(of: "MTU = 1420\n", with: "")
        XCTAssertNil(try ConfParser.parse(text: noMtu, name: "s").mtu)
    }

    func testAddressMustBePrefix() {
        func withAddr(_ a: String) -> Result<AWGProfile, Error> {
            let text = conf(priv: goodPriv, pub: goodPub)
                .replacingOccurrences(of: "Address = 10.66.0.2/32", with: "Address = \(a)")
            return Result { try ConfParser.parse(text: text, name: "s") }
        }
        XCTAssertThrowsError(try withAddr("x/y").get())          // проходил раньше (contains("/"))
        XCTAssertThrowsError(try withAddr("10.0.0.5/33").get())  // netip FATAL
        // голый литерал — канонизируется в хост-маску (LR-39, тот же
        // канонизатор, что у списков), в ядро уходит с /32
        XCTAssertEqual(try withAddr("10.66.0.2").get().address, "10.66.0.2/32")
        XCTAssertEqual(try withAddr("10.66.0.2/24").get().address, "10.66.0.2/24")
    }

    func testIPv6EndpointBrackets() throws {
        // K-4: прежний lastIndex(":") превращал «[::1]:51820» в host «[::1]»
        let text = conf(priv: goodPriv, pub: goodPub)
            .replacingOccurrences(of: "Endpoint = 192.0.2.10:31101",
                                  with: "Endpoint = [2001:db8::1]:51820")
        let p = try ConfParser.parse(text: text, name: "v6")
        XCTAssertEqual(p.endpointHost, "2001:db8::1")
        XCTAssertEqual(p.endpointPort, 51820)
        // голый v6 без скобок неоднозначен с разделителем порта — явный отказ,
        // не «endpoint не разрешился»
        let bare = conf(priv: goodPriv, pub: goodPub)
            .replacingOccurrences(of: "Endpoint = 192.0.2.10:31101",
                                  with: "Endpoint = 2001:db8::1:51820")
        XCTAssertThrowsError(try ConfParser.parse(text: bare, name: "s"))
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
