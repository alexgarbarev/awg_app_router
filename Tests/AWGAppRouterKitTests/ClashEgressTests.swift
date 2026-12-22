import XCTest
@testable import AWGAppRouterKit

/// LR-42 (03.12): при живой защите сокет ЛЮБОГО приложения в lsof сидит с
/// локальным адресом tun-интерфакса (bind до решения ядра), эвристика
/// `lh == tunIP ⇒ туннель` для direct-приложений систематически врёт.
/// Настоящий выход берём из clash API GET /connections: chains соединения.
///
/// Ф-1 (ревью 03.12): выход различается ПО СОЕДИНЕНИЮ, а не по назначению:
/// два приложения к одному CDN IP:443 имеют разные chains, а обход карты
/// ядра (sync.Map) недетерминирован — last-wins по «ip:порт назначения»
/// давал бы дрожание классификации. Ключ join — ЛОКАЛЬНЫЙ конец сокета
/// (lsof `lh:lp`) == `metadata.sourceIP:sourcePort` трекера ядра
/// (vendor/amnezia-box tracker.go:68–71: Source = адрес приложения на tun).
///
/// C-1 (аудит 14.12): TCP и UDP на macOS — независимые портовые
/// пространства и легально делят один `tunIP:порт`; ключ обязан включать
/// `metadata.network`, иначе last-wins отдаёт сокету цепочку чужого
/// протокола. C-2: отсутствие ключа при ОТВЕТИВШЕМ API означает «ядро это
/// соединение не несёт» (протухший idle-UDP-трекер), а не «туннель».
final class ClashEgressTests: XCTestCase {

    // MARK: - разбор тела /connections

    func testChainsMapToSourceEndpoint() {
        let body = """
        {"connections":[
          {"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"63324",
                       "destinationIP":"77.88.21.119","destinationPort":"443"},
           "chains":["direct"]},
          {"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"63310",
                       "destinationIP":"85.175.166.246","destinationPort":"443"},
           "chains":["app-4","srv-1"]},
          {"metadata":{"network":"udp","sourceIP":"10.8.1.4","sourcePort":"5353",
                       "destinationIP":"178.34.88.197","destinationPort":"443"},
           "chains":["direct"]}
        ],"uploadTotal":1,"downloadTotal":2}
        """
        let e = ClashEgress.egressMap(body)
        XCTAssertTrue(e.responded)
        XCTAssertEqual(e.bySocket["tcp|10.8.1.4:63324"], true)   // chains содержат direct ⇒ прямой выход
        XCTAssertEqual(e.bySocket["tcp|10.8.1.4:63310"], false)  // цепочка через сервер
        XCTAssertEqual(e.bySocket["udp|10.8.1.4:5353"], true)    // udp считается наравне
    }

    func testSameDestinationDifferentAppsDoNotCollide() {
        // ЯДРО F-1: direct-приложение и tun-приложение на ОДИН CDN IP:443.
        // По назначению ключи совпали бы и ответ победил бы случайный
        // (порядок sync.Map); по локальному концу — два честных разных ответа
        let body = """
        {"connections":[
          {"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"60001",
                       "destinationIP":"93.186.225.1","destinationPort":"443"},
           "chains":["direct"]},
          {"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"60002",
                       "destinationIP":"93.186.225.1","destinationPort":"443"},
           "chains":["app-0","srv-1"]}
        ]}
        """
        let e = ClashEgress.egressMap(body)
        XCTAssertEqual(e.bySocket.count, 2)
        XCTAssertEqual(e.bySocket["tcp|10.8.1.4:60001"], true)
        XCTAssertEqual(e.bySocket["tcp|10.8.1.4:60002"], false)
    }

