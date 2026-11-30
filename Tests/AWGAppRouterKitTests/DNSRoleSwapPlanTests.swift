import XCTest
@testable import AWGAppRouterKit

/// Шаг 1.2.0-⑥: планировщик hot-пары «DNS-свап ↔ PUT /dns/swap-селекторов».
/// Демон сравнивает ТЕЛА role-* между applied-срезом (что реально загружено
/// в живое ядро) и свежесгенерированным desired; отличие — свап на лету,
/// набор ролей разошёлся — свап помочь не может (ядро 404-ит на неизвестный
/// tag), только рестарт.
///
/// Направление (ревью ⑥ F-3): окно между свапом и PUT селектора измеряется
/// миллисекундами, но при отказе API может залечь. Порядок пары зависит от
/// того, КУДА едет роль: в туннель/блок — свапится ДО селекторов (DNS не
/// отстаёт от трафика, обе половины — туннельные резолверы или чёрная дыра);
/// к провайдеру (direct-тело, detour'а нет) — ПОСЛЕ селекторов (трафик уже
/// честно direct, а DNS ещё в туннеле — приватнее цели, а не leak).
final class DNSRoleSwapPlanTests: XCTestCase {

    private func conf(host: String, dns: Bool) -> String {
        """
        [Interface]
        PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
        Address = 10.8.1.4/32
        \(dns ? "DNS = 172.29.172.254" : "")
        MTU = 1420

        [Peer]
        PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
        PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
        Endpoint = \(host):31101
        PersistentKeepalive = 25
        """
    }

    private func profile(_ n: Int, host: String = "203.0.113.1", dns: Bool = true) throws
        -> AWGProfile {
        try ConfParser.parse(text: conf(host: host, dns: dns), name: "s\(n)")
    }

    private func twoServers() throws -> [ConfigBuilder.Endpoint] {
        [.init(id: "srv-1", profile: try profile(1), enabled: true),
         .init(id: "srv-2", profile: try profile(2, host: "203.0.113.2", dns: false),
               enabled: true)]
    }

    private func builder(global: String, apps: [AppRule] = [],
                         lists: [AddressRule] = []) throws -> ConfigBuilder {
        ConfigBuilder(servers: try twoServers(), apps: apps, lists: lists,
                      gateway: "192.168.1.1", globalChoice: global)
    }

    // MARK: unchanged

