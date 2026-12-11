import XCTest
@testable import AWGAppRouterKit

/// Прогон сгенерированных конфигов через НАСТОЯЩЕЕ ядро (`awgapprouter-box
/// check`) — golden-валидация формы DNS v2: имя поля independent_cache,
/// server_port, detour «block», роли в servers, ссылки final/rules. Юнит-тесты
/// сверяют словарь, ядро подтверждает, что словарь — валидный sing-box конфиг.
/// Туннель/сокетов check не открывает — root не нужен.
final class ConfigCoreCheckTests: XCTestCase {

    private var boxPath: String? {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/AWGAppRouterKitTests/
            .deletingLastPathComponent()   // Tests/
            .deletingLastPathComponent()   // repo root
        // сначала собранное ядро репозитория (scripts/build-core.sh), затем
        // установленное: golden-валидация не должна молчать на машине, где ядро
        // уже стоит в /usr/local/lib/awgapprouter (check сокетов не открывает)
        let candidates = [repo.appendingPathComponent("bin/awgapprouter-box").path,
                          Paths.boxBinary]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func conf(priv: String, host: String, dns: Bool) -> String {
        """
        [Interface]
        PrivateKey = \(priv)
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

    private func check(_ json: String) throws -> String? {
        guard let box = boxPath else {
            throw XCTSkip("нет ядра: ни bin/awgapprouter-box, ни установленного в /usr/local/lib/awgapprouter — golden-валидация ядром пропущена")
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("awg-conf-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try json.write(to: dir.appendingPathComponent("config.json"), atomically: true,
                       encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: box)
        p.arguments = ["check", "-C", dir.path, "-D", dir.path]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = err
        try p.run()
        // watchdog-правило проекта: читаем pipe ДО wait
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        return p.terminationStatus == 0 ? nil : "ядро отвергло конфиг: \(out)"
    }

    private func matrix() throws -> [(String, ConfigBuilder)] {
        let p1 = try ConfParser.parse(text: conf(priv: "rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=",
                                                 host: "203.0.113.1", dns: true), name: "s1")
        let p2 = try ConfParser.parse(text: conf(priv: "rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=",
                                                 host: "203.0.113.2", dns: false), name: "s2")
        let p3 = try ConfParser.parse(text: conf(priv: "rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=",
                                                 host: "203.0.113.3", dns: false)
                                        .replacingOccurrences(of: "MTU = 1420",
                                                              with: "DNS = ns.example.com\nMTU = 1420"),
                                      name: "s3")
        let apps = [
            AppRule(name: "Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                    bundlePath: "/Applications/Google Chrome.app"),
            AppRule(name: "cla", path: "/opt/homebrew/bin/cla", isCLI: true, serverID: "srv-2"),
        ]
        let both = [ConfigBuilder.Endpoint(id: "srv-1", profile: p1, enabled: true),
                    ConfigBuilder.Endpoint(id: "srv-2", profile: p2, enabled: true)]
        let off2 = [ConfigBuilder.Endpoint(id: "srv-1", profile: p1, enabled: true),
                    ConfigBuilder.Endpoint(id: "srv-2", profile: p2, enabled: false)]
        let junkDNS = [ConfigBuilder.Endpoint(id: "srv-1", profile: p3, enabled: true)]
        return [
            ("direct+оба сервера", ConfigBuilder(servers: both, apps: apps, gateway: "192.168.1.1")),
            ("туннель srv-1", ConfigBuilder(servers: both, apps: apps, gateway: "192.168.1.1",
                                            globalChoice: "srv-1")),
            ("туннель на выключенный (block-роли)",
             ConfigBuilder(servers: off2, apps: apps, gateway: "192.168.1.1",
                           globalChoice: "srv-2")),
            ("без серверов (prison)", ConfigBuilder(servers: [], apps: apps,
                                                    gateway: "192.168.1.1")),
            ("нет приложений", ConfigBuilder(servers: both, apps: [], gateway: "192.168.1.1",
                                             globalChoice: "srv-2")),
            // hostname в DNS= профиля (ядро такое не принимает) → fallback обязан
            // дать валидный 1.1.1.1
            ("мусорный DNS=hostname", ConfigBuilder(servers: junkDNS, apps: [],
                                                    gateway: "192.168.1.1",
                                                    globalChoice: "srv-1")),
            // шаг ④: списки (домены+cidr на сервер, cidr на direct, мёртвый пин);
            // мусор в cidr/домене — ядро обязан принять (фильтр обязателен)
            ("списки", ConfigBuilder(servers: both, apps: apps,
                                     lists: [AddressRule(name: "L1",
                                                         domains: ["*.openai.example", "Corp.Example", " *.bad.example "],
                                                         cidrs: ["198.51.100.0/24", "10.0/8", "nnn",
                                                                 "1.2.3.0/08"],
                                                         serverID: "srv-1"),
                                             AddressRule(name: "L2", domains: [],
                                                         cidrs: ["203.0.113.128/25"],
                                                         serverID: "direct"),
                                             AddressRule(name: "L3", domains: ["dead.example"],
                                                         serverID: "srv-9")],
                                     gateway: "192.168.1.1")),
            // галочка перехвата DNS: fakeip-сервер, predefined, resolve,
            // cache_file — ядро обязано принять и этот конфиг (последний в
            // матрице: testHashIgnores... сверяет states[0] и states[1] по индексу)
            ("перехват DNS", ConfigBuilder(servers: both, apps: apps, gateway: "192.168.1.1",
                                           dnsIntercept: true)),
        ]
    }

    func testGeneratedConfigsAcceptedByCore() throws {
        for (name, b) in try matrix() {
            if let problem = try check(try b.buildJSON()) {
                XCTFail("\(name): \(problem)")
            }
        }
    }

    /// LR-43: маска (wildcard → анкоренный regex) обязана рождать конфиг,
    /// который принимает НАСТОЯЩЕЕ ядро. Отдельно от matrix, чтобы не
    /// сдвигать счётчики правил в других случаях. Покрывает и ручную запись
    /// с деревом (route + chain), и авто-запись рядом.
    func testManualMaskConfigAcceptedByCore() throws {
        let p1 = try ConfParser.parse(text: conf(priv: "rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=",
                                                 host: "203.0.113.1", dns: true), name: "s1")
        let apps = [
            // LR-43: CLI за симлинком, матчим каталог версий wildcard'ом
            AppRule(name: "claude", path: "/Users/u/.local/bin/claude",
                    includeChildren: false, isCLI: true, processTree: true,
                    pattern: "/Users/u/.local/share/claude/versions/*"),
            // рядом авто-запись — маска её не касается
            AppRule(name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari",
                    bundlePath: "/Applications/Safari.app"),
        ]
        let servers = [ConfigBuilder.Endpoint(id: "srv-1", profile: p1, enabled: true)]
        let b = ConfigBuilder(servers: servers, apps: apps, gateway: "192.168.1.1",
                              globalChoice: "srv-1")
        let json = try b.buildJSON()
        if let problem = try check(json) { XCTFail(problem) }
        // ядро приняло: маска скомпилировалась в анкоренный паттерн. В JSON
        // JSONSerialization экранирует и слэши («\/»), ищём с учётом этого
        XCTAssertTrue(json.contains(#"versions\/.*$""#),
                      "ожидан regex из маски в конфиге")
    }

    /// structuralHash по-прежнему ловит состав, игнорируя desired-тела ролей:
    /// direct и туннель на одном составе — равны.
    func testHashIgnoresRoleBodiesAcrossDesiredStates() throws {
        let states = try matrix()
        let jsonDirect = try states[0].1.buildJSON()
        let jsonTunnel = try states[1].1.buildJSON()
        if let problem = try check(jsonDirect) { return XCTFail(problem) }
        if let problem = try check(jsonTunnel) { return XCTFail(problem) }
        XCTAssertEqual(ConfigBuilder.structuralHash(of: jsonDirect),
                       ConfigBuilder.structuralHash(of: jsonTunnel),
                       "direct<->туннель hot даже глазами реального конфига")
        XCTAssertFalse(ConfigBuilder.structuralHash(of: jsonDirect)!
            .contains("\"tag\":\"role-"), "тела ролей обязаны выпадать из хэша")
    }
}
