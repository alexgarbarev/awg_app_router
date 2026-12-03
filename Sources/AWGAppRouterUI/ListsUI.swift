import AppKit
import AWGAppRouterKit

/// Чистая (без view) логика вкладки «Списки»: из чего собирается попап
/// маршрута, что показать в сводке строки и в колонке «Куда». Вынесено из
/// MainViewController, чтобы проверять юнит-тестами (ListsUITests), а не
/// ручным проглядыванием окна.
enum ListsUI {
    static let autoID = ""         // «первый включённый сервер» — семантика модели
    static let directID = "direct" // явный прямой путь (жив и в тюрьме)

    struct PopupItem { let title: String; let id: String }

    /// Порядок: Авто, [сирота], Direct, серверы (выключенные видны с пометкой —
    /// пин на них деградирует в block, и пользователь должен видеть это ДО
    /// выбора). orphan — текущий serverID, которого нет среди серверов
    /// (сервер удалили): отдельный пункт с ⚠, чтобы сохранения редактора не
    /// перекраивало маршрут в «Авто» молча (ревью lists L-4)
    static func popupItems(servers: [ServerSpec], orphan: String = "") -> [PopupItem] {
        var items = [PopupItem(title: NSLocalizedString("Авто (первый включённый)", comment: ""), id: autoID)]
        if !orphan.isEmpty, orphan != directID, !servers.contains(where: { $0.id == orphan }) {
            items.append(PopupItem(title: String(format: NSLocalizedString("⚠ %1@ (сервер удалён)", comment: ""), orphan), id: orphan))
        }
        // LR-20 (живое замечание): в русском UI — «Напрямую» (так же в
        // «Остальном трафике»), id остаётся технический "direct"
        items.append(PopupItem(title: NSLocalizedString("Напрямую", comment: ""), id: directID))
        items += servers.map { PopupItem(title: $0.enabled ? $0.name : "\($0.name) (выключен)",
                                          id: $0.id) }
        return items
    }

    /// индекс выделения; неизвестный id (сервер удалился) — «Авто», а не
    /// «первая попавшаяся» (GUI не должен молча менять маршрут)
    static func popupSelectionIndex(id: String, items: [PopupItem]) -> Int {
        items.firstIndex { $0.id == id } ?? 0
    }

    /// сводка «что реально уедет в ядро» (после нормализации), а не «что
    /// напечатано»: дубли и пустые строки не считаются
    static func countSummary(_ list: AddressRule) -> String {
        let d = list.normalizedDomains.count, c = list.normalizedCIDRs.count
        if d == 0 && c == 0 { return NSLocalizedString("пуст", comment: "") }
        var parts: [String] = []
        if d > 0 { parts.append("\(d) \(plural(d, "домен", "домена", "доменов"))") }
        if c > 0 { parts.append("\(c) CIDR") }
        return parts.joined(separator: " · ")
    }

    /// какие строки НЕ попадут в конфиг (пустые/дубли/CIDR мимо netip) —
    /// честный показ вставки из буфера (ревью ④ F-3)
    static func droppedDomains(_ list: AddressRule) -> [String] { list.droppedDomains }
    static func droppedCIDRs(_ list: AddressRule) -> [String] { list.droppedCIDRs }

    /// строка честного предупреждения в редакторе/тултипе строки
    static func honestNote(_ list: AddressRule) -> String {
        let dd = list.droppedDomains.count, dc = list.droppedCIDRs.count
        guard dd > 0 || dc > 0 else { return "" }
        var parts: [String] = []
        if dd > 0 { parts.append("\(dd) домен(ов)") }
        if dc > 0 { parts.append("\(dc) CIDR") }
        return NSLocalizedString("⚠ не уедут в ядро (дубли/битые): ", comment: "") + parts.joined(separator: ", ")
    }

    enum RouteColor { case gray, orange, green, red }

    /// колонка «Куда»: ЧЕСТНЫЙ текст из снимка демона (факт), а не из Store
    /// (желание). state == nil — демонов снимок ещё не приходил: рисуем
    /// желаемое и openly признаём это в тултипе.
    static func routeText(list: AddressRule, state: ListRouteState?,
                          items: [PopupItem]) -> (text: String, color: RouteColor,
                                                  apply: Bool, toolTip: String) {
        func title(_ id: String) -> String {
            items.first { $0.id == id }?.title ?? id
        }
        guard let st = state else {
            return ("→ \(title(list.serverID == autoID ? autoID : list.serverID))",
                    .gray, false,
                    NSLocalizedString("желаемый выбор из настроек; демон ещё не сообщил фактический маршрут", comment: ""))
        }
        let base: (String, RouteColor)
        switch st.actual {
        case "":     base = (NSLocalizedString("ждём туннель…", comment: ""), .orange)
        case "block": base = (NSLocalizedString("молчит (сервер недоступен)", comment: ""), .red)
        case directID: base = (NSLocalizedString("Напрямую", comment: ""), .green)
        default:     base = (st.carrying
                             ? String(format: NSLocalizedString("туннель · %1@", comment: ""), title(st.actual))
                             : String(format: NSLocalizedString("туннель · %1@ (не жив)", comment: ""), title(st.actual)),
                             st.carrying ? .green : .orange)
        }
        // применяю = факт расходится с желанием (пока PUT не доехал)
        let apply = st.desired != st.actual
        return (base.0, base.1, apply,
                String(format: NSLocalizedString("маршрут: %1@ · в ядре сейчас: %2@", comment: ""),
                       title(st.desired), st.actual.isEmpty ? "—" : title(st.actual)))
    }

    private static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let m10 = n % 10, m100 = n % 100
        if m10 == 1 && m100 != 11 { return one }
        if (2...4).contains(m10) && !(12...14).contains(m100) { return few }
        return many
    }
}
