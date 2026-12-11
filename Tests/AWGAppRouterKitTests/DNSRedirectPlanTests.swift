import XCTest
@testable import AWGAppRouterKit

/// P-12: чистая часть перехвата DNS — какие правила pf уводят DNS
/// mDNSResponder в наш tun и как разобрать глобальный резолвер из
/// `scutil --dns`. Правило-победитель снято с живой пробы 10.12:
/// `pass out quick on en8 route-to (utun4 10.8.1.13) proto { udp, tcp } from any
/// to 192.168.1.1 port 53 user _mdnsresponder` (github.com → 198.19.0.12, curl 200).
final class DNSRedirectPlanTests: XCTestCase {

    private let rule = "pass out quick on en8 route-to (utun4 10.8.1.13) "
        + "proto { udp, tcp } from any to 192.168.1.1 port 53 user _mdnsresponder"

    // MARK: - правила

    func testRuleMatchesLiveProbe() {
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]),
                       [rule])
        XCTAssertEqual(DNSRedirectPlan.resolverUser, "_mdnsresponder")
    }

    func testRulePerResolverAndDedup() {
        let out = DNSRedirectPlan.rules(primary: "en0", tun: "utun7",
                                        tunAddress: "10.8.0.2",
                                        resolvers: ["192.168.1.1", "8.8.8.8", "192.168.1.1"])
        XCTAssertEqual(out.count, 2)
        XCTAssertTrue(out[0].hasPrefix("pass out quick on en0 route-to (utun7 10.8.0.2) "))
        XCTAssertTrue(out[0].hasSuffix("to 192.168.1.1 port 53 user _mdnsresponder"))
        XCTAssertTrue(out[1].hasSuffix("to 8.8.8.8 port 53 user _mdnsresponder"))
    }

    func testSkipsUnroutableAndV6Resolvers() {
        // v6-резолверы не трогаем: у tun нет IPv6-адреса (тот же запрет, что в P-0)
        let out = DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                        tunAddress: "10.8.1.13",
                                        resolvers: ["fe80::1", "2001:4860:4860::8888",
                                                    "127.0.0.1", "169.254.1.1",
                                                    "0.0.0.0", "224.0.0.1",
                                                    "255.255.255.255", "роутер", "",
                                                    "192.168.1.1"])
        XCTAssertEqual(out, [rule])
    }

    func testEmptyInputsMeanNoIntercept() {
        // нет tun/адреса/интерфейса/резолверов — демон ничего не грузит
        // и оставляет системный DNS как есть
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "", tun: "utun4",
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "",
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                             tunAddress: "",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                             tunAddress: "10.8.1.13",
                                             resolvers: []), [])
    }

    // MARK: - разбор scutil --dns

    private let live = """
    DNS configuration

    resolver #1
      nameserver[0] : 192.168.1.1
      if_index : 13 (en8)
      flags    : Request A records
      reach    : 0x00020002 (Reachable,Directly Reachable Address)

    resolver #2
      domain   : local
      options  : mdns
      timeout  : 5
      flags    : Request A records
      order    : 300000
    """

    func testGlobalResolverFromLiveOutput() {
        let g = DNSRedirectPlan.globalResolver(scutilText: live)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
        XCTAssertEqual(g.interface, "en8")
    }

    func testOnlyFirstBlockIsRead() {
        // второй блок (mdns/доменный) адресных резолверов не несёт — как и в P-0
        let text = """
        resolver #1
          nameserver[0] : 192.168.1.1
          nameserver[1] : 1.1.1.1
          if_index : 13 (en8)
        resolver #2
          nameserver[0] : 9.9.9.9
          if_index : 14 (en9)
        """
        let g = DNSRedirectPlan.globalResolver(scutilText: text)
        XCTAssertEqual(g.resolvers, ["192.168.1.1", "1.1.1.1"])
        XCTAssertEqual(g.interface, "en8")
    }

    func testNoInterfaceMeansNoIntercept() {
        // без if_index сокет резолвера не привязан к известному интерфейсу —
        // правило строить не на чем (демон не применяет перехват)
        let g = DNSRedirectPlan.globalResolver(scutilText: """
        resolver #1
          nameserver[0] : 192.168.1.1
          flags    : Request A records
        """)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
        XCTAssertNil(g.interface)
    }

    func testJunkAndEmptyText() {
        let empty = DNSRedirectPlan.globalResolver(scutilText: "")
        XCTAssertTrue(empty.resolvers.isEmpty)
        XCTAssertNil(empty.interface)
        // мусор в nameserver[] и битый if_index не роняют разбор
        let g = DNSRedirectPlan.globalResolver(scutilText: """
        resolver #1
          nameserver[0] : не-адрес
          nameserver[1] : 127.0.0.1
          nameserver[2] : 192.168.1.1
          if_index : 13 en8
        """)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
        XCTAssertNil(g.interface)
    }

    func testResolversDeduplicated() {
        let g = DNSRedirectPlan.globalResolver(scutilText: """
        resolver #1
          nameserver[0] : 192.168.1.1
          nameserver[1] : 192.168.1.1
          if_index : 13 (en8)
        """)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
    }

    // MARK: - Q-6: опознание наших правил в выводе pfctl -sr

    /// Форма строки из живого вывода 10.12 (docs/live-verification.md §14.4:
    /// `pass out quick on en0 route-to (utun4 10.8.1.13) … port = 53 user = 65`
    /// для udp и tcp); середина строки восстановлена по каноническому порядку
    /// печати pfctl (действие, направление, quick, on, route-to, proto, from, to).
    private let liveRules = """
    pass out quick on en0 route-to (utun4 10.8.1.13) inet proto udp from any to 192.168.1.1 port = 53 user = 65
    pass out quick on en0 route-to (utun4 10.8.1.13) inet proto tcp from any to 192.168.1.1 port = 53 user = 65
    """

    func testHasRedirectMatchesLiveOutput() {
        XCTAssertTrue(DNSRedirectPlan.hasRedirect(pfctlRules: liveRules, tun: "utun4"))
        // Q-6: подстрока по всему выводу ловила utun4 в utun40
        XCTAssertFalse(DNSRedirectPlan.hasRedirect(pfctlRules: liveRules, tun: "utun40"))
        XCTAssertFalse(DNSRedirectPlan.hasRedirect(pfctlRules: liveRules, tun: "utun5"))
        XCTAssertFalse(DNSRedirectPlan.hasRedirect(pfctlRules: "", tun: "utun4"))
        // пустой tun — проверить нечего
        XCTAssertFalse(DNSRedirectPlan.hasRedirect(pfctlRules: liveRules, tun: ""))
    }

    func testHasRedirectIgnoresForeignRules() {
        let foreign = """
        pass out quick on en0 route-to (utun5 10.9.0.1) inet proto udp from any to 192.168.1.1 port = 53 user = 65
        pass out on en0 route-to (utun4 10.8.1.13) inet proto udp from any to 192.168.1.1 port = 53
        pass out quick on en0 route-to (utun4 10.8.1.13) inet proto tcp from any to 192.168.1.1 port = 80
        pass out quick on en0 reply-to (utun4 10.8.1.13) inet proto udp from any to 192.168.1.1 port = 53
        pass out quick on en0 route-to (utun4 10.8.1.13) inet proto udp from any to 192.168.1.1 port = 1530
        """
        XCTAssertFalse(DNSRedirectPlan.hasRedirect(pfctlRules: foreign, tun: "utun4"))
        // имя tun упомянуто в ДРУГОЙ строке — не считается
        let split = """
        pass out quick on en0 route-to (utun5 10.9.0.1) inet proto udp from any to 192.168.1.1 port = 53
        pass out quick on utun4 inet proto udp from any to any port = 53
        """
        XCTAssertFalse(DNSRedirectPlan.hasRedirect(pfctlRules: split, tun: "utun4"))
    }

    func testStaleRedirectNeedsOurRuleShape() {
        // бут: имя tun прежней жизни неизвестно — узнаём по форме нашего правила
        XCTAssertTrue(DNSRedirectPlan.hasStaleRedirect(pfctlRules: liveRules))
        XCTAssertTrue(DNSRedirectPlan.hasStaleRedirect(pfctlRules:
            "pass out quick on en8 route-to (utun9 10.8.1.13) inet proto udp from any to 8.8.8.8 port = domain user = 65"))
        // голое route-to чужого pf-конфига — не повод сбрасывать ruleset к стоку
        XCTAssertFalse(DNSRedirectPlan.hasStaleRedirect(pfctlRules:
            "pass out on dc0 route-to (dc1 192.168.1.1) inet from any to any"))
        XCTAssertFalse(DNSRedirectPlan.hasStaleRedirect(pfctlRules:
            "pass out quick on en0 route-to (utun5 10.9.0.1) inet proto tcp from any to any port = 443"))
        XCTAssertFalse(DNSRedirectPlan.hasStaleRedirect(pfctlRules:
            "block drop out quick inet from any to any"))
        XCTAssertFalse(DNSRedirectPlan.hasStaleRedirect(pfctlRules: ""))
    }

    // MARK: - Q-7: имена интерфейсов

    func testInterfaceNamesMustBeSafeForRuleText() {
        for good in ["en0", "utun4", "AppleUSBCDC", "Bluetooth-Modem", "vlan0.1", "awg_0"] {
            XCTAssertTrue(DNSRedirectPlan.isSafeInterfaceName(good), good)
        }
        for bad in ["", " ", "en 0", "utun4)", "(utun4", "utun4;", "en0$",
                    "utun4\npass out quick on en0", "роутер",
                    String(repeating: "u", count: 16)] {
            XCTAssertFalse(DNSRedirectPlan.isSafeInterfaceName(bad), bad)
        }
    }

    func testRulesSkipUnsafeInterfaceNames() {
        // Q-7: пробел/скобка/перевод строки в имени изменили бы смысл правила —
        // перехват не строим вовсе (системный DNS остаётся как есть)
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8\nblock drop out quick inet",
                                             tun: "utun4", tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4) to any port 53",
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: String(repeating: "u", count: 16),
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]), [])
    }

    func testRulesSkipUnsafeTunAddress() {
        // R-5: адрес tun подставляется в текст правила наравне с именами —
        // мусор, скобка, перевод строки, префикс и v6-литерал перехват отменяют
        for bad in ["10.8.1.13) to any port 53", "10.8.1.13\nblock drop out quick inet",
                    "10.8.1.13/32", "fe80::1", "fd00::2", "127.0.0.1", "169.254.1.1",
                    "роутер", " "] {
            XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                                 tunAddress: bad,
                                                 resolvers: ["192.168.1.1"]), [], bad)
        }
    }
}
