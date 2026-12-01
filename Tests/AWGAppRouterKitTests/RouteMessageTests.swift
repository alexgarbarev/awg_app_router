import XCTest
@testable import AWGAppRouterKit

/// LR-27 (событийная модель, шаг 1 плана docs/plan-event-model.md): парсер
/// PF_ROUTE-сообщений. Байты собраны поDarwin-структурам (SDK net/if.h:
/// ifa_msghdr = 20 байт с паддингом под ifam_metric; xnu bsd/net/if.h:
/// if_announce_msghdr, RTM_IFANNOUNCE=0x10, version=0) — ВЕКТОРЫ ЧЕСТНО
/// скроены по структурам, а не сняты живьём: PF_ROUTE читается без root,
/// но ГЕНЕРИРОВАТЬ смену адреса без root нельзя, а живую конфигурацию
/// пользователя трогать было нельзя (он спал). Первый живой сверочный дамп
/// снимется debug-гейтом демона при ближайшем реальном bounce (отмечено в
/// ledger); один ВЕЩЕСТВЕННЫЙ вектор здесь есть — реальный 120-байтовый
/// буфер RTM_MISS, снятый пассивным слушателем 01.12 (должен корректно
/// ПРОПУСКАТЬСЯ по stride — так живые байты проверяют рамку парсера).
final class RouteMessageTests: XCTestCase {

    // MARK: - сборщики байтов (только константы Darwin, см. net/route.h)

    private let RTM_ADD: UInt8 = 1
    private let RTM_MISS: UInt8 = 7
    private let RTM_NEWADDR: UInt8 = 0xC
    private let RTM_DELADDR: UInt8 = 0xD
    private let RTM_IFINFO: UInt8 = 0xE
    private let RTM_IFANNOUNCE: UInt8 = 0x10
    private let RTA_DST: UInt32 = 0x1
    private let RTA_NETMASK: UInt32 = 0x4
    private let RTA_IFP: UInt32 = 0x10
    private let RTA_IFA: UInt32 = 0x20
    private let RTA_BRD: UInt32 = 0x80

    private func roundup(_ n: Int) -> Int { (n + 3) & ~3 }

    /// sockaddr_in (sa_len=16): 0,1=len, 2=family, 4..7=порт, 8..11=адрес
    private func in4(_ ip: String) -> Data {
        var d = Data(count: 16)
        d[0] = 16; d[1] = 2 /* AF_INET */
        let parts = ip.split(separator: ".").map { UInt8($0)! }
        for (i, p) in parts.enumerated() { d[8 + i] = p }
        return d
    }

    /// sockaddr_in6 (sa_len=28): 0=len, 1=family, 8..23=адрес
    private func in6(_ bytes: [UInt8]) -> Data {
        var d = Data(count: 28)
        d[0] = 28; d[1] = 30 /* AF_INET6 */
        d.replaceSubrange(8..<24, with: bytes)
        return d
    }

    /// sockaddr_dl (имя интерфейса): sdl_nlen в байте 6, имя с байта 12
    private func link(_ index: Int, _ name: String) -> Data {
        var d = Data(count: 12)
        let nb = Array(name.utf8)
        d[0] = UInt8(12 + nb.count)
        d[1] = 18 /* AF_LINK */
        d[2] = UInt8(index & 0xff); d[3] = UInt8((index >> 8) & 0xff)
        d[6] = UInt8(nb.count)
        d.append(contentsOf: nb)
        while d.count % 4 != 0 { d.append(0) }
        return d
    }

    /// ifa_msghdr (20 байт) + обход addrs в порядке битов RTA_*
    private func addrMessage(type: UInt8, index: Int, addrs: UInt32,
                             fields: [(UInt32, Data)]) -> Data {
        var fields = fields
        fields.sort { $0.0 < $1.0 }
        var body = Data()
        for (_, d) in fields { body.append(d) }
        var d = Data(count: 20)
        let len = 20 + body.count
        d[0] = UInt8(len & 0xff); d[1] = UInt8((len >> 8) & 0xff)
        d[2] = 5 /* RTM_VERSION */; d[3] = type
        d[4] = UInt8(addrs & 0xff); d[5] = UInt8((addrs >> 8) & 0xff)
        d[12] = UInt8(index & 0xff); d[13] = UInt8((index >> 8) & 0xff)
        d.append(body)
        return d
    }

