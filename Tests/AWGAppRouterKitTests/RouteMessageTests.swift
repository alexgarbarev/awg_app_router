import XCTest
@testable import AWGAppRouterKit

/// LR-27 (событийная модель, шаг 1 плана docs/plan-event-model.md): парсер
/// PF_ROUTE-сообщений. Вектор сборки байтов — СМЕРИТЕЛЬНЫЕ offsetof, снятые
/// компиляцией C-замера против SDK этой машины (cc + stddef.h), а не «по
/// памяти о заголовках»: sockaddr_in.sin_addr=4, sockaddr_in6.sin6_addr=8,
/// sockaddr_dl.sdl_nlen=5/sdl_data=8, ifa_msghdr.addrs=4/index=12.
/// УРОК ПЕРВОЙ РЕВЮШКИ: прежние векторы были скроены ПО ПАРСЕРУ (адрес в
/// 8..11 — это sin_zero) и были самосогласованно-зелёными: зелёный тест
/// wire-формат не доказывает. RTM_IFANNOUNCE (0x10) в публичных заголовках
/// ОТСУТСТВУЕТ (в SDK это RTM_DELMADDR), xnu-layout приватен и неподтвердим —
/// содержимое НЕ парсим (решение ревью LR-27 G-3/G-4): смерть нашего tun
/// будит демона честным RTM_DELADDR нашего адреса вместе с интерфейсом.
/// Живые NEWADDR/DELADDR по-прежнему снимаются debug-гейтом route-debug.
final class RouteMessageTests: XCTestCase {

    // MARK: - сборщики байтов (offsetof по SDK, см. шапку)

    private let RTM_MISS: UInt8 = 7
    private let RTM_NEWADDR: UInt8 = 0xC
    private let RTM_DELADDR: UInt8 = 0xD
    private let RTM_IFINFO: UInt8 = 0xE
    private let RTM_DELMADDR: UInt8 = 0x10
    private let RTA_DST: UInt32 = 0x1
    private let RTA_GATEWAY: UInt32 = 0x2   // SDK net/route.h (N-2 контрольного ревью: был 0x4 — дубль NETMASK)
    private let RTA_NETMASK: UInt32 = 0x4
    private let RTA_IFP: UInt32 = 0x10
    private let RTA_IFA: UInt32 = 0x20
    private let RTA_BRD: UInt32 = 0x80

    /// sockaddr_in (SDK: len@0 family@1 port@2..3 addr@4..7 sin_zero@8..15)
    private func in4(_ ip: String, port: UInt16 = 0) -> Data {
        var d = Data(count: 16)
        d[0] = 16; d[1] = 2 /* AF_INET */
        d[2] = UInt8(port >> 8); d[3] = UInt8(port & 0xff)
        let parts = ip.split(separator: ".").map { UInt8($0)! }
        for (i, p) in parts.enumerated() { d[4 + i] = p }
        return d
    }

    /// sockaddr_in6 (SDK: sin6_addr@8)
    private func in6(_ bytes: [UInt8]) -> Data {
        var d = Data(count: 28)
        d[0] = 28; d[1] = 30 /* AF_INET6 */
        d.replaceSubrange(8..<24, with: bytes)
        return d
    }

    /// sockaddr_dl (SDK: len@0 fam@1 index@2..3 type@4 nlen@5 alen@6 slen@7,
    /// имя в sdl_data@8 — как LLADDR)
    private func link(_ index: Int, _ name: String, alen: Int = 0) -> Data {
        let nb = Array(name.utf8)
        var d = Data(count: 8)
        d[0] = UInt8(8 + nb.count + alen)
        d[1] = 18 /* AF_LINK */
        d[2] = UInt8(index & 0xff); d[3] = UInt8((index >> 8) & 0xff)
        d[5] = UInt8(nb.count)
        d[6] = UInt8(alen)
        d.append(contentsOf: nb)
        d.append(contentsOf: [UInt8](repeating: 0xAA, count: alen)) // MAC-шум
        while d.count % 4 != 0 { d.append(0) }
        return d
    }

    /// ifa_msghdr (20 байт: SDK addrs@4 flags@8 index@12) + sockaddr'ы
    /// в порядке обхода битов RTA_*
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

