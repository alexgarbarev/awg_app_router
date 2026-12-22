import Foundation

/// Настоящий выход соединений приложения (LR-42, 03.12).
///
/// Почему нельзя считать по lsof: при живой защите sing-box auto_route
/// забирает ВЕСЬ IPv4 в tun (0/1 + 128.0/1), ядро делает bind от tun-
/// интерфейса ДО того, как ядро же решит по процессу «туннель/напрямую».
/// Поэтому ЛЮБОЙ established-сокет выглядит «туннельным» (локальный адрес
/// = tun IP), и прежняя эвристика `lh == tunIP ⇒ туннель` для direct-
/// приложений систематически врёт (живой опыт: curl вышел домашним IP, а
/// сокет сидел на tun).
///
/// Источник истины — clash API ядра: `GET /connections` отдаёт на каждое
/// соединение метаданные и `chains` — фактическую цепочку outbounds.
/// Цепочка содержит тег «direct» ⇒ трафик выведен наружу, иначе — через
/// сервер.
///
/// Ключ join — ПРОТОКОЛ + ЛОКАЛЬНЫЙ конец сокета (lsof `proto|lh:lp`), он же
/// `metadata.network` + `sourceIP:sourcePort` трекера: выход различается ПО
/// СОЕДИНЕНИЮ (приложению), а не по назначению. Два приложения к одному CDN
/// IP:443 имеют разные chains, а обход карты ядра недетерминирован
/// (sync.Map), так что ключ «назначение:порт» давал бы last-wins и дрожание
/// классификации (finding F-1, ревью 03.12). Протокол в ключе обязателен:
/// TCP и UDP на macOS — независимые портовые пространства и легально делят
/// один `tunIP:порт` (C-1 аудита 14.12), а без него сокет получал цепочку
/// чужого протокола. Залипший сокет вне tun ядро не видит вовсе ⇒ он мимо
/// карты ⇒ fallback-эвристика сохраняет бейдж LR-5 (finding F-2 там же).
///
/// Контракт сверен по нашему ядру (не по чужим докам):
/// vendor/amnezia-box experimental/clashapi/trafficontrol/tracker.go —
/// MarshalJSON (40–86): metadata.network («tcp»/«udp»), metadata.sourceIP
/// (netip.Addr — всегда строчные hex), sourcePort (F.ToString — ВСЕГДА
/// строка), chains (теги от matched-outbound вниз по группам, реверсом: для
/// direct-приложения содержит «direct»); Source — адрес приложения на
/// tun-инбанде, т.е. ровно локальный конец сокета из lsof (NewTCPTracker
/// 121–170).
public enum ClashEgress {
    /// G-7 (ревью 1.3.0): IPv4-in-IPv6. netip в ядре печатает 4-in-6 как
    /// «::ffff:a.b.c.d» (spike 03.12: String/MarshalText не сокрощают), lsof
    /// на macOS иногда наоборот — v4-сокет на v6-ноде в этой же форме.
    /// Приводим адресную часть к канону и до join, и до эвристики.
    private static func normIP(_ ip: String) -> String {
        var s = ip.lowercased()
        if s.hasPrefix("[") { s.removeFirst() }
        if s.hasSuffix("]") { s.removeLast() }
        if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
        return s
    }

    /// Единственный конструктор ключа join `proto|lh:lp` (C-1/F-1 ревью 03.12,
    /// F-3 ревью 23.12): карта ядра, tally и диагностика супервизора обязаны
    /// собирать его здесь — разошедшиеся конструкторы молча рождают ложные
    /// «без ключа в карте» на v6-mapped адресах (ключи — в нижнем регистре:
    /// netip печатает hex строчными, lsof — заглавными, F-7).
    public static func socketKey(proto: String, lh: String, lp: String) -> String {
        "\(proto.lowercased())|\(normIP(lh)):\(lp)"
    }

    /// Минимальный срез lsof-строки, нужный подсчёту (парсинг lsof живёт
    /// в супервизоре; здесь — только классификация). Join — по
    /// `proto|lh:lp`: TCP и UDP на macOS имеют независимые портовые
    /// пространства и могут делить один `tunIP:порт`, а порядок соединений
    /// в ответе ядра недетерминирован (sync.Map) — без протокола в ключе
    /// сокет получал цепочку чужого протокола (C-1 аудита 14.12).
    public struct SockLine {
        public let tag: String   // селектор приложения (app-<i>)
        public let proto: String // "tcp" | "udp" (lsof)
        public let lh: String    // локальный адрес
        public let lp: String    // локальный порт
        public let rh: String    // адрес назначения (для fallback-логики вызывающего)
        public let rp: String    // порт назначения
        public init(tag: String, proto: String, lh: String, lp: String,
                    rh: String, rp: String) {
            self.tag = tag; self.proto = proto
            self.lh = lh; self.lp = lp; self.rh = rh; self.rp = rp
        }
    }

