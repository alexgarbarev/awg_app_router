import Foundation
import AWGAppRouterKit

/// P-12 — DNS-перехват системного резолвера: пока жив наш tun, DNS-пакеты
/// mDNSResponder к системным резолверам уводятся в tun правилом pf
/// (`route-to`, см. DNSRedirectPlan). Дальше ядро отвечает своим fakeip
/// (dns.rules), а домен из fakeip-стора резолвит роль приложения.
///
/// Почему так, а не снятием `__IF_INDEX__` из `State:/Network/Global/DNS`:
/// ключ публикует сам mDNSResponder, снятие и перепривязка на tun ничего не
/// меняли (живая проба 10.12: `scutil --dns` показывал `if_index : 13 (en8)`,
/// запрос в ядро не доходил). Сокет резолвера привязан к интерфейсу, поэтому
/// завести его в tun можно только на уровне пакетов.
///
/// Риск и цена: пока правило активно, ВЕСЬ системный DNS идёт через наше ядро
/// (mDNSResponder — общий резолвер). Правило обязано сниматься при смерти tun,
/// ядра и демона — иначе DNS машины уйдёт в исчезнувший интерфейс.
enum DNSRedirectKeeper {
    private static let lock = NSLock()
    private static var applied: [String] = []
    private static var lastSync = Date.distantPast
    private static var notedNoInterface = false
    private static var notedFallback = false

    /// Бут: снять правила перехвата, оставшиеся от прошлой жизни демона
    /// (crash/SIGTERM/stop launchd не дают процессу убраться самому).
    static func adoptAndClear() {
        lock.lock()
        applied = []
        lastSync = Date.distantPast
        lock.unlock()
        if PFFirewall.dropStaleDNSRedirect() {
            NSLog("awgapprouterd: DNS-перехват: правила прошлой жизни сняты")
        }
    }

    /// Тик: защита включена и tun жив — применить/освежить правила (троттл
    /// 60 с, force — сразу после подъёма tun); иначе — снять. true = состояние
    /// системы изменилось, вызывающий обязан сбросить системный DNS-кэш
    /// (mDNSResponder перечитает конфигурацию).
    @discardableResult
    static func sync(active: Bool, force: Bool = false, tunName: String?,
                     tunAddress: String?, scutil: () -> String,
                     routeInterface: () -> String? = { nil }) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active, let tun = tunName, let addr = tunAddress,
              !tun.isEmpty, !addr.isEmpty else {
            return removeAllLocked()
        }
        if !force, Date().timeIntervalSince(lastSync) < 60 { return false }
        // D-18: пустой текст = сбой спавна scutil, а не «нет резолверов»:
        // как неизвестность — пропускаем цикл, не трогая применённое.
        let text = scutil()
        if text.isEmpty {
            NSLog("awgapprouterd: !! scutil --dns пуст (сбой спавна?) — перехват DNS не пересматриваем")
            return false
        }
        lastSync = Date()
        let g = DNSRedirectPlan.globalResolver(scutilText: text)
        // P-14: без if_index сокет резолвера не привязан к известному
        // интерфейсу — берём интерфейс основного маршрута: пакеты к
        // резолверу всё равно уходят через него (10.12 на en0 после перехода
        // с кабеля перехват не применялся вовсе — DNS машины шёл мимо ядра).
        var primary = g.interface
        if primary == nil, let fallback = routeInterface(), !fallback.isEmpty {
            primary = fallback
            if !notedFallback {
                notedFallback = true
                NSLog("awgapprouterd: в scutil --dns нет if_index — перехват DNS строим "
                      + "на интерфейсе маршрута по умолчанию (%@)", fallback)
            }
        }
        guard let primary else {
            if !notedNoInterface {
                notedNoInterface = true
                NSLog("awgapprouterd: !! в scutil --dns нет if_index глобального резолвера — перехват DNS не применяем")
            }
            return false
        }
        let rules = DNSRedirectPlan.rules(primary: primary, tun: tun,
                                          tunAddress: addr, resolvers: g.resolvers)
        guard !rules.isEmpty else { return false }
        if rules == applied {
            // состояние в памяти — не доказательство: правила мог стереть ALF,
            // админский `pfctl -f` или чужой VPN-клиент. Раз в троттл сверяем
            // активный ruleset и перезагружаем, иначе перехват молча исчез бы
            // до перезапуска демона.
            guard !PFFirewall.isDNSRedirectActive(tun: tun) else { return false }
            NSLog("awgapprouterd: !! правила перехвата DNS исчезли из pf — перезагружаем")
        }
        guard PFFirewall.setDNSRedirect(rules.joined(separator: "\n")) else {
            NSLog("awgapprouterd: !! pf не принял правила перехвата DNS (%@ → %@)", primary, tun)
            return false
        }
        applied = rules
        NSLog("awgapprouterd: DNS-перехват включён: %@ → %@ (через %@)",
              g.resolvers.joined(separator: ", "), tun, primary)
        return true
    }

    /// Чистый выход демона (signal-hook в main): снять правила.
    static func removeAll() {
        lock.lock(); defer { lock.unlock() }
        _ = removeAllLocked()
    }

    @discardableResult
    private static func removeAllLocked() -> Bool {
        guard !applied.isEmpty else { return false }
        applied = []
        lastSync = Date.distantPast
        let ok = PFFirewall.clearDNSRedirect()
        NSLog("awgapprouterd: DNS-перехват выключен%@", ok ? "" : " (pf не принял откат)")
        return true
    }
}
