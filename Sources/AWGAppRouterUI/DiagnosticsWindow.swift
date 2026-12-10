import AppKit
import AWGAppRouterKit

/// «Диагностика» — лог-вьювер демона + аварийные средства оживления.
/// Появился после случая «залип демон, кнопки не меняют ничего» (28.11:
/// Foundation-утечка Pipe fds → EMFILE → демон не мог писать конфиг).
/// Окно работает НЕЗАВИСИМО от демона: читает файлы логов subprocess'ом,
/// не через XPC — независимого от зависшего сервиса источника и не бывает:
///   • «Убить демон» — SIGKILL через admin-промпт, launchd KeepAlive поднимет
///     новый экземпляр за пару секунд (зависший так чинится);
///   • «⟳ Обновить демон» — переустановка из бандла (installDaemon force);
///   • хвост /var/log/awgapprouter-daemon.log (plist-редирект stderr launchd)
///     + gui-журнал GuiLog (~/Library/Logs/AWGAppRouter/gui.log) — видно, что
///     происходило до и во время залипания.
///     (gui-watchdog.log раньше был фантомом: писателя у файла не существовало
///     ни в одной версии; «gui (unified)» — второй фантом: на macOS 26 NSLog
///     в unified log не попадает, секция всегда печатала 0 строк (LR-14).
///     Канал — собственный файл journal, писатель есть.)
/// Все subprocess — в фоне; главный поток только текст кладёт.
/// Pipe закрывать ЯВНО (macOS-26 Foundation их не освобождает — EMFILE).
public final class DiagnosticsWindow: NSObject {
    public static let shared = DiagnosticsWindow()

    var window: NSWindow!   // internal: geometry-тесты проверяют ширину/метки
    private let stateLabel = NSTextField(labelWithString: NSLocalizedString("демон: проверяю…", comment: ""))
    /// U-5 (скриншот 30.11): длинная ошибка на той же строке растягивала окно
    /// до своей ширины и не давала его уменьшить — у неё своя переносящаяся строка
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let textView = FirstMouseTextView()
    private let spanPopup = NSPopUpButton()
    private let liveCheck = NSButton(checkboxWithTitle: NSLocalizedString("живой поток", comment: ""), target: nil, action: nil)
    /// LR-32: «Сохранить диагностику» (обезвреженный архив → Рабочий стол)
    private let saveBtn = NSButton(title: NSLocalizedString("💾 Сохранить диагностику", comment: ""), target: nil, action: nil)
    private var exporting = false
    /// P-13: «Сбросить fake-IP DNS-кэш» — файл кэша ядра + живой стор (рестарт
    /// ядра при включённой защите) + системный DNS-кэш macOS
    private let resetBtn = NSButton(title: NSLocalizedString("🧹 Сбросить fake-IP DNS-кэш", comment: ""),
                                   target: nil, action: nil)
    private var resetting = false
    private var tails: [(proc: Process, pipe: Pipe)] = []
    private var statusTimer: Timer?
    private let q = DispatchQueue(label: "awgapprouter.diag", qos: .utility)
    private static let spans: [TimeInterval] = [300, 1800, 7200, 86_400]
    private static let spanNames = [
        NSLocalizedString("5 мин", comment: ""),
        NSLocalizedString("30 мин", comment: ""),
        NSLocalizedString("2 часа", comment: ""),
        NSLocalizedString("24 часа", comment: ""),
    ]
    private static let daemonLog = "/var/log/awgapprouter-daemon.log"
    /// gui-секция читает ровно тот файл, который пишет GuiLog (LR-14:
    /// unified log на macOS 26 для наших NSLog — фиктивный канал)
    public static var journalPath: String { GuiLog.path }
    private let maxChars = 400_000

    /// окно живёт в singleton: повторный показ не пересобирает и не рвёт поток
    public func show() {
        if window == nil { build() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshState()
        reload()
        // U-25 (аудит 05.12): windowWillClose глушит хвосты, а повторное
        // show() читало только статические срезы — галка «живой поток»
        // оставалась .on и окно молча врало о режиме. Восстанавливаем
        // стримы, не трогая галку (liveToggled и так начинает с stopTails)
        if liveCheck.state == .on { liveToggled() }
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshState()
        }
    }

    public func windowWillClose(_ notification: Notification) {
        statusTimer?.invalidate(); statusTimer = nil
        stopTails()
    }

    // MARK: - layout