    private func announceMessage(what: Int, index: Int, name: String,
                                 version: UInt8 = 0) -> Data {
        var d = Data(count: 12)
        let nb = Array(name.utf8)
        let total = roundup(12 + nb.count + 32 + 4)
        d[0] = UInt8(total & 0xff); d[1] = UInt8((total >> 8) & 0xff)
        d[2] = version; d[3] = RTM_IFANNOUNCE
        d[4] = UInt8(index & 0xff); d[5] = UInt8((index >> 8) & 0xff)
        d.append(contentsOf: UInt32(what).littleEndianBytes)
        d.append(contentsOf: nb)
        while d.count < 12 + 16 { d.append(0) }        // ifn_name = IFNAMSIZ(16)
        d.append(Data(repeating: 0, count: 32 + 4))    // ifn_desc + pad
        return d.prefix(roundup(12 + nb.count + 32 + 4))
    }

    private func ifinfoMessage(index: Int, flags: UInt32) -> Data {
        var d = Data(count: 24)
        d[0] = 24; d[2] = 5; d[3] = RTM_IFINFO
        d[8...11] = Data(flags.littleEndianBytes)
        d[12] = UInt8(index & 0xff); d[13] = UInt8((index >> 8) & 0xff)
        return d
    }

    // MARK: - контракты разбора

    func testNewAddressParsesInterfaceNameAndAddresses() {
        // utun4: IFA=10.99.99.2, DST=10.99.99.2 (p2p), IFP=utun4, NETMASK/32
        let m = addrMessage(type: RTM_NEWADDR, index: 27,
                            addrs: RTA_DST | RTA_NETMASK | RTA_IFP | RTA_IFA,
                            fields: [(RTA_DST, in4("10.99.99.2")),
                                     (RTA_NETMASK, in4("255.255.255.255")),
                                     (RTA_IFP, link(27, "utun4")),
                                     (RTA_IFA, in4("10.99.99.2"))])
        XCTAssertEqual(RouteMessage.parse(m),
                       [.newAddress(index: 27, name: "utun4",
                                    addresses: ["10.99.99.2", "255.255.255.255",
                                                "10.99.99.2"])])
    }

    func testDeleteAddressIsDistinctEvent() {
        let m = addrMessage(type: RTM_DELADDR, index: 27, addrs: RTA_IFP | RTA_IFA,
                            fields: [(RTA_IFP, link(27, "utun4")),
                                     (RTA_IFA, in4("10.99.99.2"))])
        XCTAssertEqual(RouteMessage.parse(m),
                       [.delAddress(index: 27, name: "utun4",
                                    addresses: ["10.99.99.2"])])
    }

    func testIPv6SockaddrParsed() {
        // fe80::1 — sockaddr_in6 (28 байт) с sa_len=28: рамка addrs не съедет
        var b = [UInt8](repeating: 0, count: 16)
        b[0] = 0xfe; b[1] = 0x80; b[15] = 1
        let m = addrMessage(type: RTM_DELADDR, index: 27, addrs: RTA_IFA,
                            fields: [(RTA_IFA, in6(b))])
        let ev = RouteMessage.parse(m)
        XCTAssertEqual(ev.count, 1)
        XCTAssertEqual(ev.first?.addresses, ["fe80::1"])
    }

    func testInterfaceAnnounceAttachAndDetach() {
        XCTAssertEqual(RouteMessage.parse(announceMessage(what: 0, index: 27, name: "utun5")),
                       [.interfaceAttached(index: 27, name: "utun5")])
        XCTAssertEqual(RouteMessage.parse(announceMessage(what: 2, index: 27, name: "utun5")),
                       [.interfaceDetached(index: 27, name: "utun5")])
    }

    func testInterfaceInfoFlagsExposed() {
        // IFF_UP|IFF_RUNNING = 0x1|0x40
        XCTAssertEqual(RouteMessage.parse(ifinfoMessage(index: 27, flags: 0x41)),
                       [.interfaceChanged(index: 27, flags: 0x41)])
    }

