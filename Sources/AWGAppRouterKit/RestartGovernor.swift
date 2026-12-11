import Foundation

/// Экспоненциальный backoff: события разрешены не чаще, чем раз в `current`;
/// первое событие не блокируется, интервалы: base, 2·base, 4·base, …
/// с потолком `ceiling`; reset возвращает к `base`. Время инжектируется —
/// тесты детерминированы.
public struct Backoff {
    public let base: TimeInterval
    public let ceiling: TimeInterval
    /// окно, которое должно пройти с последнего события, чтобы разрешить следующее
    public private(set) var current: TimeInterval
    public private(set) var last = Date.distantPast
    private var fired = false

    public init(base: TimeInterval, ceiling: TimeInterval) {
        self.base = base
        self.ceiling = ceiling
        self.current = base
    }

    public func allowed(at now: Date) -> Bool {
        now.timeIntervalSince(last) >= current
    }

    public mutating func fire(at now: Date) {
        if fired { current = min(current * 2, ceiling) }
        fired = true
        last = now
    }

    public mutating func reset() {
        current = base
        fired = false
    }
}

/// Решатель рестартов ядра: коалесинг структурных рестартов (серия команд
/// за короткое окно = один рестарт) и экспоненциальный backoff для bounce
/// (tun не поднимается: 10…300 с вместо шторма каждые 10 секунд).
/// Класс с внутренним замком — вызывается из разных очередей (tick, applyQ).
public final class RestartGovernor {
    public let coalesce: TimeInterval
    public private(set) var bounce = Backoff(base: 10, ceiling: 300)
    /// watchdog «box умер»: первая реакция через 5 с (как было), краш-петля — до 60 с
    public private(set) var crash = Backoff(base: 5, ceiling: 60)
    /// P-14: рестарт по смене основного интерфейса/адреса машины (ядро
    /// держит сокеты на прежнем): 5 → 10 → … 60 с
    public private(set) var network = Backoff(base: 5, ceiling: 60)
    /// P-14: рестарт по потере связности ядра при живой сети машины:
    /// 30 → 60 → … 300 с (реже — сбой может быть не в ядре)
    public private(set) var connectivity = Backoff(base: 30, ceiling: 300)
    /// P-15: рестарт по мёртвому туннелю при живом ядре: 30 → 60 → … 300 с.
    /// Отдельный от connectivity: тот сбрасывается каждым healthy-зондом ядра,
    /// а этот — только ожившим эндпоинтом, иначе лежащий VPN-сервер крутил бы
    /// рестарты ядра по кругу.
    public private(set) var endpoint = Backoff(base: 30, ceiling: 300)
    private let lk = NSLock()
    private var lastStructural = Date.distantPast

    public init(coalesce: TimeInterval = 2) {
        self.coalesce = coalesce
    }

    /// рестарт по смене состава можно делать? (внутри окна коалесинга — нет,
    /// заявка будет применена отложенной отработкой окна)
    public func structuralRestartAllowed(at now: Date) -> Bool {
        lk.lock(); defer { lk.unlock() }
        return now.timeIntervalSince(lastStructural) >= coalesce
    }

    public func structuralRestarted(at now: Date) {
        lk.lock(); lastStructural = now; lk.unlock()
    }

    /// bounce tun-несоответствия: проверить и взвести ОДНИМ захватом лока.
    /// K-9 (аудит 05.12): прежде пары *Allowed→*Fired не атомарны, а bounce
    /// зовётся и с eventQ (тик), и с applyQ (цепочка scheduleSelections) —
    /// две очереди могли добл-fire-нуть ядро (двойной рестарт, ускоренное
    /// удвоение backoff). Прежние два метода убраны, чтобы класс не вернулся.
    public func tryFireBounce(at now: Date) -> Bool {
        lk.lock(); defer { lk.unlock() }
        guard bounce.allowed(at: now) else { return false }
        bounce.fire(at: now)
        return true
    }

    /// туннель ожил — обратно к быстрой реакции
    public func tunCameUp(at now: Date) {
        lk.lock(); bounce.reset(); crash.reset(); lk.unlock()
    }

    /// watchdog «box умер»: 5 с, при краш-петле — до 60 с — см. tryFireBounce
    public func tryFireCrashRestart(at now: Date) -> Bool {
        lk.lock(); defer { lk.unlock() }
        guard crash.allowed(at: now) else { return false }
        crash.fire(at: now)
        return true
    }

    /// P-14: сменилась основная сеть машины — один рестарт ядра на окно
    /// backoff'а (флап Wi-Fi ↔ кабель не должен крутить ядро без конца).
    public func tryFireNetworkRestart(at now: Date) -> Bool {
        lk.lock(); defer { lk.unlock() }
        guard network.allowed(at: now) else { return false }
        network.fire(at: now)
        return true
    }

    /// P-14: ядро не видит сеть при живой сети машины — см. tryFireBounce
    public func tryFireConnectivityRestart(at now: Date) -> Bool {
        lk.lock(); defer { lk.unlock() }
        guard connectivity.allowed(at: now) else { return false }
        connectivity.fire(at: now)
        return true
    }

    /// P-14: связность ядра подтверждена зондом — backoff связности к базе.
    /// Сетевой НЕ трогаем: иначе флап Wi-Fi ↔ кабель с периодом 10–30 с
    /// никогда не дошёл бы до потолка (зонд между флопами подтверждал бы
    /// связность и сбрасывал окно) — см. networkStable(at:).
    public func connectivityConfirmed(at now: Date) {
        lk.lock(); connectivity.reset(); lk.unlock()
    }

    /// P-15: туннель мёртв при живой сети — см. tryFireBounce
    public func tryFireEndpointRestart(at now: Date) -> Bool {
        lk.lock(); defer { lk.unlock() }
        guard endpoint.allowed(at: now) else { return false }
        endpoint.fire(at: now)
        return true
    }

    /// P-15: эндпоинты ответили пробой — backoff туннеля к базе.
    public func endpointConfirmed(at now: Date) {
        lk.lock(); endpoint.reset(); lk.unlock()
    }

    /// P-14: сеть не менялась дольше потолка backoff'а — вернуть его к базе.
    /// Пока флап чаще потолка, окно продолжает удваиваться (5 → 10 → … 60 с).
    public func networkStable(at now: Date) {
        lk.lock()
        if now.timeIntervalSince(network.last) >= network.ceiling { network.reset() }
        lk.unlock()
    }
}
