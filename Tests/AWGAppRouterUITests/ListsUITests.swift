import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Чистая логика вкладки «Списки» (ListsUI): попап маршрута, честная сводка
/// записей (класс F-3: GUI не врёт про отброшенный мусор), текст маршрута
/// из снимка. Рендер NSTableView — за кадром (проверяется ручным прогоном).
final class ListsUITests: XCTestCase {

    private func srv(_ id: String, _ name: String, enabled: Bool = true) -> ServerSpec {
        ServerSpec(id: id, name: name, confText: "x", enabled: enabled)
    }

    // MARK: попап «Куда»

    func testPopupOrderAndIDs() {
        let items = ListsUI.popupItems(servers: [srv("srv-1", "Амстердам"),
                                                 srv("srv-2", "Рига", enabled: false)])
        XCTAssertEqual(items.map(\.id), ["", "direct", "srv-1", "srv-2"])
        // LR-20 (живое замечание): англизм «Direct» в русском UI — пишем
        // «Напрямую» (в попапе «Остальной трафик» уже так)
        XCTAssertEqual(items.map(\.title), ["Авто (первый включённый)", "Напрямую",
                                            "Амстердам", "Рига (выключен)"])
    }

    func testPopupSelectionFallsBackToAuto() {
        // несуществующий id (сервер удалился) — выделение не уезжает на первую
        // попавшуюся запись молча: выбранный индекс обязан быть «Авто»
        let sel = ListsUI.popupSelectionIndex(id: "srv-9", items:
            ListsUI.popupItems(servers: [srv("srv-1", "A")]))
        XCTAssertEqual(sel, 0)
        XCTAssertEqual(ListsUI.popupSelectionIndex(id: "direct", items:
            ListsUI.popupItems(servers: [srv("srv-1", "A")])), 1)
        XCTAssertEqual(ListsUI.popupSelectionIndex(id: "srv-1", items:
            ListsUI.popupItems(servers: [srv("srv-1", "A")])), 2)
    }

    /// сирота (сервер удалён) не должен молча перекраиваться в «Авто» при
    /// любом сохранении редактора: отдельный пункт с предупреждением, id
    /// сохраняется пока пользователь сам не выберет другое (ревью lists L-4)
    func testOrphanServerKeepsOwnItemAndIdentity() {
        let items = ListsUI.popupItems(servers: [srv("srv-1", "A")], orphan: "srv-9")
        XCTAssertEqual(items.map(\.id), ["", "srv-9", "direct", "srv-1"])
        XCTAssertTrue(items[1].title.contains("⚠"), items[1].title)
        XCTAssertEqual(ListsUI.popupSelectionIndex(id: "srv-9", items: items), 1)
        // известный id / «авто» / direct — ничего лишнего
        XCTAssertEqual(ListsUI.popupItems(servers: [srv("srv-1", "A")],
                                          orphan: "srv-1").count, 3)
        XCTAssertEqual(ListsUI.popupItems(servers: [srv("srv-1", "A")],
                                          orphan: "").count, 3)
        XCTAssertEqual(ListsUI.popupItems(servers: [srv("srv-1", "A")],
                                          orphan: "direct").count, 3)
    }

    // MARK: сводка записей (честный показ)

    func testCountSummaryCountsNormalizedOnly() {
        // нормализация схлопнет *.a.com с a.com: показываем ЧТО реально уедет
        let l = AddressRule(name: "L", domains: ["*.a.com", "a.com", " b.com "],
                            cidrs: ["203.0.113.0/24", "10.0.0.0/08"])
        XCTAssertEqual(ListsUI.countSummary(l), "2 домен(ов) · 1 CIDR")
        XCTAssertEqual(ListsUI.countSummary(AddressRule(name: "L")), "пуст")
    }

    func testDroppedListsTellWhichLinesDied() {
        let l = AddressRule(name: "L", domains: ["a.com", "*.a.com", "", "  "],
                            cidrs: ["8.8.8.8/32", "неcidr", "010.0.0.0/8"])
        // дубль (после нормализации) и битые CIDR — «не уедут»; пустые
        // строки — разделители, не дропнутые записи (LR-9: пустое поле
        // обязано молчать, а не врать «1 домен(ов)»)
        XCTAssertEqual(ListsUI.droppedDomains(l), ["*.a.com"])
        XCTAssertEqual(ListsUI.droppedCIDRs(l), ["неcidr", "010.0.0.0/8"])
        let note = ListsUI.honestNote(l)
        XCTAssertTrue(note.contains("⚠"), note)
        XCTAssertTrue(note.contains("CIDR"), note)
    }

    func testHonestNoteEmptyWhenNothingDropped() {
        let l = AddressRule(name: "L", domains: ["a.com"], cidrs: ["8.8.8.8/32"])
        XCTAssertEqual(ListsUI.honestNote(l), "")
    }

    // MARK: маршрут строки из снимка

    private static let items = ListsUI.popupItems(servers:
        [ServerSpec(id: "srv-1", name: "Амстердам", confText: "x", enabled: true)])

    func testRouteTextFromSnapshot() {
        let l = AddressRule(name: "L", domains: ["a.com"], serverID: "srv-1")
        let up = ListRouteState(name: "L", selector: "list-0", desired: "srv-1",
                                actual: "srv-1", carrying: true)
        let r = ListsUI.routeText(list: l, state: up, items: Self.items)
        XCTAssertEqual(r.text, "туннель · Амстердам")
        XCTAssertFalse(r.apply)

        let pending = ListRouteState(name: "L", selector: "list-0", desired: "srv-1",
                                     actual: "block", carrying: false)
        let p = ListsUI.routeText(list: l, state: pending, items: Self.items)
        XCTAssertTrue(p.apply, "desired≠actual — «применяю»")

        let block = ListRouteState(name: "L", selector: "list-0", desired: "block",
                                   actual: "block", carrying: false)
        let b = ListsUI.routeText(list: l, state: block, items: Self.items)
        XCTAssertEqual(b.text, "молчит (сервер недоступен)")

        let direct = ListRouteState(name: "L", selector: "list-0", desired: "direct",
                                    actual: "direct", carrying: false)
        let d = ListsUI.routeText(list: l, state: direct, items: Self.items)
        XCTAssertEqual(d.text, "Напрямую")
    }

    /// нет снимка (старый демон/пустой generation) — рисуем ЖЕЛАЕМОЕ из Store,
    /// но тултип обязан честно сказать, что это предположение, а не факт
    func testRouteTextWithoutSnapshotIsHonestGuess() {
        let l = AddressRule(name: "L", domains: ["a.com"], serverID: "srv-1")
        let r = ListsUI.routeText(list: l, state: nil, items: Self.items)
        XCTAssertEqual(r.text, "→ Амстердам")
        XCTAssertTrue(r.toolTip.contains("демон ещё не сообщил"))
    }
}
