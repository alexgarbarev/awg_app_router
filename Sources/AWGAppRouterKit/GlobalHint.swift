import Foundation

/// «Таблица истинности» подсказки глобального режима — ЧИСТАЯ логика,
/// отделённая от AppKit (урок ручного теста 30.11: состояние UI расходилось
/// с реальностью; тексты-состояния теперь покрываются тестами здесь, а GUI
/// обязан только отобразить результат).
public enum GlobalHintTone: Sendable {
    case neutral    // обычный второстепенный текст
    case warning    // оранжевый: требует внимания, но не поломка
    case danger     // красный: трафик молчит / защита иная, чем кажется
}

public enum GlobalHint {
    /// v21 (фича 1): ворнинг у «Остального трафика» — детектор увидел fake-IP
    /// роутера, а галочка перехвата выключена. nil — показывать нечего
    /// (чисто / перехват уже включён / данных нет). Таблица истинности здесь,
    /// GUI обязан только отобразить (урок 30.11).
    public static func routerFakeIPWarning(dnsIntercept: Bool,
                                           routerFakeIP: Bool) -> String? {
        guard routerFakeIP, !dnsIntercept else { return nil }
        return NSLocalizedString("⚠ Роутер раздаёт fake-IP: приложения по имени (curl, CLI) резолвятся у роутера, а не через туннель. Включите «Перехватывать системный DNS» в Настройках", comment: "")
    }

    /// choice — выбор пользователя ("direct" или id сервера), actual — факт
    /// демона ("direct"|"block"|""|"srv-N"), serverName — отображаемое имя
    /// выбранного сервера (для удалённого — «удалённый сервер»), serverPhase —
    /// фаза выбранного сервера из снимка (nil = данных нет), actualName — имя
    /// фактического сервера из снимка (для строк «не применено»), pending —
    /// GUI ждёт применения переключения (startPoll): рассогласование choice/
    /// actual в этом окне — штатный процесс, а не поломка (замер видео 02.12:
    /// красный «не применён» встречал каждое нормальное переключение).
    public static func text(mode: TunnelMode, choice: String, actual: String,
                            serverName: String, serverPhase: ServerPhase?,
                            actualName: String? = nil,
                            pending: Bool = false) -> (String, GlobalHintTone) {
        let directWord = NSLocalizedString("напрямую", comment: "")
        let viaFormat = NSLocalizedString("через «%1@»", comment: "")
        func via(_ name: String) -> String { String(format: viaFormat, name) }

        // Инцидент 30.11: выбор есть, а ядро живёт СТАРЫМ конфигом (новый был
        // отвергнут) — показывать выбранный режим как действующий запрещено.
        // actual == "block" — не рассогласование, а семантика выключенного
        // сервера (свой ряд ниже); пустой actual — ядро молчит/поднимается.
        if mode != .off, !actual.isEmpty, actual != choice, actual != "block" {
            let real = actual == "direct" ? directWord : via(actualName ?? actual)
            if pending {
                // Штатное окно применения (замер видео 02.12: клик → зелёный
                // ~1–2 с при применении ядром за 45 мс): цель ещё не достигнута
                // — это ПРОЦЕСС. Красный «не применён / нажмите ⟳» здесь врал
                // при каждом нормальном переключении (кадры 62–201).
                let to = choice == "direct"
                    ? NSLocalizedString("на Напрямую", comment: "")
                    : String(format: NSLocalizedString("«%1@»", comment: ""), serverName)
                return (String(format: NSLocalizedString("⏳ переключаю %1@ — сейчас %2@; подождите", comment: ""), to, real), .warning)
            }
            let chosen = choice == "direct"
                ? NSLocalizedString("Напрямую", comment: "")
                : String(format: NSLocalizedString("«%1@»", comment: ""), serverName)
            return (String(format: NSLocalizedString("⚠ выбрано %1@, фактически %2@ — выбор не применён. Нажмите ⟳ или переключите заново", comment: ""), chosen, real), .danger)
        }
        guard choice != "direct" else {
            return (NSLocalizedString("напрямую — обычный режим, без туннеля", comment: ""), .neutral)
        }
        if mode == .off {
            return (String(format: NSLocalizedString("ядро выключено — при включении защиты остальной трафик пойдёт через «%1@»", comment: ""), serverName), .neutral)
        }
        switch actual {
        case "block":
            return (String(format: NSLocalizedString("⚠ «%1@» выключен или удалён — остальной трафик заблокирован и не уходит наружу. Включите сервер или выберите «Напрямую»", comment: ""), serverName), .danger)
        case "":
            return (NSLocalizedString("туннель поднимается — до подключения остальной трафик заблокирован", comment: ""), .warning)
        default:
            if let ph = serverPhase, ph != .up {
                return (String(format: NSLocalizedString("через «%1@», но сервер не отвечает — трафик заблокирован. Чтобы восстановить доступ, выберите «Напрямую»", comment: ""), serverName), .warning)
            }
            return (String(format: NSLocalizedString("через «%1@» · DNS через сервер, локальная сеть — напрямую", comment: ""), serverName), .neutral)
        }
    }
}