    func testSameSourcePortDifferentProtocolsDoNotCollide() {
        // C-1 (аудит 14.12): TCP и UDP могут делить один tunIP:порт. Оба
        // трекера приходят в одном ответе, порядок недетерминирован; ключ
        // без протокола отдал бы одному сокету цепочку другого.
        let body = """
        {"connections":[
          {"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"52100",
                       "destinationIP":"1.2.3.4","destinationPort":"443"},
           "chains":["direct"]},
          {"metadata":{"network":"udp","sourceIP":"10.8.1.4","sourcePort":"52100",
                       "destinationIP":"1.2.3.4","destinationPort":"443"},
           "chains":["app-3","srv-1"]}
        ]}
        """
        let e = ClashEgress.egressMap(body)
        XCTAssertEqual(e.bySocket["tcp|10.8.1.4:52100"], true)
        XCTAssertEqual(e.bySocket["udp|10.8.1.4:52100"], false)
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-7", proto: "tcp", lh: "10.8.1.4", lp: "52100",
                  rh: "1.2.3.4", rp: "443"),
            .init(tag: "app-3", proto: "udp", lh: "10.8.1.4", lp: "52100",
                  rh: "1.2.3.4", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: e.bySocket, tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-7"]?.direct, 1)
        XCTAssertEqual(c["app-3"]?.tun, 1)
    }

    func testNumericPortAccepted() {
        // контракт нашего ядра — F.ToString (всегда строка), но чужие ветки
        // clash отдают числом; ключ обязан совпасть с форматом lsof «ip:порт»
        let body = """
        {"connections":[{"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":8443},
                         "chains":["srv-1"]}]}
        """
        XCTAssertEqual(ClashEgress.egressMap(body).bySocket, ["tcp|10.8.1.4:8443": false])
    }

    func testEmptyOrMissingChainsIsNotEgress() {
        // соединение без цепочки — не знаем выход, в карту НЕ идёт
        // (пусть решает fallback-эвристика, а не наша догадка)
        let body = """
        {"connections":[{"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"1","destinationIP":"1.2.3.4","destinationPort":"443"},"chains":[]},
                        {"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"2","destinationIP":"5.6.7.8","destinationPort":"443"}}]}
        """
        XCTAssertEqual(ClashEgress.egressMap(body).bySocket, [:])
    }

    func testMissingSourceIsNotEgress() {
        let body = """
        {"connections":[{"metadata":{"network":"tcp","destinationIP":"1.2.3.4","destinationPort":"443"},
                         "chains":["direct"]}]}
        """
        XCTAssertEqual(ClashEgress.egressMap(body).bySocket, [:])
    }

    func testMissingNetworkIsNotJoined() {
        // наше ядро network шлёт всегда; чужое/старое без network не джойним
        // (догадка о протоколе вернула бы коллизию C-1)
        let body = """
        {"connections":[{"metadata":{"sourceIP":"10.8.1.4","sourcePort":"7",
                          "destinationIP":"1.2.3.4","destinationPort":"443"},
                         "chains":["direct"]}]}
        """
        let e = ClashEgress.egressMap(body)
        XCTAssertTrue(e.responded, "API ответил — responded обязан быть true")
        XCTAssertEqual(e.bySocket, [:])
    }

