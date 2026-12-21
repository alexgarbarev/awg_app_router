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
/// Политика чистая: демон кормит её тем, что видит `route -n get default`
/// (nil — маршрута нет либо на интерфейсе нет IPv4), тесты гоняют без сети.
public struct NetworkReturnWatch {
    public enum Decision: Equatable {
        /// сеть на месте, ничего не произошло
        case unchanged
        /// маршрут пропал — сеть машины лежит
        case lost
        /// маршрут вернулся (любой, хоть тот же самый) после провала
        case returned
    }

    /// был ли провал сети с последнего наблюдения
    public private(set) var wasLost = false

    public init() {}

    public mutating func observe(fingerprint: String?) -> Decision {
        guard let fingerprint, !fingerprint.isEmpty else {
            wasLost = true
            return .lost
        }
        guard wasLost else { return .unchanged }
        wasLost = false
        return .returned
    }
}
