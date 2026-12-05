import AppKit
import AWGAppRouterKit

/// Модальное окно «Список»: имя, домены (по строке на запись), CIDR, маршрут.
/// Честная сводка внизу считает ПОСЛЕ нормализации и прямо говорит, какие
/// строки не уедут в ядро (дубли/битые CIDR) — строки при этом НЕ
/// удаляются молча, пользователь сам решает что поправить (класс F-3).
/// Пустые строки — разделители, не «мусор»: пустое поле обязано молчать
/// (LR-9, живой ревью 1.1.3).
final class ListEditor: NSObject, NSWindowDelegate, NSTextViewDelegate {
    /// диалог не resizable: ширина константа, и именно поэтому
    /// preferredMaxLayoutWidth сводки можно задать один раз явно
    private static let dialogWidth: CGFloat = 470
    private static let margin: CGFloat = 16

    private let nameField = FirstMouseTextField(string: "")
    private let domainsView = FirstMouseTextView()
    private let cidrsView = FirstMouseTextView()
    private let routePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private let okButton = NSButton(title: NSLocalizedString("Сохранить", comment: ""), target: nil, action: nil)
    private let cancelButton = NSButton(title: NSLocalizedString("Отмена", comment: ""), target: nil, action: nil)

    private var items: [ListsUI.PopupItem] = []
    private var original: AddressRule?
    private(set) var window: NSWindow!
    private var completion: ((AddressRule?) -> Void)?
    /// window.delegate — слабая ссылка: редактор держим сами, ровно один
    /// открытый экземпляр (повторный present закрывает прежний отменой)
    private static var open: ListEditor?

