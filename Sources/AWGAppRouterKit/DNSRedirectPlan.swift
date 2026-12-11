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
        // Q-7 (ревью PR #1): имена интерфейсов приходят из системы, но текст
        // правила собирается конкатенацией — пробел, скобка или перевод строки
        // в имени изменили бы смысл правила. Небезопасное имя = перехват не
        // строим вовсе (системный DNS остаётся как есть).
        guard isSafeInterfaceName(primary), isSafeInterfaceName(tun),
              isSafeTunAddress(tunAddress) else { return [] }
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

    // MARK: - Q-6: опознание наших правил в выводе `pfctl -sr`

    /// Есть ли в выводе `pfctl -sr` правило перехвата DNS в наш tun `tun`.
    ///
    /// Правило печатается в каноническом порядке pfctl, по одному на протокол
    /// (живой вывод 10.12, docs/live-verification.md §14.4): `pass out quick on
    /// en0 route-to (utun4 10.8.1.13) … port = 53 user = 65` — клауза
    /// пользователя печатается числом, поэтому `_mdnsresponder` в выводе нет.
    ///
    /// Все признаки проверяются В ОДНОЙ СТРОКЕ: `pass out quick on` в начале,
    /// `route-to` с именем tun первым словом в скобках и порт 53. Подстрока
    /// по всему выводу (`sr.contains(tun)`) ловила `utun4` в `utun40` и чужое
    /// правило с `route-to` в соседней строке. Пустой или небезопасный tun —
    /// проверить нечего: false.
    public static func hasRedirect(pfctlRules: String, tun: String) -> Bool {
        guard isSafeInterfaceName(tun) else { return false }
        return ruleLines(pfctlRules).contains { isRedirectRule($0, tun: tun) }
    }

    /// Осталось ли в выводе `pfctl -sr` правило перехвата DNS от прежней жизни
    /// демона (бут, uninstall). Имя tun в этот момент неизвестно — признак
    /// только форма нашего правила; чужой pf-конфиг с `route-to` её не имеет,
    /// и демон не станет сбрасывать ради него ruleset к стоку.
    public static func hasStaleRedirect(pfctlRules: String) -> Bool {
        ruleLines(pfctlRules).contains { isRedirectRule($0, tun: nil) }
    }

    private static func ruleLines(_ s: String) -> [String] {
        s.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func isRedirectRule(_ line: String, tun: String?) -> Bool {
        guard line.hasPrefix("pass out quick on ") else { return false }
        guard let target = routeToInterface(line),
              isSafeInterfaceName(target) else { return false }
        if let tun, target != tun { return false }
        return mentionsDNSPort(line)
    }

    /// Интерфейс — цель `route-to` в строке `pfctl -sr`: pfctl печатает
    /// `route-to (<if> <addr>)` сразу после `on <if>`. nil — `route-to` нет.
    private static func routeToInterface(_ line: String) -> String? {
        guard let r = line.range(of: "route-to (") else { return nil }
        let name = String(line[r.upperBound...].unicodeScalars
            .prefix(while: { interfaceChars.contains($0) }))
        return name.isEmpty ? nil : name
    }

    /// Порт 53 в печатной форме pfctl: `port = 53` (живой вывод 10.12), на
    /// системе, где pfctl находит имя сервиса, — `port = domain`. Сравниваем
    /// токены, а не подстроку: `port 1530` подстрокой не считается.
    private static func mentionsDNSPort(_ line: String) -> Bool {
        let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        for (i, t) in tokens.enumerated() where t == "port" {
            let value = tokens[(i + 1)...].drop(while: { $0 == "=" }).first
            if value == "53" || value == "domain" { return true }
        }
        return false
    }

    // MARK: - Q-7: допустимые имена интерфейсов

    private static let interfaceChars = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")

    /// Имя интерфейса, безопасное для подстановки в текст правила pf: только
    /// символы BSD-имён (`en0`, `utun4`, `AppleUSBCDC`, `Bluetooth-Modem`) и не длиннее
    /// IFNAMSIZ−1 = 15 байт.
    public static func isSafeInterfaceName(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= 15 else { return false }
        return s.unicodeScalars.allSatisfy { interfaceChars.contains($0) }
    }

    /// R-5 (ревью PR #1): адрес tun подставляется в текст правила наравне с
    /// именами — только IPv4-литерал, пригодный для маршрута (те же правила,
    /// что у резолверов). v6 не берём: у tun нет IPv6-адреса (запрет P-0).
    private static func isSafeTunAddress(_ s: String) -> Bool {
        !s.isEmpty && !s.contains(":") && DNSRoutePlan.isRoutableLiteral(s)
    }
}
