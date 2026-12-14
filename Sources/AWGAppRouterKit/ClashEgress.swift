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
/// Ключ join — ЛОКАЛЬНЫЙ конец сокета (lsof `lh:lp`), он же
/// `metadata.sourceIP:sourcePort` трекера: выход различается ПО СОЕДИНЕНИЮ
/// (приложению), а не по назначению. Два приложения к одному CDN IP:443
/// имеют разные chains, а обход карты ядра недетерминирован (sync.Map),
/// так что ключ «назначение:порт» давал бы last-wins и дрожание
/// классификации (finding F-1, ревью 03.12). Залипший сокет вне tun ядро
/// не видит вовсе ⇒ он мимо карты ⇒ fallback-эвристика сохраняет бейдж
/// LR-5 (finding F-2 там же).
///
/// Контракт сверен по нашему ядру (не по чужим докам):
/// vendor/amnezia-box experimental/clashapi/trafficontrol/tracker.go —
/// MarshalJSON (69–84): metadata.sourceIP (netip.Addr — всегда строчные
/// hex), sourcePort (F.ToString — ВСЕГДА строка), chains (теги от matched-
/// outbound вниз по группам, реверсом: для direct-приложения содержит
/// «direct»); Source — адрес приложения на tun-инбанде, т.е. ровно
/// локальный конец сокета из lsof (NewTCPTracker 121–168).
public enum ClashEgress {
    /// G-7 (ревью 1.3.0): IPv4-in-IPv6. netip в ядре печатает 4-in-6 как
    /// «::ffff:a.b.c.d» (spike 03.12: String/MarshalText не сокрощают), lsof
    /// на macOS иногда наоборот — v4-сокет на v6-ноде в этой же форме.
    /// Приводим адресную часть к канону и до join, и до эвристики.
    private static func normIP(_ ip: String) -> String {
        var s = ip.lowercased()
        if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
        return s
    }

    /// Минимальный срез lsof-строки, нужный подсчёту (парсинг lsof живёт
    /// в супервизоре; здесь — только классификация). Join — по lh:lp.
    public struct SockLine {
        public let tag: String   // селектор приложения (app-<i>)
        public let lh: String    // локальный адрес
        public let lp: String    // локальный порт
        public let rh: String    // адрес назначения (для fallback-логики вызывающего)
        public let rp: String    // порт назначения
        public init(tag: String, lh: String, lp: String, rh: String, rp: String) {
            self.tag = tag; self.lh = lh; self.lp = lp; self.rh = rh; self.rp = rp
        }
    }

    /// Тело ответа `GET /connections` → карта «локальный адрес:порт →
    /// прямой выход». nil/мусор/нет connections — пустая карта (молчаливый
    /// API не должен ломать подсчёт: вызывающий ляжет на прежнюю
    /// эвристику). Соединения без цепочки или без source в карту НЕ
    /// попадают: выход неизвестен, а не «сервер» (не врать в обе стороны).
    /// Ключи в нижнем регистре: netip печатает hex строчными, lsof —
    /// заглавными, v6-join обязан сходиться (F-7).
    public static func egressMap(_ body: String?) -> [String: Bool] {
        guard let body, let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let conns = obj["connections"] as? [[String: Any]] else { return [:] }
        var res: [String: Bool] = [:]
        for c in conns {
            guard let meta = c["metadata"] as? [String: Any],
                  let ip = meta["sourceIP"] as? String, !ip.isEmpty,
                  let chains = c["chains"] as? [String], !chains.isEmpty else { continue }
            // наше ядро отдаёт порт строкой (F.ToString), чужие ветки —
            // числом; ключ обязан совпадать с форматом lsof «ip:порт»
            let port: String
            if let p = meta["sourcePort"] as? String { port = p }
            else if let p = meta["sourcePort"] as? NSNumber { port = p.stringValue }
            else { continue }
            res["\(normIP(ip)):\(port)"] = chains.contains("direct")
        }
        return res
    }

    /// Подчёт сокетов по true-выходу: сокет найден в карте по своему
    /// локальному концу — верим карте; нет (залип вне tun, закрылся между
    /// опросами, API молчит) — прежняя эвристика по локальному адресу.
    ///
    /// 'directTags' — теги, отправленные «Напрямую» (желаемый или фактический
    /// выбор селектора; тот же набор, по которому UI рисует строку «напрямую
    /// по вашему выбору»). Для них сокет, которого ядро НЕ знает, туннельным
    /// не считается: ядро не туннелирует то, чего нет в его трекере, — такой
    /// сокет либо открыт до рестарта ядра и уже мёртв, либо закрылся между
    /// опросами. Раньше эвристика 'lh == tunIP' рисовала на direct-приложении
    /// «⚠ N в туннеле» на несколько секунд после включения правила (живой
    /// случай 11.12: qBittorrent, «● 3 напрямую · ⚠ 1 в туннеле», при этом
    /// все его соединения в логе ядра шли через outbound/direct). Сокет,
    /// найденный в карте с цепочкой без 'direct', остаётся туннельным — это
    /// настоящий трафик в туннеле, и он по-прежнему подсвечивается.
    public static func tally(_ lines: [SockLine], egress: [String: Bool],
                             tunIP: String,
                             directTags: Set<String> = []) -> [String: (direct: Int, tun: Int)] {
        var res: [String: (direct: Int, tun: Int)] = [:]
        for s in lines {
            var v = res[s.tag] ?? (0, 0)
            if let direct = egress["\(normIP(s.lh)):\(s.lp)"] {
                if direct { v.direct += 1 } else { v.tun += 1 }
            } else if !tunIP.isEmpty, normIP(s.lh) == normIP(tunIP),
                      !directTags.contains(s.tag) {
                v.tun += 1
            } else {
                v.direct += 1
            }
            res[s.tag] = v
        }
        return res
    }
}
