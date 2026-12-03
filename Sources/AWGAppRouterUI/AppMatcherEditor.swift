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
final class AppMatcherEditor: NSObject, NSWindowDelegate {
    private static let dialogWidth: CGFloat = 470
    private static let margin: CGFloat = 16

    private let nameField = FirstMouseTextField(string: "")
    private let maskField = FirstMouseTextField(string: "")
    /// LR-45: реальный путь бинаря (взгляд ядра после разрешения симлинков) —
    /// readonly и selectable: отсюда копируют в маску, не гадая, во что
    /// разворачивается ссылка. Не поле ввода — менять ядру нечего.
    private let pathField = NSTextField(string: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let okButton = NSButton(title: "Сохранить", target: nil, action: nil)
    private let autoButton = NSButton(title: "Как раньше (авто)", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Отмена", target: nil, action: nil)

    private var original: AppRule!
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
    /// авто (не заводим фиктивную ручную запись, идентичную авто); иначе —
    /// ручная.
    func editedRule(maskOverride: String?) -> AppRule {
        var r = original!
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { r.name = name }
        let mask = AppRule.normalizedPattern(maskOverride ?? maskField.stringValue)
        r.pattern = mask == AppRule.normalizedPattern(original!.autoMask) ? nil : mask
        return r
    }

    // MARK: - layout

    // internal: AppMatcherEditorTests собирает окно офф-скрин (тот же
    // механизм, что ListEditorLayoutTests)
    func build(initial: AppRule) {
        original = initial
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.dialogWidth, height: 230),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Совпадение процесса — \(initial.name)"
        window.delegate = self
        window.isReleasedWhenClosed = false

        nameField.stringValue = initial.name
        nameField.placeholderString = "имя (только отображение)"
        nameField.identifier = NSUserInterfaceItemIdentifier("ame-name")
        // маска показываем ВВОД, а не скомпилированный regex: человек
        // редактирует то, что писал, а не то, что увидел бы Go
        maskField.stringValue = initial.pattern ?? initial.autoMask
        maskField.placeholderString = initial.autoMask
        maskField.identifier = NSUserInterfaceItemIdentifier("ame-mask")

        pathField.stringValue = (initial.path as NSString).resolvingSymlinksInPath
        pathField.isEditable = false
        pathField.isSelectable = true            // копируют именно отсюда
        pathField.isBezeled = true
        pathField.bezelStyle = .squareBezel
        pathField.drawsBackground = true
        pathField.backgroundColor = .controlBackgroundColor
        pathField.focusRingType = .none
        pathField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.toolTip = "Путь, каким его видит ядро (proc_pidpath). Скопируйте "
            + "каталог отсюда в маску — для симлинков именно он, а не путь записи."
        pathField.identifier = NSUserInterfaceItemIdentifier("ame-path")

        for f in [nameField, maskField, pathField] {
            f.translatesAutoresizingMaskIntoConstraints = false
        }

        let nameTitle = NSTextField(labelWithString: "Имя приложения")
        let maskTitle = NSTextField(labelWithString: "Маска совпадения (что матчит ядро)")
        let pathTitle = NSTextField(labelWithString: "Реальный путь бинаря (то, что видит ядро)")
        for l in [nameTitle, maskTitle, pathTitle] {
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            l.translatesAutoresizingMaskIntoConstraints = false
        }

        hintLabel.stringValue = Self.hint(for: initial)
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
        // высота — по цепочке констрейнтов, а не на глаз: подсказка с
        // симлинк-строкой длиннее базовой (фикс. 230 резал бы кнопки)
        content.layoutSubtreeIfNeeded()
        let fit = content.fittingSize.height
        if fit > 0 { window.setContentSize(NSSize(width: Self.dialogWidth, height: fit)) }
        // ревью Геннадия №2 (урок ListEditor): без center() AppKit роняет
        // окно в левый нижний угол экрана
        window.center()
    }

    /// Подсказка диалога. Для симлинк-записей — честно называет реальный
    /// путь: именно его видит ядро (proc_pidpath), поэтому, например,
    /// `*/claude` такую запись не ловит — компонент имени стал номером
    /// версии. Для обычных бинарей ни слова про симлинк (не врать).
    static func hint(for rule: AppRule) -> String {
        var lines = [
            "Совпадение — по полному пути бинаря после разрешения симлинков.",
            "«*» — любая последовательность символов (включая «/»), «?» — любой один символ.",
            "Например, /Users/me/.local/share/claude/* ловит все версии CLI за симлинком.",
            "Пустая маска или «Как раньше» — автоматическое условие записи.",
        ]
        if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: rule.path) {
            let joined = dest.hasPrefix("/") ? dest
                : (rule.path as NSString).deletingLastPathComponent + "/" + dest
            let resolved = (joined as NSString).resolvingSymlinksInPath
            // ловит ли авто-маска разрешённый путь — проверяем тем же
            // компилированным regex, что уйдёт в ядро (не на глаз)
            let catches = AWGProfileTools.matches(rule.autoMask, path: resolved)
            if catches {
                lines.insert("Этот бинарь — симлинк на «\(resolved)»; автоматическое "
                    + "условие его ловит.", at: 0)
            } else {
                lines.insert("Этот бинарь — симлинк на «\(resolved)»: ядро матчит "
                    + "именно этот путь, поэтому «\(rule.autoMask)» его не ловит. "
                    + "Подходит, например: \((resolved as NSString).deletingLastPathComponent)/*", at: 0)
            }
        }
        return lines.joined(separator: "\n")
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
