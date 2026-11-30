import Foundation
import Network

/// Строка «список» модели v2 (шаг 1.2.0-④): домены и/или CIDR, которые едут
/// на выбранный маршрут (сервер или direct — «белые списки» в обход туннеля).
/// serverID: "" — авто (первый включённый сервер), "direct" — напрямую,
/// id сервера — пин (выключенный/неизвестный сервер = block, как приложениям).
public struct AddressRule: Codable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    /// как вводит пользователь: "*.openai.com" и "example.com" оба означают
    /// «домен и поддомены» (-> domain_suffix); голые и wildcard смешиваются
    public var domains: [String]
    public var cidrs: [String]
    public var serverID: String

    public init(id: UUID = UUID(), name: String, domains: [String] = [],
                cidrs: [String] = [], serverID: String = "") {
        self.id = id
        self.name = name
        self.domains = domains
        self.cidrs = cidrs
        self.serverID = serverID
    }

    public init(from c: Decoder) throws {
        let k = try c.container(keyedBy: CodingKeys.self)
        id = try k.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try k.decodeIfPresent(String.self, forKey: .name) ?? "Список"
        domains = try k.decodeIfPresent([String].self, forKey: .domains) ?? []
        cidrs = try k.decodeIfPresent([String].self, forKey: .cidrs) ?? []
        serverID = try k.decodeIfPresent(String.self, forKey: .serverID) ?? ""
    }

    /// Список без критериев матчил бы ВЕСЬ трафик — не генерим ничего.
    public var isEmpty: Bool {
        normalizedDomains.isEmpty && normalizedCIDRs.isEmpty
    }

    /// "*.a.com", ".a.com", "a.com" -> "a.com" (domain_suffix в sing-box
    /// включает и точное совпадение — списочная семантика «домен + поддомены»).
    public var normalizedDomains: [String] {
        domains.map { d in
            let t = d.trimmingCharacters(in: .whitespaces).lowercased()
            if t.hasPrefix("*.") { return String(t.dropFirst(2)) }
            if t.hasPrefix(".") { return String(t.dropFirst()) }
            return t
        }.filter { !$0.isEmpty }
    }

    /// CIDR проходит только если адрес — v4/v6-литерал, а маска в диапазоне.
    /// Битый ip_cidr роняет ядро FATAL на старте (netip.ParsePrefix в parse
    /// rule) — тот же класс, что hostname в DNS= (F-7): мусор = «нет записи»,
    /// честнее потерять строку списка, чем весь туннель. GUI покажет честно.
    static func validCIDR(_ s: String) -> Bool {
        let parts = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let len = Int(parts[1]) else { return false }
        let addr = String(parts[0])
        if IPv4Address(addr) != nil {
            // Network принимает сокращённые формы (10.0.0 -> 10.0.0.0), а Go
            // netip — нет (FATAL). Строго: 4 октета по 0...255 без лидирующих нулей.
            let oct = addr.split(separator: ".")
            guard oct.count == 4, oct.allSatisfy({ o in
                guard let n = Int(o), (0...255).contains(n) else { return false }
                return o.count == 1 || o.first != "0"
            }) else { return false }
            return (0...32).contains(len)
        }
        if IPv6Address(addr) != nil {
            // зоны (fe80::1%en0) проходит и Network, и netip — не трогаем:
            // фильтр строго про то, что роняет ядро, а не про вкусовщину
            return (0...128).contains(len)
        }
        return false
    }

    public var normalizedCIDRs: [String] {
        cidrs.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { Self.validCIDR($0) }
    }

    /// sing-box route rule на outbound маршрута списка. Ключи только
    /// заполненные (пустой массив доменов ядро отвергает как «match all»?).
    public func routeRule(outbound: String) -> [String: Any] {
        var r: [String: Any] = ["action": "route", "outbound": outbound]
        let ds = normalizedDomains, ic = normalizedCIDRs
        if !ds.isEmpty { r["domain_suffix"] = ds }
        if !ic.isEmpty { r["ip_cidr"] = ic }
        return r
    }

    /// DNS-правило списка («route = DNS», шаг ③): доменная часть — на роль
    /// списка. CIDR-списку не нужно (обратных запросов не матчим).
    public func dnsRule(server: String) -> [String: Any]? {
        let ds = normalizedDomains
        guard !ds.isEmpty else { return nil }
        return ["action": "route", "server": server, "domain_suffix": ds]
    }
}
