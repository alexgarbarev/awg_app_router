import AppKit
import AWGAppRouterKit

/// LR-43 «редактируем, что матчит»: двойной клик по строке приложения.
/// Имя (только метка) + wildcard-маска того, что уходит в ядро. Маска —
/// НЕ regex: `*` — любая последовательность (включая `/`), `?` — любой
/// символ; компилируется в анкоренный regex ПО ПОСТРОЕНИЮ
/// (AWGProfileTools.wildcardToRegex), поэтому «битый паттерн → box не
/// стартует» (FATAL exit=1, спайк LR-43) здесь невыразим в принципе.
/// Честность — цель диалога: авто-запись на симлинке (claude →
/// versions/<версия>) ядром не матчится вообще, и без этого рычага
/// пользователь не мог ни починить, ни даже увидеть, что именно матчит ядро.
final class AppMatcherEditor: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private static let dialogWidth: CGFloat = 470
    private static let margin: CGFloat = 16

    private let nameField = FirstMouseTextField(string: "")
    private let maskField = FirstMouseTextField(string: "")
    /// LR-45: реальный путь бинаря (взгляд ядра после разрешения симлинков) —
    /// readonly и selectable: отсюда копируют в маску, не гадая, во что
    /// разворачивается ссылка. Не поле ввода — менять ядру нечего.
    private let pathField = NSTextField(string: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let okButton = NSButton(title: NSLocalizedString("Сохранить", comment: ""), target: nil, action: nil)
    private let autoButton = NSButton(title: NSLocalizedString("Как раньше (авто)", comment: ""), target: nil, action: nil)
    private let cancelButton = NSButton(title: NSLocalizedString("Отмена", comment: ""), target: nil, action: nil)

    private var original: AppRule!
    /// LR-46: путь бинаря глазами ядра (симлинки разрешены) — вокруг него
    /// строится живой ворнинг и readonly-поле.
    private var resolvedPath = ""
    private(set) var window: NSWindow!
    private var completion: ((AppRule?) -> Void)?
    /// window.delegate — слабая: держим ровно один открытый экземпляр
    /// (тот же контракт, что ListEditor: повторный present отменяет прежний)
    private static var open: AppMatcherEditor?

    /// НЕ модально (LR-16): onResult ровно один раз — правленая запись или nil.
    static func present(initial: AppRule, onResult: @escaping (AppRule?) -> Void) {
        open?.finish(nil)
        let e = AppMatcherEditor()
        e.completion = onResult
        e.build(initial: initial)
        open = e
        e.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - чистое ядро (тесты без окна)

    /// Поля → запись. Имя пустое — прежнее (симметрия renameServer). Маска:
    /// пустая (override "") = «вернуть авто»; совпадает с autoMask — тоже
    /// авто, НО если авто-условие от правки имени ИЗМЕНИЛОСЬ (CLI: процесс
    /// матчится ИМЕНЕМ), маска материализуется — иначе переименование метки
    /// молча перестраивает ядро на несуществующий процесс (G-3 ревью 1.3.0:
    /// обещание «имя — только отображение» обязано исполняться).
    func editedRule(maskOverride: String?) -> AppRule {
        var r = original!
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { r.name = name }
        let mask = AppRule.normalizedPattern(maskOverride ?? maskField.stringValue)
        let oldAuto = AppRule.normalizedPattern(original!.autoMask)
        let newAuto = AppRule.normalizedPattern(r.autoMask)
        if mask == nil {
            r.pattern = nil                                  // явное «вернуть авто»
        } else if mask == newAuto {
            r.pattern = nil                                  // ввод == новое авто (имя уже учтено)
        } else if mask == oldAuto, newAuto != oldAuto {
            r.pattern = mask                                 // rename CLI: матчинг держим старой маской
        } else {
            r.pattern = mask
        }
        return r
    }

    // MARK: - layout

    // internal: AppMatcherEditorTests собирает окно офф-скрин (тот же
    // механизм, что ListEditorLayoutTests)
    func build(initial: AppRule) {
        original = initial
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.dialogWidth, height: 230),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(format: NSLocalizedString("Совпадение процесса — %1@", comment: ""), initial.name)
        window.delegate = self
        window.isReleasedWhenClosed = false

        nameField.stringValue = initial.name
        nameField.placeholderString = NSLocalizedString("имя (только отображение)", comment: "")
        nameField.identifier = NSUserInterfaceItemIdentifier("ame-name")
        // маска показываем ВВОД, а не скомпилированный regex: человек
        // редактирует то, что писал, а не то, что увидел бы Go
        maskField.stringValue = initial.pattern ?? initial.autoMask
        maskField.placeholderString = initial.autoMask
        maskField.delegate = self          // живой ворнинг по вводу (LR-46)
        maskField.identifier = NSUserInterfaceItemIdentifier("ame-mask")

        resolvedPath = (initial.path as NSString).resolvingSymlinksInPath
        pathField.stringValue = resolvedPath
        pathField.isEditable = false
        pathField.isSelectable = true            // копируют именно отсюда
        pathField.isBezeled = true
        pathField.bezelStyle = .squareBezel
        pathField.drawsBackground = true
        pathField.backgroundColor = .controlBackgroundColor
        pathField.focusRingType = .none
        pathField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.toolTip = NSLocalizedString("Путь, каким его видит ядро (proc_pidpath). Скопируйте каталог отсюда в маску — для симлинков именно он, а не путь записи.", comment: "")
        pathField.identifier = NSUserInterfaceItemIdentifier("ame-path")

        for f in [nameField, maskField, pathField] {
            f.translatesAutoresizingMaskIntoConstraints = false
        }

        let nameTitle = NSTextField(labelWithString: NSLocalizedString("Имя приложения", comment: ""))
        let maskTitle = NSTextField(labelWithString: NSLocalizedString("Маска совпадения (что матчит ядро)", comment: ""))
        let pathTitle = NSTextField(labelWithString: NSLocalizedString("Реальный путь бинаря (то, что видит ядро)", comment: ""))
        for l in [nameTitle, maskTitle, pathTitle] {
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            l.translatesAutoresizingMaskIntoConstraints = false
        }

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.preferredMaxLayoutWidth = Self.dialogWidth - 2 * Self.margin
        hintLabel.identifier = NSUserInterfaceItemIdentifier("ame-hint")
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        okButton.bezelStyle = .rounded
        okButton.keyEquivalent = "\r"
        okButton.target = self
        okButton.action = #selector(okPressed)
        okButton.identifier = NSUserInterfaceItemIdentifier("ame-ok")
        autoButton.bezelStyle = .rounded
        autoButton.target = self
        autoButton.action = #selector(autoPressed)
        autoButton.identifier = NSUserInterfaceItemIdentifier("ame-auto")
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)
        cancelButton.identifier = NSUserInterfaceItemIdentifier("ame-cancel")

        let buttons = NSStackView(views: [NSView(), cancelButton, autoButton, okButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.identifier = NSUserInterfaceItemIdentifier("ame-buttons")

        let content = NSView()
        for v in [nameTitle, nameField, maskTitle, maskField, pathTitle, pathField,
                  hintLabel, buttons] as [NSView] {
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            nameTitle.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            nameTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),

            nameField.topAnchor.constraint(equalTo: nameTitle.bottomAnchor, constant: 4),
            nameField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),
            nameField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.margin),

            maskTitle.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 12),
            maskTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),

            maskField.topAnchor.constraint(equalTo: maskTitle.bottomAnchor, constant: 4),
            maskField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),
            maskField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.margin),

            pathTitle.topAnchor.constraint(equalTo: maskField.bottomAnchor, constant: 12),
            pathTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),

            pathField.topAnchor.constraint(equalTo: pathTitle.bottomAnchor, constant: 4),
            pathField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),
            pathField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.margin),

            hintLabel.topAnchor.constraint(equalTo: pathField.bottomAnchor, constant: 12),
            hintLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),
            hintLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.margin),

            buttons.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 14),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.margin),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content
        // U-22 (аудит 05.12): пустой key view loop — Tab между полями мёртв
        // (урок LR-12, требование то же, что ListEditor:201-204). pathField
        // read-only — в цикл не входит
        nameField.nextKeyView = maskField
        maskField.nextKeyView = nameField
        window.initialFirstResponder = nameField
        refreshHint()
        // пре-релизное ревью прогона №2 (урок ListEditor): без center() AppKit роняет
        // окно в левый нижний угол экрана
        window.center()
    }

    /// Высота — по цепочке констрейнтов, а не на глаз (фикс. 230 резал бы
    /// кнопки); пересчитывается и при живом появлении/исчезновении ворнинга,
    /// но ВЕРХ окна держим: цепочка висит на верхней границе content.
    private func resizeWindow() {
        guard let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let fit = content.fittingSize.height
        if fit > 0 {
            let top = window.frame.maxY
            window.setContentSize(NSSize(width: Self.dialogWidth, height: fit))
            window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
        }
    }

    /// Статичная база подсказки (всегда серая).
    static let baseHint = NSLocalizedString("""
        Совпадение — по полному пути бинаря после разрешения симлинков.
        «*» — любая последовательность символов (включая «/»), «?» — любой один символ.
        Пустая маска или «Как раньше» — автоматическое условие записи.
        """, comment: "")

    /// LR-46: живой ворнинг — NIL, когда текущий ввод маски ловит реальный
    /// путь бинаря (совпадение считается тем же компилированным regex, что
    /// уходит в ядро — слова диалога не могут разойтись с поведением).
    /// Появляется под промах авто-условия И под опечатанной ручной маской;
    /// исчезает в тот же миг, как ввод начал матчить.
    static func maskWarning(for rule: AppRule, maskInput: String, resolved: String) -> String? {
        let mask = AppRule.normalizedPattern(maskInput)
        let isAuto = mask == nil || mask == AppRule.normalizedPattern(rule.autoMask)
        // авто-состояние проверяем ИСТИННЫМ условием ядра (autoMatches):
        // для путей с литеральными `*` wildcard-раундтрип авто-маски шире (G-8)
        if isAuto ? rule.autoMatches(resolvedPath: resolved)
                  : AWGProfileTools.matches(mask ?? rule.autoMask, path: resolved) { return nil }
        let shown = mask ?? rule.autoMask
        let suggested = (resolved as NSString).deletingLastPathComponent + "/*"
        if isAuto {
            return String(format: NSLocalizedString("⚠ Автоматическое условие «%1@» не ловит бинарь по пути «%2@» — трафик уйдёт «в остальной». Подходит, например: %3@", comment: ""),
                          shown, resolved, suggested)
        }
        return String(format: NSLocalizedString("⚠ Маска «%1@» не ловит бинарь по пути «%2@» — после сохранения трафик уйдёт «в остальной». Возьмите, например: %3@", comment: ""),
                      shown, resolved, suggested)
    }

    /// Пересборка подсказки: жёлтая строка-предупреждение (пока нужна) +
    /// серая база. Публично — для теста живого пересчёта; в UI дёргается из
    /// controlTextDidChange на каждое изменение поля маски.
    func refreshHint() {
        let s = NSMutableAttributedString()
        if let w = Self.maskWarning(for: original, maskInput: maskField.stringValue,
                                    resolved: resolvedPath) {
            s.append(NSAttributedString(string: w + "\n", attributes: [
                .foregroundColor: NSColor.systemYellow,
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            ]))
        }
        s.append(NSAttributedString(string: Self.baseHint, attributes: [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: NSFont.systemFont(ofSize: 11),
        ]))
        hintLabel.attributedStringValue = s
        if window != nil, window.contentView != nil { resizeWindow() }
    }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === maskField { refreshHint() }
    }

    // MARK: - действия

    @objc private func okPressed() { finish(editedRule(maskOverride: nil)) }
    @objc private func autoPressed() { finish(editedRule(maskOverride: "")) }
    @objc private func cancelPressed() { finish(nil) }

    /// единственная дверь наружу (тот же контракт, что ListEditor):
    /// результат (nil = отмена), окно закрыто, держатель отпущен
    private func finish(_ result: AppRule?) {
        completion?(result)
        completion = nil
        window.orderOut(nil)
        AppMatcherEditor.open = nil
    }

    func windowWillClose(_ notification: Notification) {
        // закрытие крестиком = отмена, completion обязан отработаться ровно раз
        if completion != nil { finish(nil) }
    }
}
