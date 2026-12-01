import AppKit
import AWGAppRouterKit
@testable import AWGAppRouterUI

// Честный зонд (LR-8/11/13): НЕ XCTest-песочница. Реальный процесс-приложение:
// activation, runModal, NSApp.postEvent/performKeyEquivalent — события идут
// через настоящую очередь и NSApplication-диспетчеризацию, как у пользователя.
// Запуск: scripts/ui-probe.sh. Выход 0 = всё живо, 1 = репро бага.
// Это и есть ручной прогон для живого ревью: XCTest ранлупа не имеет, его
// «зелёные» клик-тесты врали именно поэтому.

func findView(_ root: NSView, _ id: String) -> NSView? {
    if root.identifier?.rawValue == id { return root }
    for s in root.subviews { if let v = findView(s, id) { return v } }
    return nil
}

func log(_ m: String) {
    FileHandle.standardError.write(("PROBE " + m + "\n").data(using: .utf8)!)
}

var failures = 0
var ranChecks = 0
let expectedChecks = 12  // ровно столько check() обязан вызвать сценарий;
                         // пропущенный чек = дыра «зелёного» прогона (урок LR-13)
func check(_ cond: Bool, _ what: String) {
    ranChecks += 1
    log((cond ? "ok   " : "FAIL ") + what)
    if !cond { failures += 1 }
}

/// scheduledTimer живёт в default mode и в МОДАЛЬНОМ ранлупе не горит —
/// только common (modalPanel входит в common)
func after(_ t: TimeInterval, _ body: @escaping () -> Void) {
    let timer = Timer(timeInterval: t, repeats: false) { _ in body() }
    RunLoop.main.add(timer, forMode: .common)
}

func keyEvent(_ chars: String, _ mods: NSEvent.ModifierFlags, code: UInt16) -> NSEvent? {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                     windowNumber: 0, context: nil, characters: chars,
                     charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
}

/// хост-приложение для менюшных селекторов (responder chain должна доставлять)
final class ProbeApp: NSObject, NSApplicationDelegate {
    var settingsOpens = 0
    var showWindowOpens = 0
    @objc func showSettingsWindow(_ sender: Any?) { settingsOpens += 1 }
    @objc func showWindow() { showWindowOpens += 1 }
    @objc func connectToggled() {}
    @objc func showDiagnosticsWindow(_ sender: Any?) {}
    @objc func updateAppMenuStatus(_ sender: Any?) {}
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)          // как LSUIElement у бандла
var tabBefore = "nil"
var tabBeforeID: ObjectIdentifier?
let host = ProbeApp()
app.delegate = host
// боевой комплект: то же меню, что ставит AppDelegate
NSApp.mainMenu = AppMenu.main(extras: [
    AppMenu.Extra(title: "…", action: Selector(("updateAppMenuStatus:")), target: host),
    .separator,
    AppMenu.Extra(title: "Показать", action: Selector(("showWindow")), keyEquivalent: "s"),
    AppMenu.Extra(title: "Подключиться", action: Selector(("connectToggled"))),
    AppMenu.Extra(title: "Диагностика…", action: Selector(("showDiagnosticsWindow:"))),
], host: nil)

let e = ListEditor()
e.build(initial: nil, servers: [ServerSpec(id: "s1", name: "офис", confText: "x", enabled: true)])
let win = e.window!

// LR-16: настоящий statusItem ровно в AppState AppDelegate (statusItem.menu =
// общее меню «Управление»): живой скрин пользователя — при открытом МОДАЛЬНОМ
// «Новый список» весь трей серый и нет «Выйти»
let tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
tray.menu = AppMenu.controlMenu

NSApp.activate(ignoringOtherApps: true)