    private func ifinfoMessage(index: Int, flags: UInt32) -> Data {
        var d = Data(count: 24)
        d[0] = 24; d[2] = 5; d[3] = RTM_IFINFO
        d[8] = UInt8(flags & 0xff); d[9] = UInt8((flags >> 8) & 0xff)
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

    func testIPv4AddrIsReadFromSinAddrNotSinZero() {
        // G-1 (ревью LR-27): адрес на offset 4 (SDK offsetof), Байты 8..15 —
        // sin_zero: если парсер читает их, живой NEWADDR даёт 0.0.0.0 и
        // монитор мёртв. Обнулённый sin_zero — детектор сдвига +4; ненулевой
        // порт — второй детектор (сдвиг −4 прочитал бы 16.2.18.52).
        var sock = in4("10.99.99.2", port: 0x1234)
        sock[8...15] = Data(repeating: 0, count: 8)
        let m = addrMessage(type: RTM_NEWADDR, index: 27, addrs: RTA_IFA,
                            fields: [(RTA_IFA, sock)])
        XCTAssertEqual(RouteMessage.parse(m).first?.addresses, ["10.99.99.2"],
                       "читаем sin_addr@4; sin_zero@8 — нули, не адрес")
    }

    func testLinkNameFromSdlDataNotFourBytesLater() {
        // G-2: имя в sdl_data@8 (LLADDR), nlen@5; на alen>0 (en0-style) имя
        // всё равно до MAC'а, а не со сдвигом
        let m = addrMessage(type: RTM_DELADDR, index: 9, addrs: RTA_IFP,
                            fields: [(RTA_IFP, link(9, "utun9", alen: 6))])
        guard case let .delAddress(_, n, _)? = RouteMessage.parse(m).first else {
            return XCTFail("событие не разобрано")
        }
        XCTAssertEqual(n, "utun9")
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

    func testType16NeverParsedWhateverItIs() {
        // G-3/G-4: 0x10 — это И RTM_DELMADDR (SDK route.h:213, публично!),
        // announce-layout приватен и неподтверждён. Никакого содержимого:
        // ни «гипотетический announce» (64B, what@8), ни реальный multicast-
        // delete в ifa-формате с ADDRESS'ами — всё мимо (фильтр пробуждения
        // на адресных битах не должен ловить чужие рамками).
        var ghost = Data(count: 64)
        ghost[0] = 64; ghost[2] = 0; ghost[3] = RTM_DELMADDR
        ghost[4] = 27
        ghost[8] = 0 // «attach» по старой гипотезе
        ghost.replaceSubrange(12..<17, with: Array("utun5".utf8))
        XCTAssertEqual(RouteMessage.parse(ghost), [])
        let realMcast = addrMessage(type: RTM_DELMADDR, index: 27, addrs: RTA_IFA,
                                    fields: [(RTA_IFA, in4("224.0.0.1"))])
        XCTAssertEqual(RouteMessage.parse(realMcast), [])
    }

    func testInterfaceInfoFlagsExposed() {
        // IFF_UP|IFF_RUNNING = 0x1|0x40
        XCTAssertEqual(RouteMessage.parse(ifinfoMessage(index: 27, flags: 0x41)),
                       [.interfaceChanged(index: 27, flags: 0x41)])
    }

    func testUnknownAndOtherTypesSkippedByRealBytes() {
        // ВЕЩЕСТВЕННЫЙ вектор: живой 120-байтовый RTM_MISS-буфер, снятый
        // пассивным слушателем PF_ROUTE на этой машине 01.12 (HEX из дампа).
        // Парсер обязан вернуть [] и не зависнуть на рамке. Честно о байтах:
        // ver@2=5, type@3=7 (RTM_MISS), rtm_addrs@12=RTA_DST — в хвосте
        // обрезанный дампом sockaddr (0x1c 0x1e на 92) со СВОИМ адресом
        // 2001:4860:4860::8888 на 100 (=92+8): живой байтовый узор
        // подтверждает порядок заголовка и v6-адреса, хотя тип сбрасывается.
        let hex = "7800050700000000400000000100000000000000000000000000000000000000"
            + "0000000000000000000000000000000000000000000000000000000000000000"
            + "000000000000000000000000000000000000000000000000000000001c1e0000"
            + "000000002001486048600000000000000000888800000000"
        var s = Data(); var it = hex.makeIterator()
        while let a = it.next(), let b = it.next(),
              let byte = UInt8(String([a, b]), radix: 16) { s.append(byte) }
        XCTAssertEqual(s.count, 120)
        XCTAssertEqual(s[2], 5); XCTAssertEqual(s[3], RTM_MISS)
        XCTAssertEqual(RouteMessage.parse(s), [])
    }

    func testMultipleMessagesInOneRead() {
        // один read() может нести несколько сообщений — все разбираются,
        // чужие (RTM_ADD) пропускаются без сдвига рамки
        var buf = ifinfoMessage(index: 27, flags: 0x41)
        buf.append(addrMessage(type: RTM_DELADDR, index: 9, addrs: RTA_IFA,
                               fields: [(RTA_IFA, in4("10.5.5.5"))]))
        var foreign = Data(count: 16)
        foreign[0] = 16; foreign[2] = 5; foreign[3] = 1 /* RTM_ADD */
        buf.append(foreign)
        XCTAssertEqual(RouteMessage.parse(buf),
                       [.interfaceChanged(index: 27, flags: 0x41),
                        .delAddress(index: 9, name: nil, addresses: ["10.5.5.5"])])
    }

    func testTruncatedMessageDroppedNotCrash() {
        // msglen обещает больше, чем данных — сообщение неполное, выбрасываем,
        // а не читаем за границей (раньше парсеры на такое падали)
        var m = addrMessage(type: RTM_NEWADDR, index: 27, addrs: RTA_IFP | RTA_IFA,
                            fields: [(RTA_IFP, link(27, "utun4")),
                                     (RTA_IFA, in4("10.99.99.2"))])
        m = m.prefix(30)
        XCTAssertEqual(RouteMessage.parse(m), [])
    }

    func testAddressBeyondMessageLengthIgnored() {
        // addrs=RTA_IFP|RTA_IFA|RTA_BRD, но BRD физически за msglen —
        // событие без BRD, не мусор
        let addrsAll = RTA_IFP | RTA_IFA | RTA_BRD
        var m = addrMessage(type: RTM_NEWADDR, index: 27, addrs: addrsAll,
                            fields: [(RTA_IFP, link(27, "utun4")),
                                     (RTA_IFA, in4("10.99.99.2"))])
        let len = UInt16(m.count)
        m[0] = UInt8(len & 0xff)
        m[1] = UInt8(len >> 8)
        m[4] = UInt8(addrsAll & 0xff)
        m[5] = UInt8((addrsAll >> 8) & 0xff)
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

    /// РЕАЛЬНЫЕ кадры с живой машины (2.12.2026, macOS Tahoe, дамп debug-гейта
    /// route-debug: spike/out/20261202-053536). Генератор — ядро, не тест:
    /// это и есть та сетевая правда, под которую сверялись offsetof (урок
    /// первой ревьюшки). Состав: lo0 alias ±10.255.255.1 (контроль рассылки)
    /// и utun5 ±10.8.1.4 (полное выключение/включение ядра в GUI). Фильтр
    /// expectedAddr должен давать match ТОЛЬКО по utun5.
    func testLiveKernelFramesFromLiveCapture() {
        func hex(_ s: String) -> Data {
            var d = Data(); var it = s.makeIterator()
            while let a = it.next(), let b = it.next() { d.append(UInt8(String([a, b]), radix: 16)!) }
            return d
        }
        let tun = "10.8.1.4"
        let loNew = hex("5000050cb400000000000000010000000000000005000000ff00000014120100180300006c6f30000000000000000000100200000affff010000000000000000100200000affff010000000000000000")
        let loDel = hex("5000050db400000001000000010000000000000005000000ff00000014120100180300006c6f30000000000000000000100200000affff010000000000000000100200000affff010000000000000000")
        let tunDel = hex("5000050db400000001000000190000000000000008020000ffffffff14121900010500007574756e3500000000000000100200000a0801040000000000000000100200000a0801040000000000000000")
        let tunNew = hex("5000050cb400000000000000190000000000000008020000ffffffff14121900010500007574756e3500000000000000100200000a0801040000000000000000100200000a0801040000000000000000")

        XCTAssertEqual(RouteMessage.parse(loNew),
                       [.newAddress(index: 1, name: "lo0", addresses: ["10.255.255.1", "10.255.255.1"])])
        XCTAssertEqual(RouteMessage.parse(loDel).first?.matchesTun(expectedAddr: tun), false)

        // смерть tun = RTM_DELADDR нашего адреса — именно он будит супервизор
        XCTAssertEqual(RouteMessage.parse(tunDel),
                       [.delAddress(index: 25, name: "utun5", addresses: ["10.8.1.4", "10.8.1.4"])])
        XCTAssertEqual(RouteMessage.parse(tunDel).first?.matchesTun(expectedAddr: tun), true)
        XCTAssertEqual(RouteMessage.parse(tunNew).first?.matchesTun(expectedAddr: tun), true)
    }
}
