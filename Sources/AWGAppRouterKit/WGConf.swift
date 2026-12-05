import Foundation

/// Профиль AmneziaWG (.conf, как экспортирует приложение Amnezia).
/// Ключи в экспорте CamelCase (`HeaderProtectionKey`) — парсим регистронезависимо.
public struct AWGProfile: Codable, Equatable {
    public var name: String
    public var endpointHost: String      // "203.0.113.7" | "vpn.example.net"
    public var endpointPort: Int         // 31101
    public var address: String           // "10.8.1.4/32"
    public var dns: String               // "172.29.172.254"
    public var privateKey: String
    public var publicKey: String
    public var presharedKey: String?
    public var keepalive: Int           // persistent_keepalive_interval
    public var mtu: Int?                // опционально из [Interface] MTU
    /// awg-параметры: junk-числа (jc/jmin/jmax/s1-4 → Int), h1-4 и тайминги → String,
    /// random_trailers/disable_cookies → Bool. Ключи — lowercase.
    public var junkInts: [String: Int] = [:]
    public var junkStrings: [String: String] = [:]
    public var randomTrailers: Bool = false
    public var disableCookies: Bool = false

    public var endpoint: String { "\(endpointHost):\(endpointPort)" }

    enum CodingKeys: String, CodingKey {
        case name, endpointHost, endpointPort, address, dns, privateKey, publicKey
        case presharedKey, keepalive, mtu, junkInts, junkStrings, randomTrailers, disableCookies
    }
}

public enum ConfError: Error, CustomStringConvertible, LocalizedError {
    case missing(String)
    /// ключ есть, но это не 32-байтный base64 (инцидент 30.11: мусорные ключи
    /// проходили в store, ядро отвергало конфиг, туннель залип на старом)
    case invalidKey(String)
    /// K-2/K-3 (аудит 05.12): значение есть, но недопустимое (порт за пределами,
    /// mtu отрицательный, address не CIDR) — раньше уходило в конфиг ядра
    /// и FATAL-ило его на старте (класс F-7)
    case invalid(String)
    public var description: String {
        switch self {
        case .missing(let f):    return String(format: NSLocalizedString("в .conf отсутствует %1@", comment: ""), f)
        case .invalidKey(let f): return String(format: NSLocalizedString("%1@ — не валидный base64-ключ (32 байта)", comment: ""), f)
        case .invalid(let f):    return String(format: NSLocalizedString("%1@ — недопустимое значение", comment: ""), f)
        }
    }
    public var errorDescription: String? { description }
}

public enum ConfParser {
    private static let intKeys: Set<String> = ["jc", "jmin", "jmax", "s1", "s2", "s3", "s4"]
    /// нормализованный ключ (нижний регистр, без подчёркиваний) -> канон JSON-ключа
    private static let stringKeys: [String: String] = [
        "h1": "h1", "h2": "h2", "h3": "h3", "h4": "h4",
        "headerprotectionkey": "header_protection_key",
        "rekeyaftertime": "rekey_after_time",
        "rekeytimeout": "rekey_timeout",
        "rejectaftertime": "reject_after_time",
        "keepalivetimeout": "keepalive_timeout",
        "maxhandshakeattempts": "max_handshake_attempts",
        "contentpaddingaddition": "content_padding_addition",
    ]

    private static func normalize(_ k: String) -> String {
        k.replacingOccurrences(of: "_", with: "")
    }

    /// Ключ WireGuard обязан быть строгим base64 ровно 32 байта (44 символа).
    /// Мягкий пропуск сюда = отвергнутый ядром конфиг и залипший туннель —
    /// инцидент 30.11 оплачен живым трафиком, тут больше не «может быть».
    private static func validKey(_ field: String, _ raw: String) throws -> String {
        let v = raw.trimmingCharacters(in: .whitespaces)
        guard let data = Data(base64Encoded: v), data.count == 32 else {
            throw ConfError.invalidKey(field)
        }
        return v
    }

    /// K-2 (аудит 05.12): mtu раньше принимал любое Int — «-5» доходил до
    /// config.json (ядро FATAL). Диапазон: минимум IPv4 576, потолок 65535
    /// (включая jumbo/экспериментальные туннели)
    static func validMTU(_ s: String?) throws -> Int? {
        guard let s = s, !s.isEmpty else { return nil }
        guard let i = Int(s), (576...65535).contains(i) else {
            throw ConfError.invalid("MTU")
        }
        return i
    }

