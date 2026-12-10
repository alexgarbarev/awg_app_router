import Foundation

/// P-14: политика «ядро живо по адресу tun, но не видит сеть».
///
/// tunUp() проверяет только наличие адреса на интерфейсе: 10.12 после
/// перехода с кабеля на Wi-Fi адрес tun оставался на месте, а весь прямой
/// исходящий трафик ядра шесть минут падал с network is unreachable —
/// демон считал ядро здоровым. Зонд связности через direct ловит именно
/// это; решение о рестарте принимает чистая политика, чтобы её можно было
/// прогнать тестами без сети.
///
/// Двусторонняя проверка: рестарт оправдан, только если ядро не видит сеть,
/// а МАШИНА (в обход tun) видит. Иначе рестарт не поможет (провайдер лежит),
/// а ядро перезапускалось бы по кругу.
public struct ConnectivityWatch {
    public enum Decision: Equatable {
        /// ядро отвечает — счётчик сброшен
        case healthy
        /// ядро не видит сеть, но и машина без сети — рестарт не поможет
        case networkDown
        /// ядро не видит сеть при живой сети машины — копим подтверждения
        case suspect
        /// подтверждённый сбой ядра — перезапуск
        case restartCore
    }

    /// сколько подряд сбоев ядра при живой сети нужно, чтобы решиться
    public let required: Int
    public private(set) var failures = 0

    public init(required: Int = 3) {
        self.required = max(1, required)
    }

    public mutating func observe(coreOK: Bool, hostOK: Bool) -> Decision {
        if coreOK {
            failures = 0
            return .healthy
        }
        // сеть машины лежит — сбой ядра ожидаем и не считается
        guard hostOK else {
            failures = 0
            return .networkDown
        }
        failures += 1
        return failures >= required ? .restartCore : .suspect
    }

    public mutating func reset() {
        failures = 0
    }
}
