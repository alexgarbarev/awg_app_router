import Foundation
import Network

/// P-0 (прогон №11): системный резолвер из LAN (норма для почти любой сети)
/// уходит connected-маршрутом прямо в en0, минуя tun — hijack-dns и dns-роли
/// его НЕ видят, контракт «DNS приложения идёт через туннель на резолвер из
/// conf» молча не выполнялся с рождения (на чистой сети это незаметно: роутер
/// отвечает честно; на сети с fakeip-резолвером туннельные приложения получают
/// 198.18.x и соединяются в чёрную дыру). Лечение: демон держит host-route
/// каждого системного резолвера в tun — пакет :53 входит в ядро, hijack и
/// роли начинают работать как задуманы. План и парсинг — чистые функции.
public struct ResolverRoute: Equatable, Sendable, Codable {
    public let ip: String
    public let tun: String
    public init(ip: String, tun: String) {
        self.ip = ip
        self.tun = tun
    }
}

public enum DNSRoutePlan {

    /// Резолверы из вывода `scutil --dns`: строки «nameserver[N] : <ip>».
    /// mdns-резолверы (domain/options без nameserver) игнорируем: это не
    /// адресные резолверы, маршрутизировать нечего. Порядок сохраняем,
    /// дубли схлопываем.
    public static func resolvers(scutilText: String) -> [String] {
        var out: [String] = []
        for line in scutilText.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("nameserver[") else { continue }
            guard let colon = t.firstIndex(of: ":") else { continue }
            let ip = String(t[t.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            guard !ip.isEmpty, isRoutableLiteral(ip) else { continue }
            if !out.contains(ip) { out.append(ip) }
        }
        return out
    }

    /// План host-route: валидные литералы, кроме
    ///  • loopback/link-local (маршрутизировать бессмысленно и опасно),
    ///  • WG-эндпоинтов (host-route на эндпоинт увёл бы рукопожатие туннеля
    ///    в сам туннель — петля),
    /// при пустом имени tun план пуст: маршруты в никуда = чёрная дыра DNS
    /// (tun мёртв — резолв обязан остаться системным).
    public static func plan(resolvers: [String], endpoints: [String],
                            tun: String) -> [ResolverRoute] {
        guard !tun.isEmpty else { return [] }
        var out: [ResolverRoute] = []
        for ip in resolvers {
            guard isRoutableLiteral(ip), !endpoints.contains(ip) else { continue }
            if !out.contains(where: { $0.ip == ip }) {
                out.append(ResolverRoute(ip: ip, tun: tun))
            }
        }
        return out
    }

    /// IPv4/IPv6-литерал, пригодный для host-route: не loopback, не
    /// link-local. (Hostname-«резолверы» scutil не печатает в nameserver[],
    /// но защита дешёвая.)
    static func isRoutableLiteral(_ s: String) -> Bool {
        if let v4 = IPv4Address(s) {
            let bytes = s.split(separator: ".").compactMap { Int($0) }
            guard bytes.count == 4 else { return v4 != nil }
            if bytes[0] == 127 { return false }                 // loopback
            if bytes[0] == 169 && bytes[1] == 254 { return false } // link-local
            return true
        }
        if IPv6Address(s) != nil {
            let low = s.lowercased()
            if low == "::1" || low.hasPrefix("fe80") { return false }
            return true
        }
        return false
    }
}
