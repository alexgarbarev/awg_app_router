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
        var seenFirstBlock = false
        for line in scutilText.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("resolver #") {
                if seenFirstBlock { break }   // Г-3: только дефолтный блок
                seenFirstBlock = true
                continue
            }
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
        // Г-7: канонизация с обеих сторон (урок 4-в-6 из ревью LR-48):
        // строковое неравенство форматов дало бы host-route на эндпоинт WG
        let ends = Set(endpoints.compactMap { canonical($0) })
        var out: [ResolverRoute] = []
        for ip in resolvers {
            // Г-4: v6-резолверы не берём, пока box-сторона AAAA-в-tun не
            // подтверждена живьём (T-74 покрывает только v4)
            guard !ip.contains(":"), let c = canonical(ip),
                  isRoutableLiteral(c), !ends.contains(c) else { continue }
            if !out.contains(where: { $0.ip == c }) {
                out.append(ResolverRoute(ip: c, tun: tun))
            }
        }
        return out
    }

    /// Каноническая форма литерала для сравнения (Г-7): v4 — как есть
    /// (scutil и EndpointResolver печатают dotted-quad), 4-в-6 сводим к v4,
    /// v6 — lowercased (сжатые варианты остаются краем, см. ledger прогон №11).
    /// nil = не литерал.
    public static func canonical(_ s: String) -> String? {
        if IPv4Address(s) != nil { return s }
        let low = s.lowercased()
        if low.hasPrefix("::ffff:"), IPv4Address(String(low.dropFirst(7))) != nil {
            return String(low.dropFirst(7))
        }
        if IPv6Address(s) != nil { return low }
        return nil
    }

    /// Г-8 (гейт 1.5.0): diff применённого среза и плана ключуется ПАРОЙ
    /// (ip, tun): переименование tun при живом applied — тоже изменение
    /// (иначе маршруты молча остаются на мёртвом интерфейсе).
    public static func diff(applied: [ResolverRoute], plan: [ResolverRoute])
        -> (remove: [ResolverRoute], add: [ResolverRoute]) {
        func key(_ r: ResolverRoute) -> String { r.ip + "%" + r.tun }
        let want = Set(plan.map(key))
        let have = Set(applied.map(key))
        return (applied.filter { !want.contains(key($0)) },
                plan.filter { !have.contains(key($0)) })
    }

    /// IPv4/IPv6-литерал, пригодный для host-route: не loopback, не
    /// link-local. (Hostname-«резолверы» scutil не печатает в nameserver[],
    /// но защита дешёвая.)
    static func isRoutableLiteral(_ s: String) -> Bool {
        if let v4 = IPv4Address(s) {
            let bytes = s.split(separator: ".").compactMap { Int($0) }
            guard bytes.count == 4 else { return v4 != nil }
            if bytes[0] == 127 { return false }                   // loopback
            if bytes[0] == 169 && bytes[1] == 254 { return false } // link-local
            if bytes[0] == 0 { return false }                     // «эта» сеть
            if bytes[0] >= 224 && bytes[0] <= 239 { return false } // multicast
            if bytes == [255, 255, 255, 255] { return false }      // broadcast
            return true
        }
        if let v6 = IPv6Address(s) {
            if v6 == IPv6Address("::1") { return false }          // loopback
            let low = s.lowercased()
            // fe80::/10 целиком: fe8/fe9/fea/feb (Г-15: fea0:: и т.п. тоже)
            if low.hasPrefix("fe8") || low.hasPrefix("fe9")
                || low.hasPrefix("fea") || low.hasPrefix("feb") { return false }
            // 4-в-6: решаем по вложенному v4 (127./169.254/0./multicast и т.д.)
            if low.hasPrefix("::ffff:"), IPv4Address(String(low.dropFirst(7))) != nil {
                return isRoutableLiteral(String(low.dropFirst(7)))
            }
            return true
        }
        return false
    }
}
