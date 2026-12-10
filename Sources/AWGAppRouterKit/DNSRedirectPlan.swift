import Foundation

/// P-12 (DNS-перехват системного резолвера): чистая часть — какие правила pf
/// уводят DNS mDNSResponder в наш tun и как разобрать глобальный резолвер из
/// `scutil --dns`. Демон оборачивает это в pfctl, тесты гоняют без системы.
///
/// Почему pf, а не ключ `__IF_INDEX__` в `State:/Network/Global/DNS`: ключ —
/// следствие, которое публикует сам mDNSResponder. Живая проба 10.12: снятый
/// ключ ничего не менял (`scutil --dns` продолжал показывать `if_index : 13
/// (en8)`, запрос в ядро не доходил), а перепривязка на tun игнорировалась.
/// Сокет резолвера привязан к интерфейсу, и заставить его пойти в tun можно
/// только на уровне пакетов — `route-to`.
public enum DNSRedirectPlan {
    /// Пользователь процесса системного резолвера macOS.
    public static let resolverUser = "_mdnsresponder"

    /// Правила pf: DNS-пакеты mDNSResponder к системным резолверам уходят в tun.
    /// Пустой результат = перехват неприменим (нет tun/адреса/интерфейса или
    /// резолверов) — демон тогда ничего не грузит и оставляет системный DNS.
    public static func rules(primary: String, tun: String, tunAddress: String,
                             resolvers: [String]) -> [String] {
        guard !primary.isEmpty, !tun.isEmpty, !tunAddress.isEmpty else { return [] }
        var out: [String] = []
        for r in resolvers {
            // v6-резолверы не трогаем: у tun нет IPv6-адреса и v6-маршрута
            // (тот же запрет, что в P-0, см. DNSRoutePlan.plan)
            guard !r.isEmpty, !r.contains(":"),
                  DNSRoutePlan.isRoutableLiteral(r) else { continue }
            let rule = "pass out quick on \(primary) route-to (\(tun) \(tunAddress)) "
                + "proto { udp, tcp } from any to \(r) port 53 user \(resolverUser)"
            if !out.contains(rule) { out.append(rule) }
        }
        return out
    }

    /// Глобальный (дефолтный) резолвер из вывода `scutil --dns`: его
    /// nameserver'ы и интерфейс привязки (`if_index : 13 (en8)`).
    /// Только первый блок — как и P-0: остальные (mdns, доменные) не адресные.
    public static func globalResolver(scutilText: String)
        -> (resolvers: [String], interface: String?) {
        var resolvers: [String] = []
        var interface: String?
        var seenFirstBlock = false
        for line in scutilText.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("resolver #") {
                if seenFirstBlock { break }
                seenFirstBlock = true
                continue
            }
            guard seenFirstBlock else { continue }
            if t.hasPrefix("nameserver[") {
                guard let colon = t.firstIndex(of: ":") else { continue }
                let ip = String(t[t.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
                guard !ip.isEmpty, DNSRoutePlan.isRoutableLiteral(ip) else { continue }
                if !resolvers.contains(ip) { resolvers.append(ip) }
            } else if t.hasPrefix("if_index") {
                guard let open = t.firstIndex(of: "("),
                      let close = t.lastIndex(of: ")"), open < close else { continue }
                let name = String(t[t.index(after: open)..<close])
                    .trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { interface = name }
            }
        }
        return (resolvers, interface)
    }
}
