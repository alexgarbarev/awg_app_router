import AppKit

/// Общие контролы модальных диалогов (LR-8/LR-12, живой ревью 1.1.3–1.1.4:
/// «поля не кликабельны, Tab мёртв»).
///
/// Два дефолта AppKit враждуют с accessory-приложением (LSUIElement):
///  • acceptsFirstMouse=false у NSTextView/NSTextField/NSTableView — первый
///    клик по неключевому окну съедается «ради активации», тогда как
///    NSButton клик принимает: картина «кнопки работают, поля мертвы»;
///  • с macOS 26 активация accessory-приложению без жеста пользователя не
///    отдаётся — окно может не стать key после переключения из другого
///    приложения, и каждый новый клик снова «первый».
/// Поэтому один клик обязан делать оба дела: забрать окну Key/Active
/// (mouseDown исполняется в контексте пользовательского клика — ОС
/// засчитывает это как жест) и обработать сам клик (фокус, каретка).
func foregroundWindowForInput(_ w: NSWindow) {
    w.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
}

private func preInputGesture(_ v: NSView) {
    guard let w = v.window else { return }
    guard !w.isKeyWindow else { return }
    // единственный след для Diagnosis: дожил ли клик до поля и в каком state
    // было окно. Живой ревью 1.1.4 показал, что офф-скрин-наблюдения слепы;
    // ревью 1.1.5 показал, что NSLog на macOS 26 в unified log не доходит —
    // пишем в собственный journal (GuiLog), Диагностика читает его напрямую
    GuiLog.line("first-mouse: клик по неключевому окну «\(w.title)» — берём "
        + "key/active (app active=\(NSApp.isActive), класс \(type(of: v)))")
    foregroundWindowForInput(w)
}

/// LR-15 (живой журнал 1.1.6): многострочное поле в обычном NSScrollView
/// кликабельно только на полоске ~высоты текста: isVerticallyResizable
/// NSTextView при live-раскладке сжимается до содержимого (пустой ≈ 20pt),
/// остальную видимую площадь бокса съедает _NSClipViewOverhangView — клик
/// туда не двигает каретку и фокус («поля не кликабельны» с первого дня).
/// Хук — tile(): его AppKit вызывает при всяком live-тайлинге; поднимаем
/// documentView до высоты clip и защищаем minSize, иначе текстовая система
/// сожмёт поле обратно при первой перерисовке.
final class FillTextScroll: NSScrollView {
    override func tile() {
        super.tile()
        guard let tv = documentView as? NSTextView else { return }
        let h = contentView.bounds.height
        tv.minSize.height = h
        if tv.frame.height < h {
            var f = tv.frame
            f.size.height = h
            tv.frame = f
        }
    }
}

final class FirstMouseTextView: NSTextView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        preInputGesture(self)
        super.mouseDown(with: event)
    }

    // LR-12 (живой ревью 1.1.4: «Tab не переходит между полями»): у
    // многострочного NSTextView Tab по умолчанию ВСТАВЛЯЕТ табуляцию. В
    // форме «имя/домены/IP» Tab обязан вести фокус — как в однострочных
    // полях; табуляция в списках адресов не нужна вовсе
    override func insertTab(_ sender: Any?) {
        window?.selectNextKeyView(sender)
    }
    override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(sender)
    }
}

final class FirstMouseTextField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        preInputGesture(self)
        super.mouseDown(with: event)
    }
}

final class FirstMouseSearchField: NSSearchField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        preInputGesture(self)
        super.mouseDown(with: event)
    }
}

final class FirstMouseTableView: NSTableView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        preInputGesture(self)
        super.mouseDown(with: event)
    }
}
