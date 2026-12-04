import XCTest
import AWGAppRouterKit

/// LR-32: обезвреженный диагностический архив. Главный тест — на «ЧЕГО
/// НЕТ»: ключ, адрес сервера, api.secret, посещённые домены. Формат
/// сводок/маски зеркалит spike/diag-dump.sh (коллеги уже присылают его
/// вывод — разбор должен быть тем же)
final class LR32DiagnosticsBundleTests: XCTestCase {

    // MARK: маска IPv4

    func testMaskIPv4Basics() {
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("peer 10.20.30.40 ok"),
                       "peer [IP] ok")
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("gw 192.168.1.1 port 8443 on 192.168.1.1"),
                       "gw [IP] port 8443 on [IP]")
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("endpoint 203.0.113.7:51820up"),
                       "endpoint [IP]:51820up")
    }

    func testMaskIPv4LeavesNonAddresses() {
        // версия приложения, время, rc-числа — не адреса
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("v1.2.3 релиз"), "v1.2.3 релиз")
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("2026-12-03 17:22:33.456 rc=9"),
                       "2026-12-03 17:22:33.456 rc=9")
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("proto 18 gen=100500"),
                       "proto 18 gen=100500")
    }

    func testMaskIPv4Boundaries() {
        // \b как у perl-эталона: «1.2.3.4.5» → первые 4 октета ([IP].5)
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("seq 1.2.3.4.5"), "seq [IP].5")
        // IPv6 не трогаем (в наших логах его нет; скрипт тоже масит только v4)
        XCTAssertEqual(DiagnosticsBundle.maskIPv4("fe80::1%utun4"), "fe80::1%utun4")
    }

    // MARK: box-лог: только сетевая механика

    func testBoxLogExcerptKeepsMechanicsOnly() {
        let raw = """
        level=info msg=resolved example.com via dns
        time=... level=warning msg="endpoint/awg: dial [IP]:51820"
        level=info msg="udp bind" addr=...
        level=error msg=ERROR handshake failed
        level=debug msg="connection to secret-site.org"
        panic: something
        """
        let out = DiagnosticsBundle.boxLogExcerpt(raw)
        XCTAssertTrue(out.contains("endpoint/awg"), out)
        XCTAssertTrue(out.contains("udp bind"), out)
        XCTAssertTrue(out.contains("ERROR"), out)
        XCTAssertTrue(out.contains("panic"), out)
        XCTAssertFalse(out.contains("example.com"), "посещённый домен уехал в архив")
        XCTAssertFalse(out.contains("secret-site.org"), "посещённый домен уехал в архив")
    }

    // MARK: tail

    func testTailKeepsWholeLines() {
        let text = "AAAA\nBBBB\nCCCC\n"
        // бюджет ровно на последнюю строку: хвост «CCCC\n» цел — остаётся он;
        // обрезанная сверху строка выбрасывается (следующий бюджет)
        XCTAssertEqual(DiagnosticsBundle.tail(text, maxBytes: 5), "CCCC\n")
        XCTAssertEqual(DiagnosticsBundle.tail(text, maxBytes: 4), "")
        XCTAssertEqual(DiagnosticsBundle.tail(text, maxBytes: 6), "CCCC\n")
        XCTAssertEqual(DiagnosticsBundle.tail(text, maxBytes: 1000), text,
                       "короче бюджета — без изменений")
    }

    // MARK: сводки конфигурации (обезвреженные)

    func testServersSummaryNoKeysNoAddresses() {
        let srv = ServerSpec(id: "srv-1", name: "офис",
                             confText: """
                             [Interface]
                             PrivateKey = super-secret-key-abc
                             Address = 10.0.0.5/24
                             [Peer]
                             PublicKey = xyz
                             Endpoint = vpn.example.net:51820
                             """, enabled: true)
        let out = DiagnosticsBundle.serversSummary([srv])
        XCTAssertEqual(out, "name=офис enabled=true")
        for leak in ["super-secret-key", "Endpoint", "PublicKey", "vpn.example.net", "10.0.0.5"] {
            XCTAssertFalse(out.contains(leak), "протечка «\(leak)» в сводке серверов")
        }
    }

    func testListsSummaryCountsNotDomains() {
        let l = AddressRule(name: "OpenAI", domains: ["*.openai.com", "chatgpt.com"],
                            cidrs: ["203.0.113.0/24"], serverID: "srv-2", enabled: true)
        let out = DiagnosticsBundle.listsSummary([l])
        XCTAssertEqual(out, "OpenAI: enabled=true domains=2 cidrs=1 server=srv-2")
        XCTAssertFalse(out.contains("openai.com"), "домен протёк в сводку списков")
    }

    // MARK: зондовый CSV

    func testProbeRowAndSummary() {
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let r = DiagnosticsBundle.probeRow(ts, name: "direct-gstatic", exit: 0,
                                           latMs: "312", http: "204")
        XCTAssertEqual(r, "1700000000,direct-gstatic,0,312,204")
        let csv = DiagnosticsBundle.probeCSVHeader + "\n" + r + "\n"
            + DiagnosticsBundle.probeRow(ts, name: "tun:офис", exit: 90, latMs: "-", http: "FAIL") + "\n"
            + DiagnosticsBundle.probeRow(ts, name: "tun:офис", exit: 0, latMs: "120", http: "OK") + "\n"
        let sum = DiagnosticsBundle.probesSummary(csv: csv)
        // ok = http==OK или exit==0 (awk-эталон): direct по exit=0 тоже ok
        XCTAssertTrue(sum.contains("direct-gstatic: 1/1 успешных"), sum)
        XCTAssertTrue(sum.contains("tun:офис: 1/2 успешных"), sum)
        XCTAssertFalse(sum.contains("epoch"), "шапка не считается строкой")
    }

    func testParseDelay() {
        XCTAssertEqual(DiagnosticsBundle.parseDelay(json: "{\"delay\":42}"), 42)
        XCTAssertNil(DiagnosticsBundle.parseDelay(json: "{\"message\":\"timeout\"}"))
        XCTAssertNil(DiagnosticsBundle.parseDelay(json: nil))
        XCTAssertNil(DiagnosticsBundle.parseDelay(json: "<html>502"))
    }

    // MARK: именование и манифест

    func testDirNameFormat() {
        let n = DiagnosticsBundle.dirName(ts: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(n.hasPrefix("diag-"), n)
        let body = String(n.dropFirst(5))
        XCTAssertEqual(body.count, 15, "diag-yyyyMMdd-HHmmss: \(n)")
        XCTAssertNotNil(try? NSRegularExpression(pattern: "^[0-9]{8}-[0-9]{6}$")
            .firstMatch(in: body, range: NSRange(body.startIndex..., in: body)))
    }

    func testManifestExcludesSecrets() {
        for f in DiagnosticsBundle.includedFiles {
            let lower = f.lowercased()
            XCTAssertFalse(lower.contains("secret"), f)
            XCTAssertFalse(lower.contains("key"), f)
            XCTAssertFalse(lower.contains("config.json"), f)
            XCTAssertFalse(lower.contains("servers.json"), f)
            XCTAssertFalse(lower.contains("lists.json"), f)
        }
    }

    // MARK: снимок: подробные логи видны GUI только через него (LR-32)

    func testVerboseLoggingRoundTripAndOldJSON() throws {
        let s = DaemonState(verboseLogging: true)
        let data = try JSONEncoder().encode(s)
        XCTAssertEqual(try JSONDecoder().decode(DaemonState.self, from: data).verboseLogging,
                       true, "флаг доезжает round-trip")
        // снимок демона ДО поля — декодируется, false
        let old = #"{"generation":1,"bootID":"b","mode":"running"}"#
        XCTAssertFalse(try JSONDecoder().decode(DaemonState.self,
                                                from: Data(old.utf8)).verboseLogging)
        // fingerprint различает состояние (publishIfChanged не выбросит переключение)
        XCTAssertNotEqual(DaemonState(verboseLogging: true).fingerprint,
                          DaemonState(verboseLogging: false).fingerprint)
    }

    // MARK: - триаж прогона №7: единые гейты (G-1/G-3/G-4/G-11/G-17)

    func testSanitizedMasksEverySection() {
        // ни одна секция не уезжает голой: даже config-safe/probes/summary,
        // где генератор маску НЕ применял (G-3), после гейта без IPv4
        let sections: [(file: String, text: String)] = [
            ("config-safe.txt", "mode = running\nname=Офис 10.20.30.40 enabled=true\n"),
            ("probes.csv", "epoch,probe,curl_exit,lat_ms,http\n17,tun:A 192.0.2.7,0,12,OK\n"),
            ("summary.txt", "трактовка 198.51.100.1\n"),
            ("meta.txt", "уже маскировано: [IP]\n"),
        ]
        let out = DiagnosticsBundle.sanitized(sections)
        XCTAssertEqual(out.map(\.file), sections.map(\.file))
        for s in out {
            XCTAssertNil(s.text.range(of: #"\b\d{1,3}(\.\d{1,3}){3}\b"#, options: .regularExpression),
                         "секция \(s.file) уехала с незамаскированным IPv4")
            XCTAssertTrue(s.text.contains("[IP]"), "\(s.file): маска не применена вовсе")
        }
    }

    func testSanitizedDropsFilesOutsideManifest() {
        let out = DiagnosticsBundle.sanitized([
            ("config.json", "{\"api-secret\":...}"),
            ("meta.txt", "ok"),
        ])
        XCTAssertEqual(out.map(\.file), ["meta.txt"],
                       "файл вне манифеста обязан отсекаться на гейте")
    }

    func testMaskHostsKillsDomainsKeepsPorts() {
        let raw = "ERROR dial api.example.com:443 failed: no such host; peer 10.66.0.2; v1.2.3.4:53"
        let m = DiagnosticsBundle.maskIPv4(raw)
        let h = DiagnosticsBundle.maskHosts(m)
        XCTAssertFalse(h.contains("example.com"), "домен уехал в архив: \(h)")
        XCTAssertTrue(h.contains("[хост]:443"), "порт обязан пережить маску: \(h)")
        XCTAssertFalse(h.contains("10.66.0.2"),
                       "IPv4 срезан ещё maskIPv4 — до maskHosts голым не доходит")
        XCTAssertTrue(h.contains("[IP]"), h)
        XCTAssertTrue(h.contains("v1.2.3.4:53"),
                      "номер версии с буквенным префиксом не должен ни режется")
        // версии без букв (1.2.3) и слова без точек не режутся
        XCTAssertEqual(DiagnosticsBundle.maskHosts("amnezia-box 1.11.1 ok"),
                       "amnezia-box 1.11.1 ok")
    }

    func testPmsetSleepFilterIsAlternativeNotLiteral() {
        let lines = [
            "2026-12-03 02:00:00 +0300 Sleep     Entering Sleep State",
            "2026-12-03 02:05:00 +0300 DarkWake  DarkWake from Deep Idle",
            "2026-12-03 02:06:00 +0300 Wake      Wake from SMC",
            "2026-12-03 02:07:00 +0300 ClientDied networkd",
        ]
        let kept = DiagnosticsBundle.pmsetSleepFilter(lines)
        XCTAssertEqual(kept.count, 3, "G-1: литерал «sleep |wake |darkwake» резал всё, секция была мёртвой")
        XCTAssertFalse(kept.contains { $0.contains("ClientDied") })
    }

    func testPmsetFilterDropsProcessAssertionsKeepsKernel() {
        // D-2: процессные assertion-строки выдают список установленных
        // приложений; драйверные (Kernel Assertions) diagnostичны и безопасны
        let lines = [
            "2026-12-03 02:00:01 +0300 Assertions PID 512(com.vendor.VpnClient) "
                + "PreventUserIdleDisplaySleep",
            "2026-12-03 02:00:02 +0300 Assertions Kernel Assertions: 0x100 {Centauri-Camera} wake",
            "2026-12-03 02:00:03 +0300 Sleep Entering Sleep State due to Idle",
        ]
        let kept = DiagnosticsBundle.pmsetSleepFilter(lines)
        XCTAssertEqual(kept.count, 2, kept.joined(separator: " | "))
        XCTAssertFalse(kept.contains { $0.contains("VpnClient") },
                       "имя процесса уехало в архив")
    }

    func testMaskIPv6KillsAddressesKeepsTimes() {
        // D-1: v6-эндпоинт проходил maskIPv4/maskHosts насквозь
        let raw = "peer 2001:db8:85a3::8a2e:370:7334:51820 up 18:26:13; "
            + "fe80::1 link; v4 203.0.113.9 stay for maskIPv4; ver 11:22"
        let m = DiagnosticsBundle.maskIPv6(raw)
        XCTAssertFalse(m.contains("2001:db8"), m)
        XCTAssertFalse(m.contains("fe80::1"), m)
        XCTAssertTrue(m.contains("18:26:13"), "время лога не адрес: \(m)")
        XCTAssertTrue(m.contains("11:22"), "двухгруппник без букв — не адрес: \(m)")
        // гейт sanitized обязан тянуть обе версии
        let g = DiagnosticsBundle.sanitized([("summary.txt", "туннель dead:beef::1 упал")])
        XCTAssertEqual(g.first?.text, "туннель [IP] упал")
    }

    func testMaskKnownHostsCutsHistoricalLeak() {
        // живой архив 04.12: строки демона ДО фикса G-2 печатали hostname
        // эндпоинта в daemon-log (лог не ротируется апгрейдом) — гейт обязан
        // резать точные хосты текущего конфига, регистронезависимо, не трогая
        // короткие/безточечные токены и прочие слова
        let raw = "сервер srv-2: Ltyy2.N7Node.site не разрешился | домен сайта ltyy2.n7node.site | x host.site"
        let m = DiagnosticsBundle.maskKnownHosts(raw, hosts: ["ltyy2.n7node.site"])
        XCTAssertFalse(m.lowercased().contains("n7node.site"), m)
        XCTAssertEqual(m, "сервер srv-2: [хост] не разрешился | домен сайта [хост] | x host.site")
        // хосты-заглушки (ipv4-строки, «ab», «no-dot») не применяются вовсе
        XCTAssertEqual(DiagnosticsBundle.maskKnownHosts("192.0.2.1 ab", hosts: ["192.0.2.1", "ab", "nodot"]),
                       "192.0.2.1 ab")
        // границы доменной метки (прогон №9 G-3): префикс/подстрока не матчатся
        XCTAssertEqual(DiagnosticsBundle.maskKnownHosts("ms.ru xa.ruc host.site", hosts: ["s.ru", "a.ru"]),
                       "ms.ru xa.ruc host.site")
        // с портом и в скобках — настоящий эндпоинт всё равно режется
        XCTAssertEqual(DiagnosticsBundle.maskKnownHosts("(ltyy2.n7node.site:443)", hosts: ["ltyy2.n7node.site"]),
                       "([хост]:443)")
    }

    func testProbeRowSanitizesUserNames() {
        // G-11: имя сервера «А, Б\n1» ломало колонки CSV
        let row = DiagnosticsBundle.probeRow(Date(timeIntervalSince1970: 17),
                                            name: "tun:А, Б\n1", exit: 0, latMs: "5", http: "OK")
        XCTAssertEqual(row.split(separator: ",").count, 5, "лишние запятые в CSV: \(row)")
        XCTAssertFalse(row.contains("\n"))
        XCTAssertTrue(row.contains("А; Б 1"), row)
    }
}