    func testGarbageBodyIsEmptyMap() {
        XCTAssertEqual(ClashEgress.egressMap("").bySocket, [:])
        XCTAssertEqual(ClashEgress.egressMap("<html>500</html>").bySocket, [:])
        XCTAssertEqual(ClashEgress.egressMap("{}").bySocket, [:])
        XCTAssertEqual(ClashEgress.egressMap(#"{"connections":"нет"}"#).bySocket, [:])
        XCTAssertFalse(ClashEgress.egressMap("<html>500</html>").responded)
    }

    func testNoConnectionsKeyMeansSilentAPI() {
        // API не ответил вообще (clashRequest вернул nil) — вызывающий
        // обязан увидеть пустую карту и лечь на прежнюю эвристику
        let e = ClashEgress.egressMap(.none)
        XCTAssertFalse(e.responded)
        XCTAssertEqual(e.bySocket, [:])
    }

    func testEmptyConnectionsMeansResponded() {
        // API ответил, соединений нет: отсутствие ключа теперь авторитетно
        let e = ClashEgress.egressMap(#"{"connections":[]}"#)
        XCTAssertTrue(e.responded)
        XCTAssertEqual(e.bySocket, [:])
    }

    // MARK: - tally: подсчёт по истинному выходу

    func testDirectAppThroughTunCountsDirect() {
        // Живой свидетель LR-42: сокет с локальным адресом tun IP, но ядро
        // вывело его напрямую (chains=["direct"]) ⇒ считаем ПРЯМЫМ
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-4", proto: "tcp", lh: "10.8.1.4", lp: "63324",
                  rh: "77.88.21.119", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: ["tcp|10.8.1.4:63324": true],
                                  tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-4"]?.direct, 1)
        XCTAssertEqual(c["app-4"]?.tun, 0)
    }

    func testServerChainCountsTun() {
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-0", proto: "tcp", lh: "10.8.1.4", lp: "61000",
                  rh: "85.175.166.246", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: ["tcp|10.8.1.4:61000": false],
                                  tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-0"]?.tun, 1)
        XCTAssertEqual(c["app-0"]?.direct, 0)
    }

    func testStickySocketStaysDirectDespiteTunTrackerOnSameDest() {
        // Ф-2 (ревью 03.12): залипший сокет tun-приложения ФИЗИЧЕСКИ вне tun
        // (lh — адрес физ. интерфейса). У того же приложения есть живой
        // tun-трекер к ТОМУ ЖЕ назначению (keep-alive). Подсчёт по назначению
        // скрыл бы утечку («tun» из чужого трекера); join по локальному концу
        // не находит залипший сокет в карте ⇒ эвристика ⇒ direct, бейдж LR-5
        // «⚠ мимо туннеля» жив
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-0", proto: "tcp", lh: "192.168.1.10", lp: "51000",
                  rh: "93.186.225.1", rp: "443"), // залипший
            .init(tag: "app-0", proto: "tcp", lh: "10.8.1.4", lp: "51001",
                  rh: "93.186.225.1", rp: "443"), // свежий, через ядро
        ]
        let c = ClashEgress.tally(lines, egress: ["tcp|10.8.1.4:51001": false],
                                  tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-0"]?.direct, 1)
        XCTAssertEqual(c["app-0"]?.tun, 1)
    }

    func testUnknownSocketFallsBackToHeuristicWhenApiSilent() {
        // API молчит — мы не знаем, что ядро несёт: behave как до LR-42,
        // tun по локальному адресу, физический — direct
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-1", proto: "tcp", lh: "10.8.1.4", lp: "1",
                  rh: "9.9.9.9", rp: "443"),
            .init(tag: "app-1", proto: "tcp", lh: "192.168.1.10", lp: "2",
                  rh: "9.9.9.9", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: [:], tunIP: "10.8.1.4",
                                  apiResponded: false)
        XCTAssertEqual(c["app-1"]?.tun, 1)
        XCTAssertEqual(c["app-1"]?.direct, 1)
    }

    func testUnknownSocketIsSkippedWhenApiResponded() {
        // C-2 (аудит 14.12): idle-QUIC выпал из трекера по таймауту (30 с),
        // сокет жив с локальным адресом tun. API ответил ⇒ ядро это
        // соединение не несёт: не «туннель» (ложный ⚠) и не «напрямую».
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-2", proto: "udp", lh: "10.8.1.4", lp: "53000",
                  rh: "1.2.3.4", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: [:], tunIP: "10.8.1.4",
                                  apiResponded: true)
        XCTAssertNil(c["app-2"], "неизвестный сокет не должен попадать ни в tun, ни в direct")
    }

    // MARK: - 11.12: неизвестный ядру сокет приложения «Напрямую» — не туннель