    /// Ответ `GET /connections`: `responded` отделяет «API ответил и
    /// соединений нет» от «API молчит» — только в первом случае отсутствие
    /// ключа означает «ядро это соединение не несёт» (C-2 аудита 14.12).
    public struct Egress {
        public let responded: Bool
        /// «<proto>|<норм-ip>:<порт>» → цепочка содержит direct
        public let bySocket: [String: Bool]
        public init(responded: Bool, bySocket: [String: Bool]) {
            self.responded = responded; self.bySocket = bySocket
        }
        public static let silent = Egress(responded: false, bySocket: [:])
    }

    /// Тело ответа `GET /connections` → карта «протокол + локальный конец →
    /// прямой выход» + признак ответившего API. nil/мусор/нет connections —
    /// silent (молчаливый API не должен ломать подсчёт: вызывающий ляжет на
    /// прежнюю эвристику). Соединения без цепочки, без source или без
    /// `metadata.network` в карту НЕ попадают: выход неизвестен, а не
    /// «сервер» (не врать в обе стороны); наше ядро network шлёт всегда.
    /// Ключи в нижнем регистре: netip печатает hex строчными, lsof —
    /// заглавными, v6-join обязан сходиться (F-7).
    public static func egressMap(_ body: String?) -> Egress {
        guard let body, let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let conns = obj["connections"] as? [[String: Any]] else { return .silent }
        var res: [String: Bool] = [:]
        for c in conns {
            guard let meta = c["metadata"] as? [String: Any],
                  let proto = meta["network"] as? String, !proto.isEmpty,
                  let ip = meta["sourceIP"] as? String, !ip.isEmpty,
                  let chains = c["chains"] as? [String], !chains.isEmpty else { continue }
            // наше ядро отдаёт порт строкой (F.ToString), чужие ветки —
            // числом; ключ обязан совпадать с форматом lsof «ip:порт»
            let port: String
            if let p = meta["sourcePort"] as? String { port = p }
            else if let p = meta["sourcePort"] as? NSNumber { port = p.stringValue }
            else { continue }
            res[socketKey(proto: proto, lh: ip, lp: port)] = chains.contains("direct")
        }
        return Egress(responded: true, bySocket: res)
    }

    /// Подсчёт сокетов по true-выходу.
    ///
    /// Сокет найден в карте по (протокол, локальный конец) — верим карте.
    /// Не найден:
    ///   • локальный адрес ≠ tun — залипший direct (эвристика LR-5) ⇒ direct;
    ///   • локальный адрес = tun, приложение «Напрямую» ⇒ direct: ядро не
    ///     туннелирует то, чего нет в его трекере (живой случай 11.12:
    ///     qBittorrent, сокет открыт до рестарта ядра);
    ///   • локальный адрес = tun, приложение НЕ «Напрямую», API ответил ⇒
    ///     состояние неизвестно (idle-UDP-трекер протух по таймауту, сокет
    ///     закрылся между lsof и API): не пишем ни «туннель», ни «напрямую»;
    ///   • локальный адрес = tun, API молчит ⇒ прежняя консервативная
    ///     эвристика «туннель» (как до LR-42).
    ///
    /// 'directTags' — теги, отправленные «Напрямую» (желаемый или фактический
    /// выбор селектора; тот же набор, по которому UI рисует строку «напрямую
    /// по вашему выбору»). Сокет, найденный в карте с цепочкой без 'direct',
    /// остаётся туннельным — настоящий трафик не прячется.
    public static func tally(_ lines: [SockLine], egress: [String: Bool],
                             tunIP: String,
                             directTags: Set<String> = [],
                             apiResponded: Bool = false)
        -> [String: (direct: Int, tun: Int)] {
        var res: [String: (direct: Int, tun: Int)] = [:]
        for s in lines {
            var v = res[s.tag] ?? (0, 0)
            var counted = true
            if let direct = egress[socketKey(proto: s.proto, lh: s.lh, lp: s.lp)] {
                if direct { v.direct += 1 } else { v.tun += 1 }
            } else if !tunIP.isEmpty, normIP(s.lh) == normIP(tunIP) {
                if directTags.contains(s.tag) {
                    v.direct += 1
                } else if !apiResponded {
                    v.tun += 1
                } else {
                    counted = false
                }
            } else {
                v.direct += 1
            }
            if counted { res[s.tag] = v }
        }
        return res
    }
}
