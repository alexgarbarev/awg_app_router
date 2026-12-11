import Foundation

/// Детектор «роутер раздаёт fake-IP» (фича 1, решение хостки 11.12).
///
/// Механика: берём ответ СИСТЕМНОГО резолвера на публичный домен (то, что
/// видят getaddrinfo-приложения — «напрямую») и сверяем с ответом честного
/// пути (UDP-резолвер вне роутера — 8.8.8.8/1.1.1.1, «миную роутерский
/// резолвер»). Сигнал лжи — адрес из диапазона роутерского fake-IP
/// (ConfigBuilder.routerFakeIPCIDR, RFC 2544: реальных хостов там нет —
/// для публичного домена это доказательство само по себе). Расхождение с
/// честным путём только подтверждает и обогащает текст предупреждения: его
/// отсутствие (честный путь не ответил / перехвачен тем же прокси) сигнал
/// не отменяет, иначе детектор молчал бы именно на самых агрессивных сетях.
///
/// Расхождение БЕЗ адреса в fake-диапазоне (GeoDNS, CDN) — не ложь: честный
/// роутер и сервер законно дают разные адреса, предупреждение не показываем.
public enum RouterFakeIPCheck {
    public enum Verdict: Equatable {
        /// данных нет (системный резолв пуст/упал) — вердикт не выносим
        case noData
        /// системный ответ не из fake-диапазона — роутер честлив (или мы не видим лжи)
        case honest
        /// system — fake-адреса из ответа роутера, real — честные адреса (пусто,
        /// если честный путь не подтвердился)
        case lying(system: [String], real: [String])
    }

    public static func verdict(system: [String], honest: [String]?) -> Verdict {
        // смотрим только на IPv4-литералы: v6--only ответ — данных нет
        let v4 = system.filter { ConfigBuilder.ipv4ToUInt32($0) != nil }
        let fake = v4.filter { ConfigBuilder.isRouterFakeIP($0) }
        if fake.isEmpty { return v4.isEmpty ? .noData : .honest }
        let real = (honest ?? []).filter { !ConfigBuilder.isRouterFakeIP($0) }
        return .lying(system: fake, real: real)
    }

    /// Короткая строка для детектора снимка: домен + адрес роутера. Локализуемый
    /// текст поверх неё собирает UI; IP-литералы переводятся как есть.
    public static func detail(domain: String, system: [String], real: [String]) -> String {
        var s = "\(domain): \(system.joined(separator: ", "))"
        if !real.isEmpty { s += " → \(real.joined(separator: ", "))" }
        return s
    }
}
