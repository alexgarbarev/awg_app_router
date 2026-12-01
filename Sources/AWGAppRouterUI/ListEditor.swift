import AppKit
import AWGAppRouterKit

/// Модальное окно «Список»: имя, домены (по строке на запись), CIDR, маршрут.
/// Честная сводка внизу считает ПОСЛЕ нормализации и прямо говорит, какие
/// строки не уедут в ядро (пустые/дубли/битые CIDR) — строки при этом НЕ
/// удаляются молча, пользователь сам решает что поправить (класс F-3).
final class ListEditor: NSObject, NSWindowDelegate, NSTextViewDelegate {
    private let nameField = NSTextField(string: "")
    private let domainsView = NSTextView()
    private let cidrsView = NSTextView()
    private let routePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private let okButton = NSButton(title: "Сохранить", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Отмена", target: nil, action: nil)

    private var items: [ListsUI.PopupItem] = []
    private var original: AddressRule?
    private(set) var window: NSWindow!

    /// Модально. nil — отмена. initial != nil — правка существующего.
    static func present(initial: AddressRule?, servers: [ServerSpec]) -> AddressRule? {
        let e = ListEditor()
        e.build(initial: initial, servers: servers)
        NSApp.activate(ignoringOtherApps: true)
        let resp = NSApp.runModal(for: e.window)
        if resp == .OK { return e.assemble() }
        return nil
    }

    // MARK: - layout

    // internal-видимость: тесты геометрии (ListEditorLayoutTests) собирают
    // окно офф-скрин без runModal; поведение не меняет
    func build(initial: AddressRule?, servers: [ServerSpec]) {
        original = initial
        items = ListsUI.popupItems(servers: servers, orphan: initial?.serverID ?? "")
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 520),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = initial == nil ? "Новый список" : "Список: \(initial!.name)"
        window.delegate = self
        window.isReleasedWhenClosed = false

        nameField.placeholderString = "имя списка (например: Работа)"
        nameField.target = self
        nameField.action = #selector(changed)
        nameField.translatesAutoresizingMaskIntoConstraints = false
        // identifiers — шов для ListEditorLayoutTests: геометрию проверяют
        // по разметке, а не по порядку subviews (ревью Геннадия №3)
        nameField.identifier = NSUserInterfaceItemIdentifier("le-name")

        let dScroll = textScroll(domainsView,
                                 placeholder: "домены, по одному на строку:\n*.openai.com\nexample.com")
        let cScroll = textScroll(cidrsView,
                                 placeholder: "CIDR, по одному на строку:\n203.0.113.0/24\n2001:db8::/64")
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
        let buttons = NSStackView(views: [summaryLabel, NSView(), cancelButton, okButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.identifier = NSUserInterfaceItemIdentifier("le-buttons")
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let dTitle = NSTextField(labelWithString: "Домены (и поддомены)")
        let cTitle = NSTextField(labelWithString: "IP / CIDR")
        dTitle.identifier = NSUserInterfaceItemIdentifier("le-dtitle")
        cTitle.identifier = NSUserInterfaceItemIdentifier("le-ctitle")
        for l in [dTitle, cTitle] {
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            // LR-4, второй корень: прямые дети content без этого флага живут
            // по маске — оба заголовка падали в левый нижний угол и наслоились
            l.translatesAutoresizingMaskIntoConstraints = false
        }
        let rTitle = NSTextField(labelWithString: "Куда")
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
        for v in [nameField, dTitle, dScroll, cTitle, cScroll, routeRow, buttons] {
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

            buttons.topAnchor.constraint(equalTo: routeRow.bottomAnchor, constant: 14),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content

        if let ini = initial {
            nameField.stringValue = ini.name
            domainsView.string = ini.domains.joined(separator: "\n")
            cidrsView.string = ini.cidrs.joined(separator: "\n")
        }
        let want = initial?.serverID ?? ListsUI.autoID
        routePopup.selectItem(at: ListsUI.popupSelectionIndex(id: want, items: items))
        refreshSummary()
        sizeWindowToFittingContent()
    }

    /// Высота окна = ровно столько, сколько требует цепочка констрейнтов
    /// (LR-4: фиксированные 520 не хватало многострочной честной сводке —
    /// кнопки залезали за нижний край). Верх окна фиксируем: рост/сжатие
    /// идут вниз, диалог не «прыгает» под курсором.
    /// Ресайз окну не отдаём: высоты скроллов — required-константы,
    /// пользовательский сдвиг грани вернул бы тот же конфликт (отдельная
    /// идея — приоритизировать их перед включением .resizable).
    /// internal-шов: ListEditorLayoutTests гоняет механизм напрямую (ревью
    /// Геннадия №4 — приращивающий путь раньше не тестировался)
    func sizeWindowToFittingContent() {
        guard let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let fit = content.fittingSize.height
        guard fit > 1 else { return }
        let delta = fit - content.bounds.height
        guard abs(delta) > 0.5 else { return }
        var frame = window.frame
        frame.origin.y -= delta        // не flipped: содержимое растёт вверх, держим верх
        frame.size.height += delta
        window.setFrame(frame, display: false)
    }

    private func textScroll(_ tv: NSTextView, placeholder: String) -> NSScrollView {
        let s = NSScrollView()
        s.hasVerticalScroller = true
        s.borderType = .bezelBorder
        s.drawsBackground = true
        s.translatesAutoresizingMaskIntoConstraints = false
        tv.isRichText = false
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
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
        var r = original ?? AddressRule(name: "Список")
        let nm = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        r.name = nm.isEmpty ? "Список" : nm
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
        okButton.toolTip = okButton.isEnabled ? nil : "пустой список матчил бы весь трафик — не сохраняем"
        // сводка меняет intrinsic height ряда кнопок — высота окна обязана
        // следить за ней, иначе тот же LR-4, только «на лету»
        sizeWindowToFittingContent()
    }

    func textDidChange(_ notification: Notification) { refreshSummary() }
    @objc private func changed() { refreshSummary() }

    @objc private func okPressed() {
        guard !assemble().isEmpty else { return }
        NSApp.stopModal(withCode: .OK)
    }
    @objc private func cancelPressed() { NSApp.stopModal(withCode: .cancel) }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.stopModal(withCode: .cancel)
        return true
    }
}
