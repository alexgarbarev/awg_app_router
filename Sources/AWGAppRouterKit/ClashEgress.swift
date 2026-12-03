import Foundation

/// Настоящий выход соединений приложения (LR-42, 03.12).
///
/// Почему нельзя считать по lsof: при живой защите sing-box auto_route
/// забирает ВЕСЬ IPv4 в tun (0/1 + 128.0/1), ядро делает bind от tun-
/// интерфейса ДО того, как ядро же решит по процессу «туннель/напрямую».
/// Поэтому ЛЮБОЙ established-сокет выглядит «туннельным» (локальный адрес
/// = tun IP), и прежняя эвристика `lh == tunIP ⇒ туннель` для direct-
/// приложений систематически врёт (живой опыт: curl вышел домашним IP, а
/// сокет сидел на 10.8.1.4).
///
/// Источник истины — clash API ядра: `GET /connections` отдаёт на каждое
/// соединение метаданные (destinationIP/Port) и `chains` — фактическую
/// цепочку outbounds. Цепочка содержит тег «direct» ⇒ трафик выведен
/// наружу, иначе — через сервер.
/// Контракт сверен по нашему ядру (не по чужим докам):
/// vendor/amnezia-box experimental/clashapi/trafficontrol/tracker.go —
/// MarshalJSON: metadata.destinationIP (netip.Addr), destinationPort
/// (F.ToString — ВСЕГДА строка), chains (теги от matched-outbound вниз по
/// группам, реверсом: для direct-приложения содержит «direct»).
public enum ClashEgress {
    /// Минимальный срез lsof-строки, нужный подсчёту (парсинг lsof живёт
    /// в супервизоре; здесь — только классификация).
    public struct SockLine {
        public let tag: String   // селектор приложения (app-<i>)
        public let lh: String    // локальный адрес
        public let lp: String    // локальный порт
        public let rh: String    // адрес назначения
        public let rp: String    // порт назначения
        public init(tag: String, lh: String, lp: String, rh: String, rp: String) {
            self.tag = tag; self.lh = lh; self.lp = lp; self.rh = rh; self.rp = rp
        }
    }

    /// Тело ответа `GET /connections` → карта «адрес:порт назначения → прямой
    /// выход». nil/мусор/нет connections — пустая карта (молчаливый API не
    /// должен ломать подсчёт: вызывающий ляжет на прежнюю эвристику).
    /// Соединения без цепочки в карту НЕ попадают: выход неизвестен, а не
    /// «сервер» (не врать в обе стороны).
    public static func egressMap(_ body: String?) -> [String: Bool] {
        guard let body, let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let conns = obj["connections"] as? [[String: Any]] else { return [:] }
        var res: [String: Bool] = [:]
        for c in conns {
            guard let meta = c["metadata"] as? [String: Any],
                  let ip = meta["destinationIP"] as? String, !ip.isEmpty,
                  let chains = c["chains"] as? [String], !chains.isEmpty else { continue }
            // clash-meta отдаёт порт строкой, некоторые ветки — числом;
            // ключ обязан совпадать с форматом lsof «ip:порт»
            let port: String
            if let p = meta["destinationPort"] as? String { port = p }
            else if let p = meta["destinationPort"] as? NSNumber { port = p.stringValue }
            else { continue }
            res["\(ip):\(port)"] = chains.contains("direct")
        }
        return res
    }

    /// Подчёт сокетов по true-выходу: есть соединение в карте — верим карте;
    /// нет (закрылось между опросами, залипло вне tun, API молчит) — прежняя
    /// эвристика по локальному адресу. Прямой сокет вне tun физический адрес
    /// даёт «direct» и по карте, и по эвристике — расхождения нет.
    public static func tally(_ lines: [SockLine], egress: [String: Bool],
                             tunIP: String) -> [String: (direct: Int, tun: Int)] {
        var res: [String: (direct: Int, tun: Int)] = [:]
        for s in lines {
            var v = res[s.tag] ?? (0, 0)
            if let direct = egress["\(s.rh):\(s.rp)"] {
                if direct { v.direct += 1 } else { v.tun += 1 }
            } else if !tunIP.isEmpty && s.lh == tunIP {
                v.tun += 1
            } else {
                v.direct += 1
            }
            res[s.tag] = v
        }
        return res
    }
}