    func testUnknownSocketOfDirectAppIsDirect() {
        // Живой случай 11.12 (qBittorrent): правило «Напрямую» включили, ядро
        // перезапустилось. Сокет, открытый до рестарта, ещё жив в системе, но
        // новое ядро его не знает; при живой защите его локальный адрес —
        // адрес tun. Прежняя эвристика lh==tunIP рисовала «⚠ 1 в туннеле»,
        // хотя трафик шёл outbound/direct. Ядро не туннелирует то, чего нет
        // в его трекере ⇒ direct.
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-7", proto: "tcp", lh: "10.8.1.4", lp: "52000",
                  rh: "93.186.225.1", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: [:], tunIP: "10.8.1.4",
                                  directTags: ["app-7"], apiResponded: true)
        XCTAssertEqual(c["app-7"]?.direct, 1)
        XCTAssertEqual(c["app-7"]?.tun, 0)
    }

    func testKnownTunnelChainBeatsDirectTag() {
        // карта /connections — авторитет: цепочка без direct ⇒ настоящий
        // туннель, даже у приложения, отправленного «Напрямую» (селектор ещё
        // не переключился). Прятать такой трафик нельзя.
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-7", proto: "tcp", lh: "10.8.1.4", lp: "52001",
                  rh: "1.2.3.4", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: ["tcp|10.8.1.4:52001": false],
                                  tunIP: "10.8.1.4", directTags: ["app-7"])
        XCTAssertEqual(c["app-7"]?.tun, 1)
        XCTAssertEqual(c["app-7"]?.direct, 0)
    }

    func testDirectTagDoesNotHideTunnelAppUnknownSocketWhenApiSilent() {
        // набор direct-тегов не глушит эвристику у чужих приложений, пока
        // API молчит: у туннельного приложения неизвестный сокет на tun IP
        // по-прежнему считается туннельным (прежняя консервативная оценка)
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-1", proto: "tcp", lh: "10.8.1.4", lp: "52002",
                  rh: "1.2.3.4", rp: "443"),
            .init(tag: "app-2", proto: "tcp", lh: "10.8.1.4", lp: "52003",
                  rh: "1.2.3.4", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: [:], tunIP: "10.8.1.4",
                                  directTags: ["app-1"])
        XCTAssertEqual(c["app-1"]?.direct, 1)
        XCTAssertEqual(c["app-2"]?.tun, 1)
    }

    func testTunnelAppUnknownSocketIsSkippedWhenApiResponded() {
        // тот же набор, но API ответил: неизвестный сокет туннельного
        // приложения — не туннель (C-2); direct-тег по-прежнему direct
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-1", proto: "tcp", lh: "10.8.1.4", lp: "52002",
                  rh: "1.2.3.4", rp: "443"),
            .init(tag: "app-2", proto: "tcp", lh: "10.8.1.4", lp: "52003",
                  rh: "1.2.3.4", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: [:], tunIP: "10.8.1.4",
                                  directTags: ["app-1"], apiResponded: true)
        XCTAssertEqual(c["app-1"]?.direct, 1)
        XCTAssertNil(c["app-2"])
    }

    func testSocketKeyIsSingleSourceOfJoin() {
        // F-3 (ревью 23.12): диагностика logConnCounts строила ключ из сырого
        // lh без normIP — v6-mapped сокет печатался «без ключа в карте», хотя
        // tally его успешно сматчил (ложный «подозрительный» срез раз в 60 с).
        // Ключ обязан собираться ОДНОЙ функцией со всех сторон join.
        XCTAssertEqual(ClashEgress.socketKey(proto: "TCP", lh: "::FFFF:10.8.1.4", lp: "52100"),
                       "tcp|10.8.1.4:52100")
        XCTAssertEqual(ClashEgress.socketKey(proto: "udp", lh: "[::ffff:10.8.1.4]", lp: "53"),
                       "udp|10.8.1.4:53")   // скобки lsof — тоже канон
        XCTAssertEqual(ClashEgress.socketKey(proto: "tcp", lh: "FD00::5", lp: "63000"),
                       "tcp|fd00::5:63000")
        // и ключ строки, и ключ карты сходятся: засчитанный tally сокет никогда
        // не должен попадать в unmatched-диагностику
        let e = ClashEgress.egressMap("""
        {"connections":[{"metadata":{"network":"tcp","sourceIP":"::ffff:10.8.1.4",
                       "sourcePort":"52100"},"chains":["direct"]}]}
        """)
        let line = ClashEgress.SockLine(tag: "app-1", proto: "TCP", lh: "::FFFF:10.8.1.4",
                                        lp: "52100", rh: "1.1.1.1", rp: "443")
        XCTAssertEqual(e.bySocket[ClashEgress.socketKey(proto: line.proto, lh: line.lh,
                                                        lp: line.lp)], true)
    }

    func testIPv6JoinIsCaseInsensitive() {
        // F-7 (ревью 03.12): netip в ядре печатает hex строчными, lsof —
        // ЗАГЛАВНЫМИ; без нормализации join на v6 молча no-op
        let body = """
        {"connections":[{"metadata":{"network":"tcp","sourceIP":"FD00::5","sourcePort":"63000",
                       "destinationIP":"2001:67C:2C:600::80","destinationPort":"443"},
                         "chains":["direct"]}]}
        """
        let e = ClashEgress.egressMap(body)
        XCTAssertEqual(e.bySocket["tcp|fd00::5:63000"], true)
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-2", proto: "tcp", lh: "FD00::5", lp: "63000",
                  rh: "2001:67C:2C:600::80", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: e.bySocket, tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-2"]?.direct, 1)  // карта, а не эвристика по tunIP
        XCTAssertEqual(c["app-2"]?.tun, 0)
    }

    // MARK: - IPv4-in-IPv6 (G-7 ревью 1.3.0): netip печатает 4-in-6 как
    // "::ffff:a.b.c.d" (spike на Go 1.х 03.12: Is4In6 → String/MarshalText
    // НЕ сокрощаются), lsof — обычный v4. Без нормализации join молча
    // рассыпается в обе стороны и возвращает ложные ⠂ по эвристике.

    func testMappedTrackerJoinsPlainLsof() {
        let body = """
        {"connections":[{"metadata":{"network":"tcp","sourceIP":"::ffff:10.8.1.4","sourcePort":"54321",
                       "destinationIP":"1.2.3.4","destinationPort":"443"},
                         "chains":["direct"]}]}
        """
        let e = ClashEgress.egressMap(body)
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-0", proto: "tcp", lh: "10.8.1.4", lp: "54321",
                  rh: "1.2.3.4", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: e.bySocket, tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-0"]?.direct, 1, "карта обязана сойтись, а не отдавать эвристике")
        XCTAssertEqual(c["app-0"]?.tun, 0)
    }

    func testPlainTrackerJoinsMappedLsof() {
        // симметрия: macOS lsof на v6-ноде печатает v4-сокет как [::ffff:…]
        let body = """
        {"connections":[{"metadata":{"network":"tcp","sourceIP":"10.8.1.4","sourcePort":"54321",
                       "destinationIP":"1.2.3.4","destinationPort":"443"},
                         "chains":["MY-SERVER"]}]}
        """
        let e = ClashEgress.egressMap(body)
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-1", proto: "tcp", lh: "::ffff:10.8.1.4", lp: "54321",
                  rh: "1.2.3.4", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: e.bySocket, tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-1"]?.tun, 1, "цепочка без direct — туннель, по карте")
        XCTAssertEqual(c["app-1"]?.direct, 0)
    }

    func testHeuristicFallbackNormalizesMappedLsof() {
        // залипший сокет вне карты, API молчит: эвристика lh==tunIP обязана
        // сработать и когда lsof принёс "::ffff:" форму
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-4", proto: "tcp", lh: "::FFFF:10.8.1.4", lp: "9",
                  rh: "9.9.9.9", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: [:], tunIP: "10.8.1.4")
        XCTAssertEqual(c["app-4"]?.tun, 1)
        XCTAssertEqual(c["app-4"]?.direct, 0)
    }

    func testEmptyTunIPIslandsEverythingToDirect() {
        // туннель не поднят (tunIP пустой): неизвестные — direct, как раньше;
        // известные по карте — по карте
        let lines: [ClashEgress.SockLine] = [
            .init(tag: "app-3", proto: "tcp", lh: "10.8.1.4", lp: "9",
                  rh: "1.1.1.1", rp: "443"),
            .init(tag: "app-3", proto: "tcp", lh: "10.8.1.4", lp: "8",
                  rh: "2.2.2.2", rp: "443"),
        ]
        let c = ClashEgress.tally(lines, egress: ["tcp|10.8.1.4:8": false],
                                  tunIP: "")
        XCTAssertEqual(c["app-3"]?.direct, 1)  // порт 9 — неизвестен, tunIP пуст ⇒ direct
        XCTAssertEqual(c["app-3"]?.tun, 1)     // порт 8 — карта сказала сервер
    }

    func testEmptyLinesEmptyResult() {
        XCTAssertTrue(ClashEgress.tally([], egress: ["tcp|10.8.1.4:443": true],
                                        tunIP: "10.8.1.4").isEmpty)
    }
}
