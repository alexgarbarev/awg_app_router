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

/// Событийные строки lastError, общие для писателя (Supervisor) и очистителя
/// (StaleError): литералы в двух модулях расходились молча (ревью R-3, 16.12 —
/// именно так залипли P-14/P-15 после смены текста). Правьте здесь — обе
/// стороны идут за константой.
public enum EventErrors {
    /// P-15: уведомление о запущенном рестарте (точное сообщение)
    public static let tunnelNotReviving = "туннель не оживает — перезапускаю"
    /// P-14: то же для «машина видит сеть, ядро — нет»
    public static let coreSeesNoNetwork = "ядро не видит сеть — перезапускаю"
    /// hot-DNS provider-свап: отказ конкретной попытки (дальше — перечисление
    /// тегов и пояснение; префикс общий, R-1 ревью 16.12)
    public static let dnsRolesNotDelivered = "не все DNS-роли доехали до Direct"
}

/// «Протухшие» ошибки применения: относятся к ПОСЛЕДНЕЙ попытке применить,
/// поэтому успешное применение снимает их (инцидент 30.11: «конфиг: ядро
/// отвергло» висело в статусе вечно, хотя следующие применений прошли).
/// Perma-ошибки («битый conf», «не разрешился эндпоинт») описывают текущее
/// состояние мира, а не попытку — их успех apply не отменяет. «box exited» —
/// событие прошлого краша: успешное применение значит ядро снова живо.
public enum StaleError {
    private static let transientPrefixes = [
        "конфиг:", "не могу разложить", "ядро не отвечает", "ядро не приня",
        "ядро приняло", "box exited", "spawn box",
        // 16.12 (жалоба хостера, R-1 ревью): отказ hot-DNS свапа — событийный
        // текст конкретной попытки, залипал после успешно применённой поздней
        // попытки. Успех apply его снимает.
        //
        // Сообщения связности P-14/P-15 («ядро не видит сеть — перезапускаю»,
        // «туннель не оживает — перезапускаю») сюда НЕ входят намеренно (21.12):
        // успех apply означает «ядро запущено», а не «туннель жив» — при
        // мёртвом туннеле строка врала бы «всё хорошо» до следующего
        // разрешённого рестарта (backoff 30–300 с), а без apply (туннель
        // поднялся сам, сеть лежит, защита выключена) её не снимал никто.
        // Их снимает состояние мира: clearedWhenCoreSeesNetwork /
        // clearedWhenTunnelsAlive / clearedWhenNoRestartPending ниже.
        EventErrors.dnsRolesNotDelivered,
    ]
    public static func clearedAfterSuccess(_ lastError: String) -> String {
        for p in transientPrefixes where lastError.hasPrefix(p) { return "" }
        return lastError
    }

    /// F-15/F-22 (ревью-раунды 3/4): успех apply НЕ снимает ошибку, написанную
    /// В ТОМ ЖЕ вызове (hot-select при отвергнутых PUT пишет «ядро не приняло…»
    /// и возвращает ok — «туннели поднимаются»): стереть её = снова ложное ok.
    /// Признаком «написано в этом вызове» служит ФАКТ записи (версия-счётчик у
    /// демона), а не сравнение текстов: F-22 — повторный отказ пишет идентичный
    /// текст, и строковое сравнение стирало его как «залипший» (чётные повторы
    /// молчали). Снимается только неизменённый хвост прошлых попыток.
    public static func clearedAfterSuccess(_ current: String, touchedDuringApply: Bool) -> String {
        touchedDuringApply ? current : clearedAfterSuccess(current)
    }

    /// P-14/P-15 (21.12): сообщения связности — «ядро не видит сеть —
    /// перезапускаю» и «туннель не оживает — перезапускаю» — описывают
    /// РЕШЕНИЕ перезапустить ядро, а не состояние мира. Успешный apply их
    /// намеренно НЕ снимает (после рестарта туннель может быть ещё мёртв),
    /// но больше их не снимал никто: текст «перезапускаю» висел в lastError
    /// вечно и через Диагностику, шапку окна (вкладка «Туннели») и трей
    /// показывал рестарт, которого давно нет, при живом туннеле.
    /// v1.6.1 (16.12) снимал их при успешном apply — этот путь закрыт
    /// намеренно (см. комментарий в transientPrefixes): снимает состояние мира.
    private static let coreBlindPrefix = "ядро не видит сеть"
    private static let tunnelDeadPrefix = "туннель не оживает"

    /// ядро снова видит сеть (P-14) — сообщение о слепоте ядра снимается
    public static func clearedWhenCoreSeesNetwork(_ lastError: String) -> String {
        lastError.hasPrefix(coreBlindPrefix) ? "" : lastError
    }

    /// все используемые туннели ответили пробой (P-15)
    public static func clearedWhenTunnelsAlive(_ lastError: String) -> String {
        lastError.hasPrefix(tunnelDeadPrefix) ? "" : lastError
    }

    /// рестарта не будет: сеть машины лежит (перезапуск не поможет) либо
    /// защита выключена/ядра нет — «перезапускаю» перестало быть правдой
    public static func clearedWhenNoRestartPending(_ lastError: String) -> String {
        (lastError.hasPrefix(coreBlindPrefix) || lastError.hasPrefix(tunnelDeadPrefix))
            ? "" : lastError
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
