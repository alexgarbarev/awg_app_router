import Foundation

/// Политика единственного остатка поллинга после перехода на событийную
/// модель (docs/plan-event-model.md): one-shot dispatch-таймер супервизора.
/// Источники событий (PF_ROUTE, terminationHandler, XPC, WS) будят супервизор
/// сами; таймер — только страховка «дрейфа» и медленные gates. Дешёвая чистая
/// функция — вся таблица видна из тестов.
public enum SupervisorSchedule {
    /// интервал до следующего контрольного тика, секунд
    public static func nextInterval(mode: TunnelMode, tunUp: Bool,
                                    bouncePending: Bool) -> TimeInterval {
        // bounce уже подтверждён governor'ом — нужен точный контрольный тик
        // сразу; 1 с (не 0): застрявший флаг не должен разогнать busy-loop
        if bouncePending { return 1 }
        switch (mode, tunUp) {
        case (.off, _): return 300      // в off живут только XPC-команды
        case (.running, true): return 30 // dns/addr gates — внутренние, seal-раз в-30-с достаточно
        case (.running, false): return 5 // ждём старт/реанимацию ядра быстрее
        }
    }
}
