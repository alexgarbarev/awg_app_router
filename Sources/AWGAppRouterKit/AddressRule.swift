import Foundation
import Network

/// Строка «список» модели v2 (шаг 1.2.0-④): домены и/или CIDR, которые едут
/// на выбранный маршрут (сервер или direct — «белые списки» в обход туннеля).
/// serverID: "" — авто (первый включённый сервер; нет серверов — block, как
/// приложениям: контракт «либо туннель, либо тишина»), "direct" — напрямую,
/// id сервера — пин (выключенный/неизвестный сервер = block, как приложениям).
public struct AddressRule: Codable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    /// как вводит пользователь: "*.openai.com" и "example.com" оба означают
    /// «домен и поддомены» (-> domain_suffix); голые и wildcard смешиваются
    public var domains: [String]
    public var cidrs: [String]
    public var serverID: String
    /// LR-25: выключенный список не эмитит правил (см. AppRule.enabled);
    /// старые JSON без ключа = включён
    public var enabled: Bool

    public init(id: UUID = UUID(), name: String, domains: [String] = [],
                cidrs: [String] = [], serverID: String = "", enabled: Bool = true) {
        self.id = id
        self.name = name
        self.domains = domains
        self.cidrs = cidrs
        self.serverID = serverID
        self.enabled = enabled
    }

    public init(from c: Decoder) throws {
        let k = try c.container(keyedBy: CodingKeys.self)
        // персист — враг внешний: НЕ только отсутствие ключа, но и битый ТИП
        // (id: 5, domains: "строка") не должен ронять декод всего массива —
        // иначе один испорченный элемент обнуляет все списки (ревью ④ F-6)
        id = (try? k.decodeIfPresent(UUID.self, forKey: .id)) ?? nil ?? UUID()
        name = (try? k.decodeIfPresent(String.self, forKey: .name)) ?? nil ?? NSLocalizedString("Список", comment: "")
        domains = (try? k.decodeIfPresent([String].self, forKey: .domains)) ?? nil ?? []
        cidrs = (try? k.decodeIfPresent([String].self, forKey: .cidrs)) ?? nil ?? []
        serverID = (try? k.decodeIfPresent(String.self, forKey: .serverID)) ?? nil ?? ""
        enabled = (try? k.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil ?? true
    }

    /// Список без критериев матчил бы ВЕСЬ трафик — не генерим ничего.
    public var isEmpty: Bool {
        normalizedDomains.isEmpty && normalizedCIDRs.isEmpty
    }

    /// "*.a.com", ".a.com", "a.com" -> "a.com" (domain_suffix в sing-box
    /// включает и точное совпадение — списочная семантика «домен + поддомены»).
    /// Дубли (в т.ч. после нормализации) схлопиваются, \n из вставленного
    /// текста тримится (ревью ④ F-3/F-4). Прочий невалидный мусор
    /// ("a b.com", "http://x/") ядро принимает и молча никогда не матчит —
    /// честный показ таких строк — задача GUI, не фильтровать молча больше,
    /// чем требует ядро.
    private static func normDomain(_ d: String) -> String? {
        var t = d.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.hasPrefix("*.") { t = String(t.dropFirst(2)) }
        else if t.hasPrefix(".") { t = String(t.dropFirst()) }
        guard !t.isEmpty else { return nil }
        return t
    }

    public var normalizedDomains: [String] {
        var seen = Set<String>()
        return domains.compactMap { d in
            guard let t = Self.normDomain(d), !seen.contains(t) else { return nil }
            seen.insert(t)
            return t
        }
    }

    /// сырые строки, которые НЕ уедут в конфиг (дубликаты, схлопнутые в
    /// первый, после нормализации) — GUI показывает их честно (ревью ④
    /// F-3: пользователь вставил текст и обязан видеть, что проигнорировано).
    /// Пустые строки — НЕ «мусор», а разделители (паста, Enter в конце
    /// поля): полностью пустое поле не должно объявлять дропнутые строки
    /// (LR-9, живой ревью 1.1.3 — сводка врала «1 домен(ов)» на пустяке)
    public var droppedDomains: [String] {
        var seen = Set<String>()
        return domains.filter { d in
            guard let t = Self.normDomain(d) else { return false }  // пустая — разделитель
            if seen.contains(t) { return true }
            seen.insert(t)
            return false
        }
    }

    /// Строки, которые НЕ уедут в конфиг (canonicalCIDR = nil): битые маски,
    /// нестрогие литералы; пустые строки — разделители, не дропнутые записи
    /// (LR-9). Голые строгие IP сюда больше НЕ попадают — они host-маршруты
    /// (LR-39)
    public var droppedCIDRs: [String] {
        cidrs.filter {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty && Self.canonicalCIDR(t) == nil
        }
    }

    /// CIDR проходит только если адрес — v4/v6-литерал, а маска в диапазоне.
    /// Битый ip_cidr роняет ядро FATAL на старте (netip.ParsePrefix в parse
    /// rule) — тот же класс, что hostname в DNS= (F-7): мусор = «нет записи»,
    /// честнее потерять строку списка, чем весь туннель. GUI покажет честно.
    static func validCIDR(_ s: String) -> Bool {
        let parts = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        // маска: только ASCII-цифры без лидирующих нулей — Swift Int()
        // принимает "08"/"+8"/"-0", netip ядра нет (FATAL, ревью ④ F-1)
        let mask = parts[1]
        guard !mask.isEmpty,
              mask.allSatisfy({ $0.isASCII && $0.isNumber }),
              mask.count == 1 || mask.first != "0",
              let len = Int(mask) else { return false }
        guard let width = hostWidth(String(parts[0])) else { return false }
        return len <= width
    }

    /// Литерал адреса (без маски) → максимальная ширина сети: 32 для строгого
    /// IPv4, 128 для IPv6; nil — ядро (Go netip) его не примет. Единый
    /// валидатор адреса для validCIDR и канонизации голых IP (LR-39).
    private static func hostWidth(_ addr: String) -> Int? {
        if IPv4Address(addr) != nil {
            // Network принимает сокращённые формы (10.0.0 -> 10.0.0.0), а Go
            // netip — нет (FATAL). Строго: 4 октета по 0...255 без лидирующих нулей.
            return strictIPv4Octets(addr) ? 32 : nil
        }
        if IPv6Address(addr) != nil {
            // embedded dotted-v4 хвост: Darwin IPv6Address принимает ведущие
            // нули октетов (::ffff:01.2.3.4), netip parseIPv4Fields — FATAL
            // (revью CIDR F-1, живой box run). IPv6Address уже гарантировал,
            // что точки стоят только в последнем компоненте.
            let host = addr.split(separator: "%", maxSplits: 1).first.map(String.init) ?? addr
            if host.contains(".") {
                let tail = host.split(separator: ":").last.map(String.init) ?? host
                guard strictIPv4Octets(tail) else { return nil }
            }
            // зоны: чистый netipReject'ит их с Go 1.21 (go.dev/issue/51899),
            // но AWG-форк срезает %... до парсинга — паритет держим с ФОРКОМ
            // (живой box check rc=0, go1.27.4; revью CIDR F-3). Если форк
            // синхронизируют с ванильным sing-box — здесь же и дропать '%'.
            return 128
        }
        return nil
    }

    /// LR-39 (живой ревью 02.12: «92.124.130.126» объявлялся битым): голый
    /// строгий литерал — host-маршрут, канонизируется в /32|/128. Ядро
    /// получает ТОЛЬКО форму с маской (netip.ParsePrefix без слэша — FATAL),
    /// поэтому нормализация — здесь, а не «просто принять» в validCIDR.
    static func canonicalCIDR(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.contains("/") { return validCIDR(t) ? t : nil }
        guard let w = hostWidth(t) else { return nil }
        return t + "/\(w)"
    }

    /// ровно 4 ASCII-октета 0...255 без ведущих нулей — правило netip
    /// parseIPv4Fields (banned leading zeros); Int() в Swift принимает
    /// «08»/«٠٩» — проверяем посимвольно (revью ④ F-1 + revью CIDR F-1)
    private static func strictIPv4Octets(_ s: String) -> Bool {
        let oct = s.split(separator: ".")
        guard oct.count == 4 else { return false }
        return oct.allSatisfy { o in
            guard o.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(o), (0...255).contains(n) else { return false }
            return o.count == 1 || o.first != "0"
        }
    }

    /// в конфиг уходит каноническая форма: голый литерал — с хост-маской
    /// /32|/128 (LR-39), маска — как введена (валидная)
    public var normalizedCIDRs: [String] {
        cidrs.compactMap { Self.canonicalCIDR($0) }
    }

    /// sing-box route rules на outbound маршрута списка. Ключи только
    /// заполненные (пустой массив доменов ядро отвергает как «match all»?).
    /// K-1 (аудит 05.12): поля одного правила в sing-box соединяются AND —
    /// прежняя единая запись domain_suffix+ip_cidr срабатывала только когда
    /// и домен, и IP сматчились одновременно: смешанный список молчал.
    /// Эмитим два независимых правила (доменное, затем CIDR-ное).
    public func routeRules(outbound: String) -> [[String: Any]] {
        var out: [[String: Any]] = []
        let ds = normalizedDomains, ic = normalizedCIDRs
        if !ds.isEmpty {
            out.append(["action": "route", "outbound": outbound,
                        "domain_suffix": ds])
        }
        if !ic.isEmpty {
            out.append(["action": "route", "outbound": outbound, "ip_cidr": ic])
        }
        return out
    }

    /// DNS-правило списка («route = DNS», шаг ③): доменная часть — на роль
    /// списка. CIDR-списку не нужно (обратных запросов не матчим).
    public func dnsRule(server: String) -> [String: Any]? {
        let ds = normalizedDomains
        guard !ds.isEmpty else { return nil }
        return ["action": "route", "server": server, "domain_suffix": ds]
    }
}
