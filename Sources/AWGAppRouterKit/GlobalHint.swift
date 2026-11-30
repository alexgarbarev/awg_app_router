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
    /// choice — выбор пользователя ("direct" или id сервера), actual — факт
    /// демона ("direct"|"block"|""|"srv-N"), serverName — отображаемое имя
    /// выбранного сервера (для удалённого — «удалённый сервер»), serverPhase —
    /// фаза выбранного сервера из снимка (nil = данных нет), actualName — имя
    /// фактического сервера из снимка (для строк «не применено»).
    public static func text(mode: TunnelMode, choice: String, actual: String,
                            serverName: String, serverPhase: ServerPhase?,
                            actualName: String? = nil) -> (String, GlobalHintTone) {
        // Инцидент 30.11: выбор есть, а ядро живёт СТАРЫМ конфигом (новый был
        // отвергнут) — показывать выбранный режим как действующий запрещено.
        // actual == "block" — не рассогласование, а семантика выключенного
        // сервера (свой ряд ниже); пустой actual — ядро молчит/поднимается.
        if mode != .off, !actual.isEmpty, actual != choice, actual != "block" {
            let chosen = choice == "direct" ? "Напрямую" : "«\(serverName)»"
            let real = actual == "direct" ? "напрямую" : "через «\(actualName ?? actual)»"
            return ("⚠ выбрано \(chosen), фактически \(real) — выбор не применён. "
                    + "Нажмите ⟳ или переключите заново", .danger)
        }
        guard choice != "direct" else {
            return ("напрямую через роутер — обычный режим: DNS роутера, "
                    + "zapret/hydra работают", .neutral)
        }
        if mode == .off {
            return ("ядро выключено — при включении защиты остальной трафик "
                    + "пойдёт через «\(serverName)»", .neutral)
        }
        switch actual {
        case "block":
            return ("⚠ «\(serverName)» выключен или удалён — весь остальной трафик МОЛЧИТ "
                    + "(не утекает наружу). Включите сервер или выберите «Напрямую»",
                    .danger)
        case "":
            return ("туннель поднимается — до подключения остальной трафик стоит",
                    .warning)
        default:
            if let ph = serverPhase, ph != .up {
                return ("через «\(serverName)», но сервер не отвечает — трафик молчит. "
                        + "Побег: выберите «Напрямую»", .warning)
            }
            return ("через «\(serverName)» · DNS — сервера, локальная сеть — напрямую",
                    .neutral)
        }
    }
}
