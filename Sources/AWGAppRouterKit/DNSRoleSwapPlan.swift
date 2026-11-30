import Foundation

/// Шаг 1.2.0-⑥: hot-пара применения. Одно действие свапа = тело DNS-роли,
/// которое демон кладёт в PUT /dns/swap (контракт патча awg-dns-swap:
/// 204 = применилось, 404 = нет такого tag, 400/5xx = старый резолвер цел).
/// Только udp/server/server_port/detour — type fakeip патчем запрещён, тега
/// в теле ядро не требует, но кладём: payload читается человеком в логе.
public struct DNSRoleSwapOp: Equatable {
    public let tag: String
    public let type: String
    public let server: String
    public let serverPort: Int?
    public let detour: String?

    public init(tag: String, type: String, server: String,
                serverPort: Int?, detour: String?) {
        self.tag = tag
        self.type = type
        self.server = server
        self.serverPort = serverPort
        self.detour = detour
    }

    /// тело запроса строго по контракту: пустые поля не шлём вовсе
    public var payloadJSON: String {
        var d: [String: Any] = ["tag": tag, "type": type, "server": server]
        if let p = serverPort { d["server_port"] = p }
        if let det = detour { d["detour"] = det }
        guard let data = try? JSONSerialization.data(withJSONObject: d),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    /// роль едет К ПРОВАЙДЕРУ: direct-тело (детour'а нет — у ролей конфига
    /// detour всегда есть, кроме прямого резолвера роутера). Такие свапы
    /// применяются ПОСЛЕ PUT селекторов — см. RoleSwapPlan.
    public var isProviderBound: Bool { detour == nil }
}

public enum RoleSwapPlan: Equatable {
    case unchanged
    /// свапы разбиты по НАПРАВЛЕНИЮ (ревью ⑥ F-3), порядок применения:
    /// 1) `toTunnel` — роли в туннель/блок: свап ДО PUT селекторов
    ///    («DNS не отстаёт от трафика»; обе половины окна — туннельные
    ///    резолверы или чёрная дыра, течь нечем);
    /// 2) PUT селекторов;
    /// 3) `toProvider` — direct-роли: свап ПОСЛЕ селекторов (трафик уже
    ///    честно direct, DNS ещё в туннеле — приватнее цели, а не leak;
    ///    обратный порядок при отказе API дал бы «трафик direct, DNS у
    ///    провайдера» — худший случай).
    case hot(toTunnel: [DNSRoleSwapOp], toProvider: [DNSRoleSwapOp])
    case requiresRestart   // набор ролей разошёлся или applied не разобрался:
                           // свап нечем (ядро 404-ит на неизвестный tag)
}

extension ConfigBuilder {
    /// План hot-DNS: чем тела role-* в свежем desired отличаются от тел,
    /// которые реально загружены в живое ядро (applied-срез). Сравниваются
    /// ТОЛЬКО role-* записи dns.servers — остальной конфиг уже проверен
    /// структурным хэшем. Инвариант применения — в Supervisor.
    public static func roleSwapPlan(applied: [String: DNSRoleSwapOp]?,
                                    newJSON: String) -> RoleSwapPlan {
        guard let applied, let fresh = roleBodies(of: newJSON),
              Set(applied.keys) == Set(fresh.keys) else { return .requiresRestart }
        var toTunnel: [DNSRoleSwapOp] = []
        var toProvider: [DNSRoleSwapOp] = []
        for tag in fresh.keys.sorted() where applied[tag] != fresh[tag] {
            let op = fresh[tag]!
            if op.isProviderBound { toProvider.append(op) } else { toTunnel.append(op) }
        }
        return toTunnel.isEmpty && toProvider.isEmpty
            ? .unchanged : .hot(toTunnel: toTunnel, toProvider: toProvider)
    }

    /// То же по applied-конфигу целиком (тесты/аванpost); битый JSON = nil =
    /// requiresRestart, а не «пусто»: пустой план означал бы «свапать нечего»,
    /// что при битом applied было бы ложью.
    public static func roleSwapPlan(appliedJSON: String, newJSON: String) -> RoleSwapPlan {
        roleSwapPlan(applied: roleBodies(of: appliedJSON), newJSON: newJSON)
    }

    /// role-* записи конфига как свап-операции; nil — конфиг не разобрался.
    /// Демон хранит именно ЭТОТ срез как «правду о ядре» (F-6-review: hot-путь
    /// не дотягивает default'ы селекторов, поэтому полный конфиг правдой быть
    /// не может, и врать «полуправдой» — ловушка для следующего читателя).
    public static func roleBodies(of json: String) -> [String: DNSRoleSwapOp]? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dns = root["dns"] as? [String: Any],
              let servers = dns["servers"] as? [[String: Any]] else { return nil }
        var out: [String: DNSRoleSwapOp] = [:]
        for s in servers {
            guard let tag = s["tag"] as? String, tag.hasPrefix("role-"),
                  let type = s["type"] as? String,
                  let server = s["server"] as? String else { continue }
            out[tag] = DNSRoleSwapOp(tag: tag, type: type, server: server,
                                     serverPort: s["server_port"] as? Int,
                                     detour: s["detour"] as? String)
        }
        return out
    }
}
