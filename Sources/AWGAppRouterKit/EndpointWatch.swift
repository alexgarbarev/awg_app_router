import Foundation

/// P-15: политика «ядро живо, а туннель (эндпоинт AWG) мёртв».
///
/// Зонд связности смотрит только на прямой путь ядра (`/proxies/direct/delay`),
/// поэтому после пропажи и возврата интернета ядро остаётся «здоровым», а
/// эндпоинт — мёртвым: рукопожатие само не поднимается, а иконка по `now`
/// urltest-группы продолжает показывать «зелёный» (у `srv-N` единственный
/// участник `awg-N`, `now` не пустеет — живая проверка 11.12 на изолированном
/// ядре). Проба эндпоинта ловит именно это.
///
/// Решение о рестарте принимает чистая политика — её можно прогнать тестами
/// без сети. Сбой считаем только при живом прямом пути ядра: если интернет
/// лежит, мёртвый туннель — следствие, а не причина.
public struct EndpointWatch {
    public enum Decision: Equatable {
        /// эндпоинт ответил — счётчик сброшен
        case healthy
        /// ядро не видит сеть — туннель не показатель, рестарт не поможет
        case networkDown
        /// туннель мёртв при живой сети — копим подтверждения
        case suspect
        /// подтверждённый мёртвый туннель — перезапуск ядра
        case restartCore
    }

    /// сколько подряд сбоев туннеля при живой сети нужно, чтобы решиться.
    /// P-17 (21.12): было 3 — при подтверждении раз в 8 с это ~25 с сверх
    /// первого обнаружения; два подтверждения подряд (пауза 5 с) при живом
    /// ядре означают мёртвую сессию AWG, а не разовый срыв delay-теста.
    public let required: Int
    public private(set) var failures = 0

    public init(required: Int = 2) {
        self.required = max(1, required)
    }

    public mutating func observe(alive: Bool, coreOK: Bool) -> Decision {
        if alive {
            failures = 0
            return .healthy
        }
        guard coreOK else {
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