    /// НЕ модально: onResult вызывается ровно один раз — rule или nil (отмена).
    /// Прежний app-modal (NSApp.runModal) казнил всё приложение: пока редактор
    /// открыт, пункты меню не валидируются и sendAction не проходит (LR-16,
    /// repro в spike/ui-probe) — а окно редактора терялось за другими окнами и
    /// пользователь получал «серый трей» без выхода на неопределённо.
    static func present(initial: AddressRule?, servers: [ServerSpec],
                        onResult: @escaping (AddressRule?) -> Void) {
        open?.finish(nil)              // честная отмена прежнего, не подвес
        let e = ListEditor()
        e.completion = onResult
        e.build(initial: initial, servers: servers)
        open = e
        // порядок важен: окно показывают и делают key ДО activate — иначе
        // в accessory-приложении оно может остаться неключевым
        // (LR-12: «Tab мёртв» = окна без key; ревью ListEditor)
        e.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Diagnosis-щуп (LR-12): фактическое состояние через 0.4с после
        // показа — key/active различает живые механизмы «поля мертвы»
        // (офф-скрин-тесты тут слепы, данные нужны с машины пользователя)
        let stateProbe = Timer(timeInterval: 0.4, repeats: false) { _ in
            GuiLog.line("ListEditor: открыт: key=\(e.window.isKeyWindow) "
                + "active=\(NSApp.isActive) responder=\(e.window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        }
        RunLoop.main.add(stateProbe, forMode: .common)
    }

    /// единственная дверь наружу: результат (nil = отмена), окно закрыто,
    /// статический держатель отпущен
    private func finish(_ result: AddressRule?) {
        completion?(result)
        completion = nil
        window.orderOut(nil)
        ListEditor.open = nil
    }

    // MARK: - layout

    // internal-видимость: тесты геометрии (ListEditorLayoutTests) собирают
    // окно офф-скрин без runModal; поведение не меняет
    func build(initial: AddressRule?, servers: [ServerSpec]) {
        original = initial
        items = ListsUI.popupItems(servers: servers, orphan: initial?.serverID ?? "")
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.dialogWidth, height: 520),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = initial == nil
            ? NSLocalizedString("Новый список", comment: "")
            : String(format: NSLocalizedString("Список: %1@", comment: ""), initial!.name)
        window.delegate = self
        window.isReleasedWhenClosed = false

        nameField.placeholderString = NSLocalizedString("имя списка (например: Работа)", comment: "")
        nameField.target = self
        nameField.action = #selector(changed)
        nameField.translatesAutoresizingMaskIntoConstraints = false
        // identifiers — шов для ListEditorLayoutTests: геометрию проверяют
        // по разметке, а не по порядку subviews (пре-релизное ревью прогона №3)
        nameField.identifier = NSUserInterfaceItemIdentifier("le-name")

        let dScroll = textScroll(domainsView,
                                 placeholder: NSLocalizedString("домены, по одному на строку:\n*.openai.com\nexample.com", comment: ""))
        let cScroll = textScroll(cidrsView,
                                 placeholder: NSLocalizedString("IP или CIDR, по одному на строку:\n203.0.113.7\n203.0.113.0/24\n2001:db8::/64", comment: ""))
        dScroll.identifier = NSUserInterfaceItemIdentifier("le-dscroll")
        cScroll.identifier = NSUserInterfaceItemIdentifier("le-cscroll")

        for it in items {
            routePopup.addItem(withTitle: it.title)
            routePopup.lastItem?.identifier = NSUserInterfaceItemIdentifier(it.id)
        }
        routePopup.target = self
        routePopup.action = #selector(changed)
        routePopup.controlSize = .small
        routePopup.font = .systemFont(ofSize: 11)

        summaryLabel.font = .systemFont(ofSize: 11)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.identifier = NSUserInterfaceItemIdentifier("le-summary")
        // LR-4 / пре-релизное ревью прогона №1: переносная label отдаёт честную
        // intrinsic height только при известной ширине. Окно не resizable,
        // ширина 470−2·16 — константа, задаём её явно: без этого в любом
        // измерении сводка оставалась «одной строкой» и слежение высоты
        // было no-op
        summaryLabel.preferredMaxLayoutWidth = Self.dialogWidth - 2 * Self.margin
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        okButton.bezelStyle = .rounded
        okButton.keyEquivalent = "\r"
        okButton.target = self
        okButton.action = #selector(okPressed)
        okButton.identifier = NSUserInterfaceItemIdentifier("le-ok")
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)
        cancelButton.identifier = NSUserInterfaceItemIdentifier("le-cancel")
        // сводка больше НЕ внутри ряда кнопок: общей строкой она оборачивалась
        // только «в живом» layout, а измерение её не видело — рост/сжатие
        // окна было конфликтом resolution (тот же класс LR-4)
        let buttons = NSStackView(views: [NSView(), cancelButton, okButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.identifier = NSUserInterfaceItemIdentifier("le-buttons")

        let dTitle = NSTextField(labelWithString: NSLocalizedString("Домены (и поддомены)", comment: ""))
        let cTitle = NSTextField(labelWithString: NSLocalizedString("IP / CIDR", comment: ""))
        dTitle.identifier = NSUserInterfaceItemIdentifier("le-dtitle")
        cTitle.identifier = NSUserInterfaceItemIdentifier("le-ctitle")
        for l in [dTitle, cTitle] {
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            // LR-4, второй корень: прямые дети content без этого флага живут
            // по маске — оба заголовка падали в левый нижний угол и наслоились
            l.translatesAutoresizingMaskIntoConstraints = false
        }
        let rTitle = NSTextField(labelWithString: NSLocalizedString("Куда", comment: ""))
        rTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        let routeRow = NSStackView(views: [rTitle, routePopup, NSView()])
        routeRow.orientation = .horizontal
        routeRow.spacing = 6
        // LR-4: этот флаг отсутствовал — AppKit добавил стеку автоконстрейнты
        // от нулевого frame, конфликт resolution снёс вертикальную цепочку:
        // скроллы схлопнулись, ряд кнопок уехал за нижний край, пустые вьюхи
        // перехватывали клики
        routeRow.translatesAutoresizingMaskIntoConstraints = false
        routeRow.identifier = NSUserInterfaceItemIdentifier("le-route")

        let content = NSView()
        for v in [nameField, dTitle, dScroll, cTitle, cScroll, routeRow, summaryLabel, buttons] {
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            nameField.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            nameField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            nameField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            dTitle.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 12),
            dTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),

            dScroll.topAnchor.constraint(equalTo: dTitle.bottomAnchor, constant: 4),
            dScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            dScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            dScroll.heightAnchor.constraint(equalToConstant: 170),

            cTitle.topAnchor.constraint(equalTo: dScroll.bottomAnchor, constant: 10),
            cTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),

            cScroll.topAnchor.constraint(equalTo: cTitle.bottomAnchor, constant: 4),
            cScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            cScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            cScroll.heightAnchor.constraint(equalToConstant: 100),

            routeRow.topAnchor.constraint(equalTo: cScroll.bottomAnchor, constant: 12),
            routeRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),

