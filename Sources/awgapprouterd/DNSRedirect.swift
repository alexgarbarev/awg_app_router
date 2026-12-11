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
    /// F-2: когда последний раз ругались на неудачный откат (повтор идёт
    /// каждым тиком — лог раз в минуту, состояние при этом честное).
    private static var lastClearFailureLog = Date.distantPast
    /// R-3: на буте не удалось снять остатки перехвата прошлой жизни —
    /// повторяет тик (см. retryStaleDrop).
    private static var staleDropPending = false

    /// R-3: остатки прошлой жизни снять не удалось — boot обязан назначить
    /// повтор сразу, не дожидаясь тика: в .off он приходит раз в 300 с
    /// (живая приёмка 17.5: без этого правило жило в pf пять минут).
    static var staleRemovalPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return staleDropPending
    }

    /// Швы для теста повтора (F-2, Tests/awgapprouterdTests): в проде —
    /// настоящий pfctl, тест подменяет их и проверяет keeper без системы.
    static var setRedirect: (String) -> Bool = { PFFirewall.setDNSRedirect($0) }
    static var clearRedirect: () -> Bool = { PFFirewall.clearDNSRedirect() }
    static var redirectActive: (String) -> Bool = { PFFirewall.isDNSRedirectActive(tun: $0) }
    static var dropStale: () -> StaleDrop = { PFFirewall.dropStaleDNSRedirect() }

    /// F-2: применённые правила, возможно, всё ещё в pf — снятие не удалось.
    /// Вызывающий (тик) повторяет попытку, не дожидаясь медленного тика.
    static var removalPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return !applied.isEmpty
    }

    /// Бут: снять правила перехвата, оставшиеся от прошлой жизни демона
    /// (crash/SIGTERM/stop launchd не дают процессу убраться самому).
    static func adoptAndClear() {
        lock.lock()
        applied = []
        lastSync = Date.distantPast
        staleDropPending = false
        lock.unlock()
        switch dropStale() {
        case .dropped:
            NSLog("awgapprouterd: DNS-перехват: правила прошлой жизни сняты")
        case .none:
            break
        case .failed:
            // R-3: правила остались в pf. Молча оставить нельзя — пишем в лог
            // и запоминаем: тик повторит, пока они не уйдут.
            lock.lock(); staleDropPending = true; lock.unlock()
            NSLog("awgapprouterd: !! DNS-перехват: правила прошлой жизни НЕ сняты (pf отказал) — повторит тик")
        }
    }

    /// R-3 (ревью PR #1): повтор неудачного снятия остатков на буте (тик).
    /// true — снято или снимать нечего; false — правила всё ещё в pf,
    /// вызывающий повторяет. Пока у этого процесса применены свои правила,
    /// ruleset не трогаем: их снимает и перезагружает обычный путь.
    @discardableResult
    static func retryStaleDrop() -> Bool {
        lock.lock()
        guard staleDropPending else { lock.unlock(); return true }
        guard applied.isEmpty else {
            staleDropPending = false
            lock.unlock()
            return true
        }
        lock.unlock()
        switch dropStale() {
        case .dropped:
            lock.lock(); staleDropPending = false; lock.unlock()
            NSLog("awgapprouterd: DNS-перехват: правила прошлой жизни сняты (повтор)")
            return true
        case .none:
            lock.lock(); staleDropPending = false; lock.unlock()
            return true
        case .failed:
            // R-3: отказ повтора тоже не молчит — по логу иначе не видно, что
            // цепочка повторов идёт (живая приёмка 17.5: первый повтор через
            // 5 с после бута, дальше пауза растёт).
            NSLog("awgapprouterd: !! DNS-перехват: повтор снятия остатков не удался (pf отказал) — повторяем")
            return false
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
            guard !redirectActive(tun) else { return false }
            NSLog("awgapprouterd: !! правила перехвата DNS исчезли из pf — перезагружаем")
        }
        guard setRedirect(rules.joined(separator: "\n")) else {
            NSLog("awgapprouterd: !! pf не принял правила перехвата DNS (%@ → %@)", primary, tun)
            return false
        }
        applied = rules
        staleDropPending = false   // ruleset пересобран нашим правилом — остатков нет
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
        // F-2 (ревью PR #1): сначала снять правила, потом забывать. Отказ pf
        // (D-15: /etc/pf.conf не читается, ruleset не прошёл проверку) оставляет
        // route-to в активном ruleset — обнули мы applied заранее, повтор
        // никогда бы не состоялся, и DNS машины уходил бы в мёртвый tun до
        // перезапуска демона. applied держим → следующий вызов (тик) повторит.
        guard clearRedirect() else {
            let now = Date()
            if now.timeIntervalSince(lastClearFailureLog) >= 60 {
                lastClearFailureLog = now
                NSLog("awgapprouterd: !! DNS-перехват НЕ снят: pf отклонил откат — повторяем на каждом тике")
            }
            return false
        }
        lastClearFailureLog = Date.distantPast
        applied = []
        lastSync = Date.distantPast
        NSLog("awgapprouterd: DNS-перехват выключен")
        return true
    }
}