    /// Amnezia экспортирует интервалы («25-35») — берём середину (как spike/mkconf.sh).
    static func rangeOrInt(_ s: String?, fallback: Int) -> Int {
        guard let s = s, !s.isEmpty else { return fallback }
        if let i = Int(s) { return i }
        let parts = s.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if parts.count >= 2 { return (parts.first! + parts.last!) / 2 }
        return fallback
    }

    public static func parse(text: String, name: String) throws -> AWGProfile {
        var kv: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("[") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = line[line.startIndex..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty && !v.isEmpty { kv[k] = v }
        }
        func req(_ k: String) throws -> String {
            guard let v = kv[k], !v.isEmpty else { throw ConfError.missing(k) }
            return v
        }
        let ep = try req("endpoint")                       // host:port | [v6]:port
        // K-4 (аудит 05.12): прежний lastIndex(":") разбирал "[::1]:51820"
        // в host «[::1]» (со скобками), а «::1» — в хост «:»: валидный v6
        // отклонялся с вводящим в заблуждение «не разрешился». Голый v6 без
        // скобок неоднозначен с разделителем порта — отвергаем явно.
        var hostOnly = ""
        var port = 0
        if ep.hasPrefix("[") {
            guard let close = ep.firstIndex(of: "]"),
                  ep.index(after: close) < ep.endIndex,
                  ep[ep.index(after: close)] == ":" else {
                throw ConfError.invalid("endpoint")
            }
            hostOnly = String(ep[ep.index(after: ep.startIndex)..<close])
            // порт — после двоеточия (sam colon проверен гейтом выше)
            guard let p = Int(ep[ep.index(after: ep.index(after: close))...]) else {
                throw ConfError.invalid("endpoint port")
            }
            port = p
        } else {
            guard let colon = ep.lastIndex(of: ":") else { throw ConfError.missing("endpoint port") }
            hostOnly = String(ep[..<colon])
            guard let p = Int(ep[ep.index(after: colon)...]) else {
                throw ConfError.invalid("endpoint port")
            }
            port = p
            guard !hostOnly.contains(":") else { throw ConfError.invalid("endpoint") }
        }
        guard !hostOnly.isEmpty else { throw ConfError.invalid("endpoint") }
        // K-2: 70000 и 0 проходили дальше — в config.json ядра и в pf-правила
        // «port = N»; ядро FATAL, pfctl синтаксический отказ
        guard (1...65535).contains(port) else { throw ConfError.invalid("endpoint port") }
        let addrRaw = try req("address").split(separator: ",").first.map(String.init) ?? ""
        // K-3: contains("/") не валидация: «x/y» и «10.0.0.5/33» доходили до
        // netip.ParsePrefix (FATAL). Канонизатор тот же, что у списков (LR-39:
        // голый литерал -> /32|/128)
        guard let addr = AddressRule.canonicalCIDR(addrRaw) else {
            throw ConfError.invalid("address (CIDR)")
        }
        let dns = (kv["dns"] ?? "").split(separator: ",").first.map(String.init) ?? ""

        var junkInts: [String: Int] = [:]
        var junkStrings: [String: String] = [:]
        var normalized: [String: String] = [:]
        for (k, v) in kv { normalized[Self.normalize(k)] = v }
        for (n, v) in normalized {
            if intKeys.contains(n), let i = Int(v) { junkInts[n] = i }
            else if let canon = stringKeys[n] { junkStrings[canon] = v }
        }
        let boolTrue: Set<String> = ["on", "true", "1", "yes"]
        return AWGProfile(
            name: name,
            endpointHost: hostOnly,
            endpointPort: port,
            address: addr,
            dns: dns,
            privateKey: try validKey("PrivateKey", req("privatekey")),
            publicKey: try validKey("PublicKey", req("publickey")),
            presharedKey: try kv["presharedkey"].map { try validKey("PresharedKey", $0) },
            keepalive: Self.rangeOrInt(kv["persistentkeepaliveinterval"], fallback: 30),
            mtu: try Self.validMTU(kv["mtu"]),
            junkInts: junkInts,
            junkStrings: junkStrings,
            randomTrailers: boolTrue.contains(normalized["randomtrailers"] ?? ""),
            disableCookies: boolTrue.contains(normalized["disablecookies"] ?? "")
        )
    }
}
