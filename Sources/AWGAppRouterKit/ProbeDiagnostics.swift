import Foundation

/// P-15 (21.12): диагностика «почему демон НЕ попытался восстановить туннель».
///
/// Сторож туннеля (`EndpointWatch`) молчит сразу в нескольких случаях, и в
/// логе они выглядели одинаково — тишиной: список in-use эндпоинтов пуст
/// (селекторы ничего не выбрали), clash не отвечает, либо вердикт связности
/// — «машина без сети» (в этой ветке P-15 не консультируется вовсе). Живой
/// случай 21.12: Wi-Fi выключен, кабель включён, туннель лежит, а демон за
/// весь вечер не написал ни одной строки P-15 — по логу нельзя было понять,
/// пробовал ли он вообще.
///
/// Здесь — чистые описания исходов проб: демон собирает их в одну строку
/// вердикта, тесты гоняют без сети.
public enum ProbeDiagnostics {

    /// чем закончилась delay-проба через clash API. Различаем по существу:
    /// «delay-тест не прошёл» (ядро ответило 503) и «API недоступен» — разные
    /// поломки, а раньше оба выглядели как «API не ответил» (21.12).
    public enum Outcome: Equatable {
        /// ядро ответило `{"delay":N}`
        case alive(delay: Int)
        /// 200 без delay-теста в теле — ядро ответило не тем
        case noDelay(body: String)
        /// ядро ответило не-200 (503 delay-теста, 401 на секрет) — тело в лог
        case rejected(status: Int, body: String)
        /// соединение с clash API не установилось (порт закрыт / не слушает)
        case unreachable
        /// ответ не пришёл за таймаут
        case timeout
        /// LR-49: порт держит НЕ наш box — секрет не отправляли вовсе
        case gateBlocked
        /// мусорный ответ без заголовков
        case malformed

        public var isAlive: Bool {
            switch self {
            case .alive: return true
            case .noDelay, .rejected, .unreachable, .timeout, .gateBlocked, .malformed:
                return false
            }
        }
    }

    /// может ли МАШИНА (в обход tun) достучаться до интернета
    public enum HostOutcome: Equatable {
        /// цель, которая ответила
        case alive(target: String)
        /// `route -n get default` не дал интерфейса — маршрута нет
        case noDefaultRoute
        /// интерфейс назван, но if_nametoindex его не знает (переключение сети)
        case interfaceUnknown(String)
        /// ни одна цель не ответила за таймаут
        case unreachable(targets: [String])
        /// P-17 (21.12): проба ушла в НАШ tun. Маршруты `auto_route` уводят
        /// 1.1.1.1/8.8.8.8 в utun, и привязки к интерфейсу мало — сокет
        /// получает адрес источника туннеля и измеряет его же. Сеть машины
        /// при этом НЕИЗВЕСТНА: считать её лежащей нельзя (мёртвый туннель сам
        /// себя объявил бы «машиной без сети» и восстановление не запустилось).
        case viaTunnel(interface: String, local: String)
        /// P-17: измерить не удалось (на интерфейсе нет IPv4, bind к адресу
        /// не прошёл) — сеть машины неизвестна, блокировать восстановление
        /// нельзя
        case inconclusive(String)

        public var isAlive: Bool {
            switch self {
            case .alive: return true
            case .noDefaultRoute, .interfaceUnknown, .unreachable,
                 .viaTunnel, .inconclusive: return false
            }
        }

        /// состоялось ли измерение сети машины. `viaTunnel`/`inconclusive` —
        /// нет: проба прошла через наш туннель (или не дошла до сокета) и
        /// ничего не говорит о провайдере.
        public var isConclusive: Bool {
            switch self {
            case .viaTunnel, .inconclusive: return false
            case .alive, .noDefaultRoute, .interfaceUnknown, .unreachable: return true
            }
        }
    }

    /// кого вообще пробуем (P-15: только эндпоинты, выбранные селекторами)
    public enum InUse: Equatable {
        case tags([String])
        /// снимок clash не отвечал — список выбора неизвестен
        case clashSilent
        /// селекторы не выбрали ни одного включённого сервера
        case nothingSelected(enabledCount: Int)
    }