    // internal: геометрию окна проверяет DiagnosticsLayoutTests
    func build() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 480),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        window.title = NSLocalizedString("Диагностика AWG App Router", comment: "")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let content = NSView()

        stateLabel.font = .systemFont(ofSize: 12, weight: .medium)
        stateLabel.translatesAutoresizingMaskIntoConstraints = false
        // U-5 (скриншот 30.11): label с default-сопротивлением сжатию (750)
        // растягивал окно под длину статуса и не давал его уменьшить — тот же
        // рецепт, что главному окне: resisting ≈ ноль + усечение хвоста
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1),
                                                           for: .horizontal)
        stateLabel.identifier = NSUserInterfaceItemIdentifier("diag-state")

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1),
                                                           for: .horizontal)
        errorLabel.identifier = NSUserInterfaceItemIdentifier("diag-error")

        spanPopup.addItems(withTitles: Self.spanNames)
        spanPopup.target = self
        spanPopup.action = #selector(reload)
        spanPopup.translatesAutoresizingMaskIntoConstraints = false

        liveCheck.target = self
        liveCheck.action = #selector(liveToggled)
        liveCheck.translatesAutoresizingMaskIntoConstraints = false

        let reloadBtn = NSButton(title: NSLocalizedString("Обновить", comment: ""), target: self, action: #selector(reload))
        reloadBtn.bezelStyle = .rounded
        let killBtn = NSButton(title: NSLocalizedString("⚠ Убить демон", comment: ""), target: self, action: #selector(forceKillDaemon))
        killBtn.bezelStyle = .rounded
        let updateBtn = NSButton(title: NSLocalizedString("⟳ Обновить демон", comment: ""), target: self, action: #selector(updateDaemon))
        updateBtn.bezelStyle = .rounded
        // LR-32: обезвреженный архив на Рабочий стол (для пересылки). Живёт
        // в поле: на время сбора глохнет и меняет подпись, тест ищет по id
        saveBtn.target = self
        saveBtn.action = #selector(saveDiagnostics)
        saveBtn.bezelStyle = .rounded
        saveBtn.identifier = NSUserInterfaceItemIdentifier("diag-export")

        let row = NSStackView(views: [spanPopup, liveCheck, reloadBtn, NSView(),
                                      saveBtn, killBtn, updateBtn])
        row.orientation = .horizontal
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        // P-13: сброс fake-IP кэша — отдельной строкой над аварийными
        // кнопками (в общий ряд не влезает по ширине, окно resizable)
        resetBtn.target = self
        resetBtn.action = #selector(resetFakeIPTapped)
        resetBtn.bezelStyle = .rounded
        resetBtn.identifier = NSUserInterfaceItemIdentifier("diag-reset-fakeip")
        let resetRow = NSStackView(views: [resetBtn, NSView()])
        resetRow.orientation = .horizontal
        resetRow.spacing = 8
        resetRow.translatesAutoresizingMaskIntoConstraints = false

        // FillTextScroll: клик по пустой области лога обязан фокусить текст
        // (иначе ⌘A/⌘C недоступны, пока не попадёшь в полосу текста — LR-15)
        let scroll = FillTextScroll()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        // динамические системные цвета — сами темнеют/светлеют с темой
        textView.textColor = .textColor
        textView.insertionPointColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.identifier = NSUserInterfaceItemIdentifier("diag-text")
        scroll.documentView = textView

        content.addSubview(stateLabel)
        content.addSubview(errorLabel)
        content.addSubview(scroll)
        content.addSubview(resetRow)
        content.addSubview(row)
        NSLayoutConstraint.activate([
            stateLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            stateLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stateLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            // U-5: ошибка — отдельной переносящейся строкой: длинный текст
            // не растягивает окно (сопротивление ниже) и читается целиком
            errorLabel.topAnchor.constraint(equalTo: stateLabel.bottomAnchor, constant: 4),
            errorLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            errorLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            scroll.topAnchor.constraint(equalTo: errorLabel.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: resetRow.topAnchor, constant: -8),

            resetRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            resetRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            resetRow.bottomAnchor.constraint(equalTo: row.topAnchor, constant: -6),

            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        window.contentView = content
    }

    // MARK: - сохранение диагностики (LR-32)

    /// Кнопка одноразовая на время сбора (раунд зондов ~десятки секунд):
    /// повторный клик — только лишний раунд у демона. Результат — путь
    /// архива в лог-окно: его и пересылать. Отказ (демон висит/старый proto) —
    /// туда же, без фантомных файлов
    @objc func saveDiagnostics() {
        guard !exporting else { return }
        exporting = true
        saveBtn.isEnabled = false
        saveBtn.title = NSLocalizedString("Сохраняю…", comment: "")
        append("—— собираю диагностику: раунд зондов, ~20-40 с ——\n")
        DaemonClient.shared.exportDiagnostics { [weak self] ok, msg in
            guard let self else { return }
            self.exporting = false
            self.saveBtn.title = NSLocalizedString("💾 Сохранить диагностику", comment: "")
            self.saveBtn.isEnabled = true
            self.append(ok ? "—— сохранено: \(msg) — пришли этот файл целиком ——\n"
                           : "—— НЕ сохранено: \(msg) ——\n")
        }
    }

    // MARK: - сброс fake-IP DNS-кэша (P-13)

    /// Подтверждение: при включённой защите сброс перезапускает ядро
    /// (несколько секунд без туннеля) и рвёт соединения на уже выданные
    /// fake-адреса — приложениям с собственным кэшем может понадобиться
    /// перезапуск.
    @objc func resetFakeIPTapped() {
        guard !resetting else { return }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Сбросить fake-IP DNS-кэш?", comment: "")
        alert.informativeText = NSLocalizedString("""
        Будет удалён кэш ядра (fake-адреса и DNS-кэш) и сброшен системный \
        DNS-кэш macOS, а при включённой защите — перезапущено ядро: несколько \
        секунд без туннеля. Соединения на уже выданные fake-адреса оборвутся; \
        приложениям с собственным кэшем может понадобиться перезапуск.
        """, comment: "")
        alert.addButton(withTitle: NSLocalizedString("Сбросить", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Отмена", comment: ""))
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.performFakeIPReset()
        }
    }

    /// Сама команда демону (без диалога — её зовёт и тест: отказ без демона
    /// обязан быть быстрым и не залипать кнопку).
    func performFakeIPReset() {
        guard !resetting else { return }
        resetting = true
        resetBtn.isEnabled = false
        resetBtn.title = NSLocalizedString("Сбрасываю…", comment: "")
        append("—— сбрасываю fake-IP DNS-кэш ——\n")
        DaemonClient.shared.resetFakeIPCache { [weak self] ok, msg in
            guard let self else { return }
            self.resetting = false
            self.resetBtn.title = NSLocalizedString("🧹 Сбросить fake-IP DNS-кэш", comment: "")
            self.resetBtn.isEnabled = true
            self.append(ok ? "—— сброшено: \(msg) ——\n" : "—— НЕ сброшено: \(msg) ——\n")
        }
    }

    // MARK: - статус

    /// U-5 (скриншот 30.11): статус и ошибка — РАЗНЫЕ строки. Ранее ошибка
    /// дописывалась в ту же строку: окно растягивалось под неё и не давало
    /// себя уменьшить. Чистая функция — тестируется без окна.
    static func stateLines(_ s: DaemonState) -> (main: String, error: String) {
        let main = "демон онлайн · boot \(s.bootID) · gen \(s.generation) · "
            + "режим \(s.mode.rawValue) · box \(s.boxRunning ? "жив" : "нет") · "
            + "tun \(s.tunUp ? "up" : "down") · pf-запечатан: \(s.sealed ? "да" : "нет")"
        return (main, s.lastError.isEmpty ? "" : "⚠ ошибка: \(s.lastError)")
    }

    private func refreshState() {
        DaemonClient.shared.status(from: "diagnostics") { [weak self] s in
            guard let self else { return }
            guard let s else {
                self.stateLabel.stringValue = NSLocalizedString("демон: НЕ ОТВЕЧАЕТ — «⚠ Убить демон», launchd поднимет новый", comment: "")
                self.errorLabel.stringValue = ""
                self.stateLabel.toolTip = nil
                self.errorLabel.toolTip = nil
                return
            }
            let lines = Self.stateLines(s)
            self.stateLabel.stringValue = lines.main
            self.errorLabel.stringValue = lines.error
            // строка статуса усекается по ширине окна — полный текст в тултипе
            self.stateLabel.toolTip = lines.main
            self.errorLabel.toolTip = lines.error.isEmpty ? nil : s.lastError
        }
    }

    // MARK: - лог

    @objc private func reload() {
        let sel = max(0, spanPopup.indexOfSelectedItem)
        append("—— срез за \(Self.spanNames[sel]) ——\n")
        readTail(Self.daemonLog, span: Self.spans[sel], marker: "демон")
        readTail(Self.journalPath, span: Self.spans[sel], marker: "gui")
    }

    /// команда «живого» хвоста файла для обеих секций (тестируется отдельно;
    /// реально запускается только в окне диагностики). unified log не
    /// используется: на macOS 26 NSLog в него не попадает (LR-14)
    static func tailCommand(_ path: String) -> (path: String, args: [String]) {
        ("/usr/bin/tail", ["-F", path])
    }

    /// F-17 (ревью-раунд 3): правило этого файла — ОБА конца Pipe закрывать
    /// явно на всех путях, включая отказ run() (macOS-26 +1 fd за незакрытый
    /// конец → EMFILE, история 28.11)
    private static func closeBoth(_ pipe: Pipe) {
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
    }

    /// хвост файла за последние span секунд. Формат строк обоих логов:
    /// «yyyy-MM-dd HH:mm:ss...» в начале — по нему и режем. Читаем не более
    /// 512 КБ с конца: суточный файл может быть огромным.
    private func readTail(_ path: String, span: TimeInterval, marker: String) {
        q.async { [weak self] in
            guard let self else { return }
            guard let h = FileHandle(forReadingAtPath: path) else {
                DispatchQueue.main.async { self.append("(\(marker): лог не найден: \(path))\n") }
                return
            }
            defer { try? h.close() }
            let size = (try? h.seekToEnd()) ?? 0
            let back = min(size, 512 * 1024)
            h.seek(toFileOffset: size - back)
            let raw = (try? h.readToEnd()) ?? Data()
            let cut = Date().addingTimeInterval(-span)
            var kept = 0
            let out: String = Self.timestampFilter(String(data: raw, encoding: .utf8) ?? "",
                                                    cut: cut, count: &kept)
            DispatchQueue.main.async {
                self.append("— \(marker): \(kept) строк —\n")
                self.append(out.isEmpty ? "(пусто)\n" : out)
            }
        }
    }

    private static func timestampFilter(_ text: String, cut: Date, count: inout Int) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        var kept: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let head = String(line.prefix(19))
            if let t = fmt.date(from: head) {
                if t >= cut { kept.append(String(line)) }
            } else {
                // без таймстампа (многострочный хвост) — тащим за предыдущей
                if !kept.isEmpty { kept.append(String(line)) }
            }
        }
        count = kept.count
        return kept.joined(separator: "\n")
    }

    @objc private func liveToggled() {
        stopTails()
        guard liveCheck.state == .on else { append("—— поток остановлен ——\n"); return }
        append("—— живой поток (демон: tail -F · gui: tail -F) ———\n")
        startTail(Self.daemonLog)
        let cmd = Self.tailCommand(Self.journalPath)
        startProcess(cmd.path, cmd.args)
    }

    private func startTail(_ path: String) {
        startProcess("/usr/bin/tail", ["-F", path])
    }

    private func startProcess(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard !chunk.isEmpty, let s = String(data: chunk, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.append(s) }
        }
        do {
            try p.run()
            tails.append((p, out))
        } catch {
            Self.closeBoth(out)
            append("поток не поднялся (\(path) \(args.first ?? "")): \((error as NSError).localizedDescription)\n")
        }
    }

    private func stopTails() {
        for (p, pipe) in tails {
            p.terminationHandler = nil
            p.terminate()
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        tails.removeAll()
    }

    // MARK: - аварийные кнопки

    @objc private func forceKillDaemon() {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Убить демон принудительно (SIGKILL)?", comment: "")
        alert.informativeText = NSLocalizedString("""
        Зависший awgapprouterd будет убит; launchd поднимет новый экземпляр \
        за пару секунд. Туннель упадёт и поднимется заново (если режим «рабочий»), \
        незащищённое окно — секунды. Требуется пароль администратора.
        """, comment: "")
        alert.addButton(withTitle: NSLocalizedString("Убить", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Отмена", comment: ""))
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.append("→ убиваем awgapprouterd SIGKILL (ждём пароль)…) ")
            self?.q.async {
                let script = NSAppleScript(source:
                    "do shell script \"pkill -9 -x awgapprouterd; pkill -9 -x awgapprouter-box; true\" "
                    + "with administrator privileges")
                var err: NSDictionary?
                script?.executeAndReturnError(&err)
                DispatchQueue.main.async {
                    if err != nil { self?.append("отменено/ошибка\n") }
                    else { self?.append("ок — launchd перезапустит за ~2 с\n") }
                }
            }
        }
    }

    @objc private func updateDaemon() {
        append("→ переустанавливаю демон из бандла (ждём пароль)…) ")
        DaemonClient.shared.installDaemon(force: true) { [weak self] ok, msg in
            self?.append(ok ? "ок: \(msg)\n" : "не удалось: \(msg)\n")
        }
    }

    // MARK: - text

    private func append(_ s: String) {
        // foregroundColor ЯВНО = динамический системный цвет: приложенный
        // attributed string без цвета рисуется дефолтным (тёмным) и на тёмной
        // теме текст пропадал
        textView.textStorage?.append(NSAttributedString(string: s, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.textColor]))
        // срез «хвоста», чтобы окно не раздувалось от суточного потока
        let n = textView.string.count
        if n > maxChars {
            textView.textStorage?.deleteCharacters(in: NSRange(location: 0, length: n - maxChars))
        }
        // U-26 (аудит 05.12): безусловная прокрутка на каждый append делала
        // чтение истории при живом потоке невозможным. Тащим вниз, только
        // если каретка и так у конца (2k символов запаса — «следил за хвостом»)
        let utf16 = textView.string.utf16.count
        let sel = textView.selectedRange()
        if sel.location + sel.length >= utf16 - 2000 {
            textView.scrollToEndOfDocument(nil)
        }
    }
}

extension DiagnosticsWindow: NSWindowDelegate {}
