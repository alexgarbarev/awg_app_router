import Foundation

/// результат мутации демона: ok = «намерение сохранено/применено», НЕ «функция
/// отработала» (инцидент 30.11: reply(true) при отвергнутом ядром конфиге).
public struct ApplyResult: Equatable {
    public let ok: Bool
    public let msg: String
    private init(_ ok: Bool, _ msg: String) { self.ok = ok; self.msg = msg }
    public static func ok(_ msg: String = "") -> ApplyResult { ApplyResult(true, msg) }
    public static func fail(_ msg: String) -> ApplyResult { ApplyResult(false, msg) }
}

/// ожидание «цель глобального переключения достигнута» — чистая таблица
/// (реестр F-7: удалённая во время ожидания цель терминальна, а не 25 с спиннера)
public enum GlobalSettle {
    /// targetGone — цели нет ни в store, ни в снимке (сервер удалён в полёте)
    public static func settled(choice: String, _ s: DaemonState, _ targetGone: Bool) -> Bool {
        if s.globalActual == choice {
            if s.mode == .off { return true }        // в off выбор лишь сохранён
            // выключенный сервер: целью является САМО молчание — live ждать нечего
            if choice != "direct", s.server(choice)?.enabled == false { return true }
            guard s.tunUp, !s.sealed else { return false }
            if choice == "direct" { return true }
            return s.server(choice)?.phase == .up
        }
        // цель удалена из GUI и из снимка — демону некуда приходить:
        // блок/пусто есть финал, крутить спиннер «не поднялось» запрещено
        return choice != "direct" && targetGone && s.server(choice) == nil
    }
}

/// F-2 (ревью): каким режимом пушить sync при клике «Подключить». Угадывать
/// `.running` без снимка запрещено — это выводило ядро из off без «Включить защиту».
public enum ConnectSync {
    public enum Action: Equatable {
        case pullFirst   // снимка нет — сначала честный pull, пуш позже
        case saveOnly    // демон в off: сохраняем, ядро не будим
        case apply       // running: пушим фактический режим
    }
    public static func decide(mode: TunnelMode?) -> Action {
        guard let m = mode else { return .pullFirst }
        return m == .off ? .saveOnly : .apply
    }
}