    public static func describe(_ o: Outcome) -> String {
        switch o {
        case .alive(let d):
            return "жив (delay \(d) мс)"
        case .noDelay(let body):
            return "мёртв (ответ 200 без delay: \(clip(body)))"
        case .rejected(let status, let body):
            return "мёртв (HTTP \(status): \(clip(body)))"
        case .unreachable:
            return "мёртв (clash API: соединение не установилось)"
        case .timeout:
            return "мёртв (clash API: ответ не пришёл за таймаут)"
        case .gateBlocked:
            return "мёртв (clash API: порт держит не наш box — секрет не отправлен)"
        case .malformed:
            return "мёртв (clash API: мусорный ответ)"
        }
    }

    public static func describe(_ h: HostOutcome) -> String {
        switch h {
        case .alive(let t):
            return "интернет есть (\(t))"
        case .noDefaultRoute:
            return "без сети (интерфейс основного маршрута не определён)"
        case .interfaceUnknown(let i):
            return "без сети (if_nametoindex не знает интерфейс \(i))"
        case .unreachable(let targets):
            let list = targets.joined(separator: ", ")
            return "без сети (ни одна цель не ответила: \(list))"
        case .viaTunnel(let iface, let local):
            return "не измерено (проба ушла в наш туннель: \(iface), src \(local))"
        case .inconclusive(let why):
            return "не измерено (\(why))"
        }
    }

    public static func describe(_ u: InUse) -> String {
        switch u {
        case .tags(let t):
            let list = t.joined(separator: ", ")
            return "in-use: \(list)"
        case .clashSilent:
            return "in-use пуст: снимок clash не отвечает — пробовать нечего"
        case .nothingSelected(let n):
            return "in-use пуст: селекторы не выбрали ни одного из \(n) включённых серверов"
        }
    }

    /// одна строка вердикта пробы: исходы + чем закончилась политика
    public static func line(core: Outcome, host: HostOutcome?, inUse: InUse,
                            endpoints: [(tag: String, outcome: Outcome)],
                            verdict: String) -> String {
        var parts = ["ядро: \(describe(core))"]
        if let host { parts.append("машина: \(describe(host))") }
        parts.append(describe(inUse))
        if !endpoints.isEmpty {
            let list = endpoints
                .map { "\($0.tag)=\(describe($0.outcome))" }
                .joined(separator: "; ")
            parts.append("эндпоинты: \(list)")
        }
        parts.append("вердикт: \(verdict)")
        return "P-14/P-15 диагностика: " + parts.joined(separator: " · ")
    }

    /// всё живо — молчим: проба ходит раз в 8–30 с, лог ради здорового не нужен
    public static func isQuiet(core: Outcome, host: HostOutcome?, inUse: InUse,
                               endpoints: [(tag: String, outcome: Outcome)]) -> Bool {
        guard core.isAlive else { return false }
        if let host, !host.isAlive { return false }
        if endpoints.contains(where: { !$0.outcome.isAlive }) { return false }
        switch inUse {
        case .tags(let t):            return !t.isEmpty
        case .clashSilent:            return false
        case .nothingSelected(let n): return n == 0   // включать нечего — не авария
        }
    }

    /// P-17: можно ли считать, что машина видит сеть. `nil` — проба не
    /// запускалась (ядро видит сеть само), `viaTunnel` — измерение
    /// недействительно. В обоих случаях восстановление НЕ блокируем: иначе
    /// мёртвый туннель навсегда остался бы без рестарта.
    public static func hostReachable(_ h: HostOutcome?) -> Bool {
        guard let h else { return true }
        switch h {
        case .alive, .viaTunnel, .inconclusive: return true
        case .noDefaultRoute, .interfaceUnknown, .unreachable: return false
        }
    }

    /// тело ответа ядра в лог: без переводов строк и с обрезкой
    static func clip(_ s: String, limit: Int = 80) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
                   .replacingOccurrences(of: "\r", with: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}