// клик по центру «Домены» на 0.6с; фокус+⌘A на 1.0с; Tab на 1.05с; ⌘, на 1.6с;
// фаза LR-8 (фон+первый клик) 2.0–2.5с; финал 2.5с
after(0.6) {
    log("before click: active=\(NSApp.isActive) key=\(win.isKeyWindow) "
        + "responder=\(String(describing: win.firstResponder.map { String(describing: type(of: $0)) }))")
    guard let scroll = findView(win.contentView!, "le-dscroll") as? NSScrollView,
          let tv = scroll.documentView as? NSTextView else { log("FAIL нет le-dscroll"); failures += 1; return }
    tv.string = "альфа бета"     // ⌘A есть что выделять
    let p = win.contentView!.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), from: scroll)
    let hit = win.contentView!.hitTest(p)
    log("hit=\(String(describing: hit.map { String(describing: type(of: $0)) })) tvInView=\(tv.window === win)")
    for t: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
        if let ev = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: 0,
                                       windowNumber: win.windowNumber, context: nil,
                                       eventNumber: 0, clickCount: 1, pressure: 1) {
            NSApp.postEvent(ev, atStart: false)
        }
    }
}
after(1.0) {
    guard let scroll = findView(win.contentView!, "le-dscroll") as? NSScrollView,
          let tv = scroll.documentView as? NSTextView else { return }
    let fr = win.firstResponder
    check((fr as AnyObject) === tv,
          "клик по «Домены» дал фокус на tv (responder=\(String(describing: fr.map { String(describing: type(of: $0)) })))")
    check(win.isKeyWindow, "окно key в ранлупе (active=\(NSApp.isActive))")
    // ⌘A сквозь ГЛАВНОЕ МЕНЮ — ровно путь живой клавиатуры (performKeyEquivalent)
    if let cmdA = keyEvent("a", [.command], code: 0) {
        let consumed = NSApp.mainMenu?.performKeyEquivalent(with: cmdA) ?? false
        check(consumed, "меню перехватило ⌘A (performKeyEquivalent)")
        check(tv.selectedRange().length == tv.string.count,
              "⌘A выделил весь текст в «Домены» (sel=\(tv.selectedRange().length)/\(tv.string.count))")
    }
    // ⌘V должен маршрутиться (в буфере пусто — ok, что просто не вставляет,
    // но menuItem обязан быть enabled: проверям маршрут, не эффект)
    let pasteItem = NSApp.mainMenu?.items.compactMap(\.submenu)
        .flatMap(\.items).first { $0.action == #selector(NSText.paste(_:)) }
    check(pasteItem.map { $0.isEnabled || $0.target == nil } ?? false,
          "пункт «Вставить» существует и nil-target (⌘V жив) — pasteItem=\(String(describing: pasteItem?.isEnabled))")
}
after(1.05) {
    if let fr = win.firstResponder { tabBeforeID = ObjectIdentifier(fr) }
    tabBefore = win.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    log("tab: before=\(tabBefore) id=\(tabBeforeID.map { String(describing: $0) } ?? "nil")")
    guard let ev = keyEvent("\t", [], code: 48) else { return }
    NSApp.postEvent(ev, atStart: false)
}
after(1.25) {
    // сравнение ЛИЧНОСТЕЙ (ObjectIdentifier): соседи по форме одного класса,
    // имена типов «не видят» перехода Домены→IP (урок лживых проверок LR-13)
    let afterID = win.firstResponder.map { ObjectIdentifier($0) }
    let afterRes = win.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    let moved = afterID != nil && afterID != tabBeforeID
    check(moved, "Tab перевёл фокус на другой view: \(tabBefore) → \(afterRes)")
}
after(1.6) {
    // ⌘, = «Настройки…» обязан дойти до хоста через responder chain
    if let cmdComma = keyEvent(",", [.command], code: 41) {
        let consumed = NSApp.mainMenu?.performKeyEquivalent(with: cmdComma) ?? false
        check(consumed, "меню перехватило ⌘, (пункт «Настройки…» существует)")
    }
    check(host.settingsOpens > 0,
          "⌘, дошёл до приложения: showSettingsWindow: вызван \(host.settingsOpens) раз(а)")
}

// ── фаза LR-8 (зазор зонда, найденный ревью): первый клик по НЕключевому
// окну. Раньше клик прилетал в уже key-окно — сам гейт acceptsFirstMouse
// сценарием не проверялся. Симуляция фона: приложение уходит из active,
// окно теряет Key; клик обязан и приняться, и вернуть окну Key/Active.
// Координаты — экранные (win.convertToScreen): диспетчеризация postEvent
// идёт по ним, как у настоящей мыши, а не по windowNumber-подсказке.
var nonKeyAtClick = false
after(2.0) {
    // LR-15: до клика фокус ОБЯЗАНО быть не на «Домены» — иначе чек «фокус
    // на Домены» проходится по инерции и мёртвый клик (оверханг) засчитывается
    // зелёным: ровно так зонд и врал, пока живьём поля были мертвы
    if let name = findView(win.contentView!, "le-name") {
        win.makeFirstResponder(name)
    }
    let fr0 = win.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    log("LR-8 фаза: фокус до клика \(fr0)")
    NSApp.deactivate()
}
after(2.05) {
    nonKeyAtClick = !win.isKeyWindow
    log("LR-8 фаза: до клика key=\(win.isKeyWindow) active=\(NSApp.isActive)")
    guard let scroll = findView(win.contentView!, "le-dscroll") as? NSScrollView else { return }
    // LR-15 геометрия (log, не чек): живьём tv сжимался до высоты текста и
    // центр бокса резолвился в _NSClipViewOverhangView — here must be filled
    if let tv = scroll.documentView {
        let pLog = win.contentView!.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY),
                                            from: scroll)
        let hit = win.contentView!.hitTest(pLog)
        log("геометрия: tv=\(tv.frame.height)pt clip=\(scroll.contentView.bounds.height)pt "
            + "hit-в-центр=\(hit.map { String(describing: type(of: $0)) } ?? "nil")")
    }
    let pWin = win.contentView!.convert(
        NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), from: scroll)
    // up-событие уходит в НАСТОЯЩУЮ очередь: трекинг внутри mouseDown вынет
    // его оттуда (в синхронном XCTest его нечем было вынуть — там тест и врал);
    // down доставляем окну напрямую: маршрутизация NSApp по фоновым окнам —
    // прерогатива window server, синтетикой не воспроизводится (живьём —
    // лог «AWGAppRouter: first-mouse»). Садимся точно в NSWindow.sendEvent,
    // где живёт гейт acceptsFirstMouse: неключевое окно + hitTest + gate.
    if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: pWin, modifierFlags: [],
                                   timestamp: 0, windowNumber: win.windowNumber, context: nil,
                                   eventNumber: 0, clickCount: 1, pressure: 1) {
        NSApp.postEvent(up, atStart: false)
    }
    if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: pWin, modifierFlags: [],
                                     timestamp: 0, windowNumber: win.windowNumber, context: nil,
                                     eventNumber: 0, clickCount: 1, pressure: 1) {
        win.sendEvent(down)
    }
}
// ── фаза LR-16 (живой скрин: трей весь серый при открытом «Новый список»).
// Настоящий statusItem открыт, пока главный тред в runModal редактора — ровно
// состояние пользователя. Первый прогон показал: в модали, но ACTIVE-приложении
// пункты живы (умирает только отсутствующий terminate:). Живой же тред — в
// ФОНОВОМ (по-настоящему неактивном) процессе. Активируем Finder и проверяем
// валидацию уже из реального фона: синтетический deactivate() процесса из
// терминала фокус не отдаёт (active=true после него) — ложная симуляция.
after(2.35) {
    _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
        .first?.activate(options: [])
}
after(2.45) {
    log("LR-16: фон? active=\(NSApp.isActive) key=\(win.isKeyWindow)")
    guard let m = tray.menu else {
        check(false, "меню на statusItem есть")
        check(false, "клик трея в фоновой модали доставлен хосту")
        return
    }
    m.update()
    let sels = ["showWindow", "showDiagnosticsWindow:", "terminate:"]
    let dead = sels.filter { name in
        !m.items.contains { $0.action == Selector((name)) && $0.isEnabled }
    }
    check(dead.isEmpty,
          "трей жив в фоновой модали (Показать/Диагностика…/Выйти enabled), мёртвые: \(dead)")
    let sent: Bool
    if let it = m.items.first(where: { $0.action == Selector(("showWindow")) }),
       let a = it.action {
        sent = NSApp.sendAction(a, to: it.target, from: it)
    } else { sent = false }
    check(sent && host.showWindowOpens == 1,
          "клик «Показать» в фоновой модали доставлен хосту (showWindowOpens=\(host.showWindowOpens))")
}
after(2.5) {
    guard let scroll = findView(win.contentView!, "le-dscroll") as? NSScrollView,
          let tv = scroll.documentView as? NSTextView else { return }
    // если симуляция не сработала (окно осталось key) — чек КРАСНЫЙ: фаза
    // ничего не проверяла, зелёным врать не будем
    check(nonKeyAtClick, "симуляция фона состоялась: окно было НЕ key перед кликом")
    let fr = win.firstResponder
    // Проверяем то, что принадлежит НАШЕМУ коду: гейт acceptsFirstMouse +
    // маршрутизация клика в поле. Возврат Key/Active после клика решает ОС
    // (с 26-й только по настоящему жесту) — postEvent жестом не считается,
    // синтетикой это не доказать; живьём оно подтверждается логом
    // «AWGAppRouter: first-mouse» в Диагностике. Ключ — как диагностика, не чек.
    check((fr as AnyObject?) === tv,
          "первый клик по НЕключевому окну принят (acceptsFirstMouse): фокус на «Домены» "
          + "(key после клика=\(win.isKeyWindow) active=\(NSApp.isActive))")
    NSApp.stopModal(withCode: .cancel)
}

// защита от зависания
after(8) {
    log("TIMEOUT")
    exit(1)
}

win.makeKeyAndOrderFront(nil)
_ = NSApp.runModal(for: win)
if ranChecks != expectedChecks {
    log("FAIL прогон incomplete: отработало \(ranChecks) чеков из \(expectedChecks) — сценарий не дошёл до финала (ложный зелёный!)")
    failures += 1
}
log(failures == 0 ? "ALL OK (\(ranChecks)/\(expectedChecks))" : "FAILURES=\(failures)")
exit(failures == 0 ? 0 : 1)