    func testUnknownAndOtherTypesSkippedByRealBytes() {
        // ВЕЩЕСТВЕННЫЙ вектор: живой 120-байтовый RTM_MISS-буфер, снятый
        // пассивным слушателем PF_ROUTE на этой машине 01.12 (HEX из дампа).
        // Парсер обязан вернуть [] и не зависнуть на рамке.
        let hex = "7800050700000000400000000100000000000000000000000000000000000000"
            + "0000000000000000000000000000000000000000000000000000000000000000"
            + "000000000000000000000000000000000000000000000000000000001c1e0000"
            + "000000002001486048600000000000000000888800000000"
        var s = Data(); var it = hex.makeIterator()
        while let a = it.next(), let b = it.next(),
              let byte = UInt8(String([a, b]), radix: 16) { s.append(byte) }
        XCTAssertEqual(s.count, 120)
        XCTAssertEqual(RouteMessage.parse(s), [])
    }

    func testMultipleMessagesInOneRead() {
        // один read() может нести несколько сообщений — все разбираются,
        // чужие (RTM_ADD) пропускаются без сдвига рамки
        let a = announceMessage(what: 0, index: 9, name: "gif0")
        var buf = ifinfoMessage(index: 27, flags: 0x41)
        buf.append(a)
        var foreign = Data(count: 16)
        foreign[0] = 16; foreign[2] = 5; foreign[3] = RTM_ADD
        buf.append(foreign)
        XCTAssertEqual(RouteMessage.parse(buf),
                       [.interfaceChanged(index: 27, flags: 0x41),
                        .interfaceAttached(index: 9, name: "gif0")])
    }

    func testTruncatedMessageDroppedNotCrash() {
        // msglen обещает 60, данных 30 — сообщение неполное, выбрасываем,
        // а не читаем за границей (раньше парсеры на такое падали)
        var m = addrMessage(type: RTM_NEWADDR, index: 27, addrs: RTA_IFP | RTA_IFA,
                            fields: [(RTA_IFP, link(27, "utun4")),
                                     (RTA_IFA, in4("10.99.99.2"))])
        m = m.prefix(30)
        XCTAssertEqual(RouteMessage.parse(m), [])
    }

    func testAddressBeyondMessageLengthIgnored() {
        // addrs=RTA_IFP|RTA_IFA, но второй sockaddr физически в пределах msglen,
        // а третий (RTA_BRD заявлен) за границей — событие без BRD, не мусор
        var m = addrMessage(type: RTM_NEWADDR, index: 27,
                            addrs: RTA_IFP | RTA_IFA | RTA_BRD,
                            fields: [(RTA_IFP, link(27, "utun4")),
                                     (RTA_IFA, in4("10.99.99.2"))])
        m[m.range(in: m.startIndex..<m.startIndex + 8)] = Data([
            UInt8(m.count & 0xff), UInt8((m.count >> 8) & 0xff), 5, RTM_NEWADDR,
            UInt8((RTA_IFP | RTA_IFA | RTA_BRD) & 0xff),
            UInt8(((RTA_IFP | RTA_IFA | RTA_BRD) >> 8) & 0xff), 0, 0])
        XCTAssertEqual(RouteMessage.parse(m),
                       [.newAddress(index: 27, name: "utun4",
                                    addresses: ["10.99.99.2"])])
    }

    func testZeroSockLenStopsWalkSafely() {
        // sa_len=0 — классический способ получить бесконечный цикл; событие
        // без address'ов, но рамка соблюдена
        var sock = in4("10.99.99.2")
        sock[0] = 0
        let m = addrMessage(type: RTM_NEWADDR, index: 27, addrs: RTA_IFA,
                            fields: [(RTA_IFA, sock)])
        let ev = RouteMessage.parse(m)
        XCTAssertEqual(ev.count, 1)
        XCTAssertEqual(ev.first?.addresses, [])
    }
}

private extension UInt32 {
    var littleEndianBytes: [UInt8] {
        [UInt8(self & 0xff), UInt8((self >> 8) & 0xff),
         UInt8((self >> 16) & 0xff), UInt8((self >> 24) & 0xff)]
    }
}