    func testSameConfigIsUnchanged() throws {
        let json = try builder(global: "direct").buildJSON()
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(appliedJSON: json, newJSON: json),
                       .unchanged)
    }

    // MARK: hot-свапы: в туннель — до селекторов

    func testGlobalDirectToServerEmitsRoleFinalSwapIntoTunnel() throws {
        let a = try builder(global: "direct").buildJSON()
        let b = try builder(global: "srv-1").buildJSON()
        // роли и default исключены из структурного хэша — иначе этот тест
        // противоречит самому шагу ②
        XCTAssertEqual(ConfigBuilder.structuralHash(of: a),
                       ConfigBuilder.structuralHash(of: b))
        guard case .hot(let toTunnel, let toProvider) =
                ConfigBuilder.roleSwapPlan(appliedJSON: a, newJSON: b)
        else { return XCTFail("ожидался hot") }
        XCTAssertTrue(toProvider.isEmpty, "в туннель — ни одной provider-роли")
        let final = try XCTUnwrap(toTunnel.first { $0.tag == ConfigBuilder.dnsRoleFinal })
        XCTAssertEqual(final.server, "172.29.172.254")   // legacy-DNS сервера
        XCTAssertEqual(final.detour, "srv-1")            // через его туннель
        XCTAssertNil(final.serverPort)
        // все свапы — только по ролям, ничего постороннего ядро менять не должно
        XCTAssertTrue(toTunnel.allSatisfy { $0.tag.hasPrefix("role-") })
    }

    func testGlobalServerToDirectSwapsProviderRoleAfterSelectors() throws {
        // обратный flip: direct-тело role-final (детour'а нет) — в группу
        // «после PUT селекторов»: трафик уходит в Direct раньше DNS, окно
        // «трафик direct, DNS ещё в туннеле» приватнее цели
        let a = try builder(global: "srv-1").buildJSON()
        let b = try builder(global: "direct").buildJSON()
        guard case .hot(let toTunnel, let toProvider) =
                ConfigBuilder.roleSwapPlan(appliedJSON: a, newJSON: b)
        else { return XCTFail("обратный путь тоже hot") }
        XCTAssertTrue(toTunnel.isEmpty)
        let final = try XCTUnwrap(toProvider.first { $0.tag == ConfigBuilder.dnsRoleFinal })
        XCTAssertEqual(final.server, "192.168.1.1")
        XCTAssertNil(final.detour)
    }

    func testOnlyChangedRolesAreListedSorted() throws {
        let a = try builder(global: "direct",
                            apps: [AppRule(name: "a", path: "/a", serverID: "srv-1"),
                                   AppRule(name: "b", path: "/b", serverID: "srv-1")])
            .buildJSON()
        let b = try builder(global: "direct",
                            apps: [AppRule(name: "a", path: "/a", serverID: "srv-2"),
                                   AppRule(name: "b", path: "/b", serverID: "srv-1")])
            .buildJSON()
        guard case .hot(let toTunnel, let toProvider) =
                ConfigBuilder.roleSwapPlan(appliedJSON: a, newJSON: b)
        else { return XCTFail("ожидался hot") }
        XCTAssertEqual(toTunnel.map(\.tag), [ConfigBuilder.dnsRoleApp(appIndex: 0)])
        XCTAssertTrue(toProvider.isEmpty)
        let op = toTunnel[0]
        XCTAssertEqual(op.server, "1.1.1.1")   // у srv-2 своего DNS нет — fallback
        XCTAssertEqual(op.detour, "srv-2")
    }

    func testDeadSelectionSwapsRoleToBlockBody() throws {
        let on = try builder(global: "direct",
                             apps: [AppRule(name: "a", path: "/a", serverID: "srv-1")])
            .buildJSON()
        let offBuilder = ConfigBuilder(
            servers: [ConfigBuilder.Endpoint(id: "srv-1", profile: try profile(1),
                                             enabled: false),
                      .init(id: "srv-2", profile: try profile(2, host: "203.0.113.2",
                                                              dns: false), enabled: true)],
            apps: [AppRule(name: "a", path: "/a", serverID: "srv-1")],
            gateway: "192.168.1.1", globalChoice: "direct")
        let off = try offBuilder.buildJSON()
        guard case .hot(let toTunnel, let toProvider) =
                ConfigBuilder.roleSwapPlan(appliedJSON: on, newJSON: off)
        else { return XCTFail("ожидался hot") }
        // block-тело — «безопасная» половина: до селекторов (тишина DNS раньше
        // ухода трафика, окну нечем течь)
        XCTAssertTrue(toProvider.isEmpty)
        let app = try XCTUnwrap(toTunnel.first { $0.tag == ConfigBuilder.dnsRoleApp(appIndex: 0) })
        XCTAssertEqual(app.server, "127.0.0.1")   // мёртвое тело: тишина, не провайдер
        XCTAssertEqual(app.serverPort, 53)
        XCTAssertEqual(app.detour, "block")
    }

    func testMixedPlanGroupsByDirection() throws {
        // одна заявка: global direct→srv-1 (роль в туннель) И список
        // srv-1→direct (роль к провайдеру) — группы не перемешиваются.
        // provider-половина списком: приложениям direct запрещён политикой
        // («мёртвый пин = block»), провайдерская роль бывает только у списка
        let a = try builder(global: "direct",
                            lists: [AddressRule(name: "L", domains: ["x.test"],
                                                serverID: "srv-1")]).buildJSON()
        let b = try builder(global: "srv-1",
                            lists: [AddressRule(name: "L", domains: ["x.test"],
                                                serverID: "direct")]).buildJSON()
        guard case .hot(let toTunnel, let toProvider) =
                ConfigBuilder.roleSwapPlan(appliedJSON: a, newJSON: b)
        else { return XCTFail("ожидался hot") }
        XCTAssertEqual(toTunnel.map(\.tag), [ConfigBuilder.dnsRoleFinal])
        XCTAssertEqual(toProvider.map(\.tag),
                       [ConfigBuilder.dnsRoleList(listIndex: 0)])
    }

    // MARK: требует рестарта (свап нечем)

    func testRoleSetDiffRequiresRestart() throws {
        let a = try builder(global: "direct",
                            apps: [AppRule(name: "a", path: "/a")]).buildJSON()
        let b = try builder(global: "direct",
                            apps: [AppRule(name: "a", path: "/a"),
                                   AppRule(name: "b", path: "/b")]).buildJSON()
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(appliedJSON: a, newJSON: b),
                       .requiresRestart)
        // и в обратную сторону (роль исчезает — в ядре останется висеть)
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(appliedJSON: b, newJSON: a),
                       .requiresRestart)
    }

    func testBrokenAppliedJSONRequiresRestart() throws {
        let b = try builder(global: "srv-1").buildJSON()
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(appliedJSON: "не json", newJSON: b),
                       .requiresRestart)
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(appliedJSON: "", newJSON: b),
                       .requiresRestart)
    }

    // MARK: applied-срез (демон хранит только его, F-6)

    func testRoleBodiesNilOnBrokenAndParsesGood() throws {
        XCTAssertNil(ConfigBuilder.roleBodies(of: ""))
        XCTAssertNil(ConfigBuilder.roleBodies(of: "{\"dns\": {}"))
        let json = try builder(global: "direct").buildJSON()
        let bodies = try XCTUnwrap(ConfigBuilder.roleBodies(of: json))
        XCTAssertTrue(bodies.keys.allSatisfy { $0.hasPrefix("role-") })
        // тот же срез как applied — unchanged (срез эквивалентен полному JSON
        // для планировщика: он и сравнивал только его)
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(applied: bodies, newJSON: json),
                       .unchanged)
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(applied: nil, newJSON: json),
                       .requiresRestart)
    }

    // MARK: payload

    func testPayloadJSONShape() throws {
        let a = try builder(global: "direct",
                            apps: [AppRule(name: "a", path: "/a", serverID: "srv-1")])
            .buildJSON()
        let offBuilder = ConfigBuilder(
            servers: [ConfigBuilder.Endpoint(id: "srv-1", profile: try profile(1),
                                             enabled: false),
                      .init(id: "srv-2", profile: try profile(2, host: "203.0.113.2",
                                                              dns: false), enabled: true)],
            apps: [AppRule(name: "a", path: "/a", serverID: "srv-1")],
            gateway: "192.168.1.1", globalChoice: "direct")
        let off = try offBuilder.buildJSON()
        guard case .hot(let toTunnel, _) =
                ConfigBuilder.roleSwapPlan(appliedJSON: a, newJSON: off)
        else { return XCTFail("ожидался hot") }
        let app = try XCTUnwrap(toTunnel.first { $0.tag == ConfigBuilder.dnsRoleApp(appIndex: 0) })
        let dict = try JSONSerialization.jsonObject(with: Data(app.payloadJSON.utf8))
            as? [String: Any]
        XCTAssertEqual(dict?["tag"] as? String, app.tag)
        XCTAssertEqual(dict?["type"] as? String, "udp")
        XCTAssertEqual(dict?["server"] as? String, "127.0.0.1")
        XCTAssertEqual(dict?["server_port"] as? Int, 53)
        XCTAssertEqual(dict?["detour"] as? String, "block")
        // direct-тело: без порта и detour
        let dirOp = DNSRoleSwapOp(tag: "role-x", type: "udp", server: "192.168.1.1",
                                  serverPort: nil, detour: nil)
        let dd = try JSONSerialization.jsonObject(with: Data(dirOp.payloadJSON.utf8))
            as? [String: Any]
        XCTAssertNil(dd?["server_port"])
        XCTAssertNil(dd?["detour"])
    }
}
