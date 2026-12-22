import Foundation

/// P-17 (21.12): «сеть пропала и вернулась».
///
/// Сравнение отпечатков основной сети (`Supervisor.evaluateNetworkFingerprint`)
/// ловит только СМЕНУ: интерфейс/адрес/шлюз стали другими. Живой случай
/// 21.12: сеть пропала и вернулась ТОЙ ЖЕ (тот же en8, тот же адрес, тот же
/// шлюз) — отпечаток совпал, рестарта ядра не было, а сокеты ядра остались
/// на мёртвой сети: рукопожатие AWG само не поднималось, и «Закрыть туннели →
/// Включить туннели» не помогало (sync без перезапуска ядра).
///
/// Дебаунс F-2 (ревью 23.12): возврат считается событием только если потеря
/// продлилась ≥ minLoss. Мимолётный nil — штатный DHCP-renew/роуминг Wi-Fi
/// (DELADDR→NEWADDR за секунды, `currentNetworkFingerprint` сам документировал
/// «сеть в переходе»): без дебаунса единичный nil вооружал рестарт ЖИВОГО
/// ядра с обрывом всех сессий — регрессия против nil-no-op в v1.6.1.
///
/// Политика чистая: демон кормит её тем, что видит `route -n get default`
/// (nil — маршрута нет либо на интерфейсе нет IPv4), тесты гоняют без сети.
public struct NetworkReturnWatch {
    public enum Decision: Equatable {
        /// сеть на месте, ничего не произошло (или мимолётный blip: потеря
        /// короче minLoss — ядро не трогать)
        case unchanged
        /// маршрут пропал — сеть машины лежит
        case lost
        /// маршрут вернулся после потери, продлившейся ≥ minLoss
        case returned
    }

    /// потерян ли отпечаток прямо сейчас
    public private(set) var wasLost = false
    /// когда потеря началась (nil — не вооружён)
    public private(set) var lostSince: Date?

    /// минимальная длительность потери, после которой возврат — событие
    public let minLoss: TimeInterval

    public init(minLoss: TimeInterval = 15) {
        self.minLoss = max(0, minLoss)
    }

    public mutating func observe(fingerprint: String?, now: Date = Date()) -> Decision {
        guard let fingerprint, !fingerprint.isEmpty else {
            if !wasLost { lostSince = now }   // таймер — от ПЕРВОЙ потери
            wasLost = true
            return .lost
        }
        guard wasLost else { return .unchanged }
        let sustained = now.timeIntervalSince(lostSince ?? now) >= minLoss
        wasLost = false
        lostSince = nil
        return sustained ? .returned : .unchanged   // blip — не рестарт
    }
}
