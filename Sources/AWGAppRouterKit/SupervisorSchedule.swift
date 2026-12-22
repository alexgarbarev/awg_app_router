import Foundation

/// Политика единственного остатка поллинга после перехода на событийную
/// модель (docs/plan-event-model.md): one-shot dispatch-таймер супервизора.
/// Источники событий (PF_ROUTE, terminationHandler, XPC) будят супервизор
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

    /// P-17 (21.12): пауза до следующей пробы связности. Раньше проба ехала
    /// только на полном тике раз в 30 с, и «туннель умер» доходило до иконки
    /// за 30–40 с. Проба — дешёвая (delay-тест по петле + TCP до двух
    /// литералов), поэтому у неё свой быстрый рельс: лёгкий тик без
    /// pf/route/lsof-гейтов. Деградация («машина без сети») — чаще: момент
    /// возврата сети надо заметить быстро.
    public static let probeHealthy: TimeInterval = 10
    public static let probeDegraded: TimeInterval = 5

    /// F-1 (ревью 23.12): через сколько проба считается зависшей — сторож в
    /// демоне сбрасывает флаг и пробует заново. Retry-математика обязана
    /// считать тот же момент (см. probeRetryDelay).
    public static let probeStuckTimeout: TimeInterval = 90

    /// F-1 (ревью 23.12): когда слот наступил, а проба ещё в полёте (<
    /// probeStuckTimeout), лёгкий тик обязан переназначить слот: прежнее
    /// «return» оставляло nextConnProbe в прошлом и probeLaneDelay давал 1 с
    /// на каждом reschedule — 1-Гц шпинг (форс-refresh clash + publish с
    /// lsof) ровно тогда, когда API висит дольше всех. Retry — на
    /// degraded-рельсе, но не позже watchdog-момента и не реже 1 с.
    public static func probeRetryDelay(started: Date, now: Date) -> TimeInterval {
        min(probeDegraded, max(1, started.addingTimeInterval(probeStuckTimeout)
                                            .timeIntervalSince(now)))
    }

    /// пауза до следующей пробы связности, секунд
    public static func probeInterval(healthy: Bool) -> TimeInterval {
        healthy ? probeHealthy : probeDegraded
    }

    /// R-1 (ревью PR #1): пауза до внеочередного тика, которым повторяется
    /// неудачное снятие перехвата DNS. Пока pf отказывает, повтор идёт по
    /// нарастающей: 5 → 10 → 20 → 40 → 60 с (потолок). Вечный цикл в 5 с
    /// стоил два спавна pfctl каждые 5 с (~34 тыс./сутки) — та же цена, за
    /// которую из проекта убран опрос 1 Гц.
    public static func removalRetryDelay(attempt: Int) -> TimeInterval {
        let a = max(0, min(attempt, 10))
        return min(5 * pow(2, Double(a)), 60)
    }
}