            summaryLabel.topAnchor.constraint(equalTo: routeRow.bottomAnchor, constant: 12),
            summaryLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            summaryLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            buttons.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 10),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content

        // LR-12: key view loop в программном UI пуст, пока его не соберёшь, —
        // без него Tab не ходит даже там, где поля его пропускают
        nameField.nextKeyView = domainsView
        domainsView.nextKeyView = cidrsView
        cidrsView.nextKeyView = routePopup
        routePopup.nextKeyView = nameField
        window.initialFirstResponder = initial == nil ? nameField : domainsView

        if let ini = initial {
            nameField.stringValue = ini.name
            domainsView.string = ini.domains.joined(separator: "\n")
            cidrsView.string = ini.cidrs.joined(separator: "\n")
        }
        let want = initial?.serverID ?? ListsUI.autoID
        routePopup.selectItem(at: ListsUI.popupSelectionIndex(id: want, items: items))
        refreshSummary()                       // сам подгонит высоту под цепочку (см. sizeWindowToFittingContent)
        // пре-релизное ревью прогона №2: соседние окна (Settings/Diagnostics/AddCLIPicker)
        // центрируются; без этого AppKit роняет диалог в левый нижний угол и
        // любой рост вниз прячет кнопки под Dock
        window.center()
    }

    /// Высота = ровно столько, сколько требует цепочка констрейнтов
    /// (LR-4: фиксированные 520 не хватало — кнопки залезали за нижний
    /// край; пре-релизное ревью прогона №1: без preferredMaxLayoutWidth сводка в любом
    /// измерении была «одной строкой» и слежение было no-op).
    /// Верх окна держим инвариантным: вертикальная цепочка висит на верхней
    /// границе content, нижний край растёт/сжимается вниз — диалог не
    /// «прыгает» под курсором. constrainFrameRect не даст рядам уехать под
    /// Dock при росте (ревью №2).
    /// Ресайз окну не отдаём: высоты скроллов — required-константы,
    /// пользовательский сдвиг грани вернул бы тот же конфликт (отдельная
    /// идея — приоритизировать их перед включением .resizable).
    /// internal-шов: ListEditorLayoutTests гоняет механизм напрямую (пре-релизное
    /// ревью прогона №4 — приращивающий путь раньше не тестировался)
    func sizeWindowToFittingContent() {
        guard let content = window.contentView else { return }
        // systemLayoutSizeFitting нет в AppKit (это UIKit), но честность
        // fittingSize здесь обеспечивает preferredMaxLayoutWidth сводки:
        // её intrinsic height не зависит от выдуманной measuring-проходом
        // ширины, а вертикаль цепи — required-константы (пре-релизное ревью прогона №1)
        let fit = content.fittingSize.height
        guard fit > 1 else { return }
        let delta = fit - content.bounds.height
        guard abs(delta) > 0.5 else { return }
        var frame = window.frame
        frame.size.height += delta
        frame.origin.y -= delta
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: false)
    }

    private func textScroll(_ tv: NSTextView, placeholder: String) -> NSScrollView {
        // FillTextScroll: без него пустое поле кликабельно только на полоске
        // высоты текста (LR-15, живой журнал: hit=_NSClipViewOverhangView)
        let s = FillTextScroll()
        s.hasVerticalScroller = true
        s.borderType = .bezelBorder
        s.drawsBackground = true
        s.translatesAutoresizingMaskIntoConstraints = false
        tv.isRichText = false
        // LR-17 (живой отзыв на 1.1.9): 11pt мелковат для списков адресов,
        // текст прилип к верхней рамке — 14pt и симметричный вертикальный
        // inset 4pt (по горизонтали работает lineFragmentPadding)
        tv.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        tv.textContainerInset = NSSize(width: 0, height: 4)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.delegate = self
        tv.minSize = NSSize(width: 0, height: 0)
        tv.isVerticallyResizable = true
        tv.textContainer?.widthTracksTextView = true
        s.documentView = tv
        // placeholder через didChange — NSTextView без нативной подсказки
        tv.insertionPointColor = .textColor
        tv.string = ""
        tv.toolTip = placeholder
        return s
    }

    // MARK: - модель <-> поля

    private func lines(_ tv: NSTextView) -> [String] {
        tv.string.components(separatedBy: .newlines)
    }

    private func assemble() -> AddressRule {
        var r = original ?? AddressRule(name: NSLocalizedString("Список", comment: ""))
        let nm = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        r.name = nm.isEmpty ? NSLocalizedString("Список", comment: "") : nm
        r.domains = lines(domainsView)
        r.cidrs = lines(cidrsView)
        if let id = routePopup.selectedItem?.identifier?.rawValue { r.serverID = id }
        return r
    }

    /// сводка пересчитывается на каждое изменение — «вставил 500 строк, что
    /// из них живое» видно сразу
    private func refreshSummary() {
        let note = ListsUI.honestNote(assemble())
        let count = ListsUI.countSummary(assemble())
        if note.isEmpty {
            summaryLabel.stringValue = count
            summaryLabel.textColor = .secondaryLabelColor
        } else {
            summaryLabel.stringValue = "\(count) · \(note)"
            summaryLabel.textColor = .systemOrange
        }
        okButton.isEnabled = !assemble().isEmpty
        okButton.toolTip = okButton.isEnabled ? nil
            : NSLocalizedString("пустой список матчил бы весь трафик — не сохраняем", comment: "")
        // сводка меняет высоту своей строки в цепи — окно обязано следить,
        // иначе тот же LR-4, только «на лету»
        sizeWindowToFittingContent()
    }

    func textDidChange(_ notification: Notification) { refreshSummary() }
    @objc private func changed() { refreshSummary() }

    @objc private func okPressed() {
        guard !assemble().isEmpty else { return }
        finish(assemble())
    }
    @objc private func cancelPressed() { finish(nil) }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        finish(nil)
        return true
    }
}
