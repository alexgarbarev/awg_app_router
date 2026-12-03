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
}
