import AppKit
import ServiceManagement
import AWGAppRouterKit   // style#21: Paths.launchDaemonPlist — один канон пути

/// «Настройки» — три рубильника автозапуска:
///   • демон при старте системы (LaunchDaemon /Library/LaunchDaemons — выключается
///     bootout+удалением plist, включается переустановкой из бандла; пароль админа);
///   • автоподключение нужных серверов при старте демона (флаг в /etc,XPC);
///   • UI-приложение при старте системы (SMAppService логин-айтем, без пароля).
/// Чекбоксы читают РЕАЛЬНОЕ состояние (диск / снимок демона / SMAppService),
/// а не память — после ручных правок в терминале окно не врёт. osascript/SM/XPC —
/// в фоне, главный поток только рисует; на время действия чекбокс глушится (busy),
/// при отмене/ошибке возвращается в прежнее состояние.
public final class SettingsWindow: NSObject {
    public static let shared = SettingsWindow()

    var window: NSWindow!   // internal (LR-32): сборку проверяет тест
    private let daemonCheck = NSButton(checkboxWithTitle: NSLocalizedString("Стартовать демон при старте системы", comment: ""),
                                       target: nil, action: nil)
    private let autoConnectCheck = NSButton(checkboxWithTitle:
                                        NSLocalizedString("Автоподключать нужные серверы при старте демона", comment: ""),
                                        target: nil, action: nil)
    private let guiCheck = NSButton(checkboxWithTitle: NSLocalizedString("Стартовать приложение AWG App Router при старте системы", comment: ""),
                                    target: nil, action: nil)
    /// LR-32: подробные логи (гейт-файл у демона, /etc root-only — истина
    /// только в снимке; локального зеркала нет: без демона флаг бессмыслен)
    private let verboseCheck = NSButton(checkboxWithTitle: NSLocalizedString("Подробные логи (для диагностики)", comment: ""),
                                        target: nil, action: nil)
    /// v21: перехват системного DNS (P-12 галочка, решение хостки 11.12).
    /// Истина — гейт-файл у демона, отражается в снимке; локального зеркала
    /// нет (без демона флаг не на что вешать).
    private let dnsInterceptCheck = NSButton(checkboxWithTitle: NSLocalizedString("Перехватывать системный DNS (fake-IP для приложений getaddrinfo)", comment: ""),
                                             target: nil, action: nil)
    private let daemonHint = NSTextField(wrappingLabelWithString: "")
    private let autoConnectHint = NSTextField(wrappingLabelWithString: "")
    private let guiHint = NSTextField(wrappingLabelWithString: "")
    private let verboseHint = NSTextField(wrappingLabelWithString: "")
    private let dnsInterceptHint = NSTextField(wrappingLabelWithString: "")
    private var busy = false

    private let q = DispatchQueue(label: "awgapprouter.settings", qos: .userInitiated)

    public func show() {
        if window == nil { build() }
        refresh()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - layout

    /// internal (LR-32): сборку окна проверяет тест (тот же приём, что build у DiagnosticsWindow)
    func build() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        window.title = NSLocalizedString("Настройки AWG App Router", comment: "")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let content = NSView()

        daemonCheck.target = self
        daemonCheck.action = #selector(daemonToggled)
        daemonCheck.font = .systemFont(ofSize: 13)

        autoConnectCheck.target = self
        autoConnectCheck.action = #selector(autoConnectToggled)
        autoConnectCheck.font = .systemFont(ofSize: 13)

        guiCheck.target = self
        guiCheck.action = #selector(guiToggled)
        guiCheck.font = .systemFont(ofSize: 13)

        verboseCheck.target = self
        verboseCheck.action = #selector(verboseToggled)
        verboseCheck.font = .systemFont(ofSize: 13)
        verboseCheck.identifier = NSUserInterfaceItemIdentifier("settings-verbose")

        dnsInterceptCheck.target = self
        dnsInterceptCheck.action = #selector(dnsInterceptToggled)
        dnsInterceptCheck.font = .systemFont(ofSize: 13)
        dnsInterceptCheck.identifier = NSUserInterfaceItemIdentifier("settings-dns-intercept")

        for h in [daemonHint, autoConnectHint, guiHint, verboseHint, dnsInterceptHint] {
            h.font = .systemFont(ofSize: 11)
            h.textColor = .secondaryLabelColor   // динамический — сам светлеет с темой
        }

        let stack = NSStackView(views: [daemonCheck, daemonHint,
                                         autoConnectCheck, autoConnectHint,
                                         guiCheck, guiHint,
                                         verboseCheck, verboseHint,
                                         dnsInterceptCheck, dnsInterceptHint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
        ])
        window.contentView = content
    }

    /// состояние с диска/сервисов — окно всегда говорит правду
    private func refresh() {
        let daemonOn = FileManager.default.fileExists(atPath: Paths.launchDaemonPlist)
        daemonCheck.state = daemonOn ? .on : .off
        daemonHint.stringValue = daemonOn
            ? NSLocalizedString("LaunchDaemon com.awgapprouter.daemon (KeepAlive) — защита поднимается сама после перезагрузки. Рекомендуем.", comment: "")
            : NSLocalizedString("Демон не автозапускается: после перезагрузки защиты не будет, пока не включишь снова.", comment: "")

        // автоподключение: истина — в снимке демона (флаг /etc root-only);
        // демон offline — локальное зеркало из store
        DaemonClient.shared.status(from: "settings") { [weak self] st in
            guard let self, !self.busy else { return }
            let on = st?.autostartConnect ?? Store.shared.autostartConnect
            self.autoConnectCheck.state = on ? .on : .off
            self.autoConnectHint.stringValue = on
                ? NSLocalizedString("После перезагрузки демон сам включит серверы, к которым привязаны приложения, — как «Подключиться». Тюрьма при «Выключить» не ломается.", comment: "")
                : NSLocalizedString("После перезагрузки будет тюрьма (серверы выключены) — подключение вручную.", comment: "")
            // LR-32: подробные логи — истина только у демона (зеркала нет:
            // без демона файл-гейт некому ни создать, ни прочитать)
            // v21: перехват системного DNS — тоже истина только в снимке.
            // Обновляем ДО verbose-ветки: её guard !holdError рано выходит,
            // а залипать чужой ошибкой этот чекбокс не должен.
            if let st {
                self.dnsInterceptCheck.isEnabled = true
                self.dnsInterceptCheck.state = st.dnsIntercept ? .on : .off
                if Date().timeIntervalSince(self.dnsInterceptErrorAt ?? .distantPast) >= 20 {
                    self.dnsInterceptHint.stringValue = st.dnsIntercept
                        ? NSLocalizedString("Включено: пока туннель жив, запросы системного резолвера идут через ядро. Приложения вне списка (curl, терминальные утилиты) получают адреса нашего fake-IP-пула и резолвятся ролью своего сервера. Включайте, если роутер сам раздаёт fake-IP или закреплённое приложение не может резолвить через туннель.", comment: "")
                        : NSLocalizedString("Выключено: системный DNS работает как раньше, через роутер. Включите, если приложение по имени (curl, CLI) не резолвится через туннель — например, на сетях, где роутер сам раздаёт fake-IP (об этом есть предупреждение на главной).", comment: "")
                }
            } else {
                self.dnsInterceptHint.stringValue = NSLocalizedString("Демон не отвечает — состояние перехвата неизвестно.", comment: "")
            }
            let holdError = self.verboseErrorAt.map { Date().timeIntervalSince($0) < 20 } ?? false
            if let st {
                self.verboseCheck.isEnabled = true
                self.verboseCheck.state = st.verboseLogging ? .on : .off
                guard !holdError else { return }   // hint остаётся: причина важнее generic-текста
                self.verboseHint.stringValue = st.verboseLogging
                    ? NSLocalizedString("Демон пишет трассировку XPC/снимков в свой журнал; debug-уровень ядра включится с ближайшего перезапуска. Оставь включённым, пока разбираем проблему.", comment: "")
                    : NSLocalizedString("Обычный режим: в журнале демона — только события и ошибки. Включи на время разбора проблемы (архив — в «Диагностике»).", comment: "")
            } else if !holdError {
                self.verboseHint.stringValue = NSLocalizedString("Демон не отвечает — состояние подробных логов неизвестно.", comment: "")
            }
        }

        let guiOn: Bool
        if #available(macOS 13.0, *) {
            guiOn = SMAppService.mainApp.status == .enabled
        } else {
            guiOn = false
        }
        guiCheck.state = guiOn ? .on : .off
        guiHint.stringValue = NSLocalizedString("Иконка в трее после логина. Не нужно, если запускаешь приложение для управления демоном сам.", comment: "")
    }

    private func setBusy(_ b: Bool) {
        busy = b
        daemonCheck.isEnabled = !b
        autoConnectCheck.isEnabled = !b
        guiCheck.isEnabled = !b
        verboseCheck.isEnabled = !b
        dnsInterceptCheck.isEnabled = !b
    }

    // MARK: - демон

    @objc private func daemonToggled() {
        guard !busy else { return }
        let wantOn = daemonCheck.state == .on
        if wantOn {
            setBusy(true)
            daemonHint.stringValue = NSLocalizedString("Устанавливаем LaunchDaemon (понадобится пароль администратора)…", comment: "")
            DaemonClient.shared.installDaemon(force: true) { [weak self] ok, msg in
                self?.setBusy(false)
                self?.refresh()
                if !ok { self?.daemonHint.stringValue = String(format: NSLocalizedString("Не удалось: %1@", comment: ""), msg) }
            }
            return
        }
        // выключение — с подтверждением: демон умрёт сразу, туннель упадёт
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Выключить автозапуск демона?", comment: "")
        alert.informativeText = NSLocalizedString("""
        Демон будет остановлен прямо сейчас (launchctl bootout) и удалён \
        автозапуск: после перезагрузки защиты не будет вовсе. Туннель упадёт \
        сразу; запечатанные pf-правила останутся до перезагрузки — приложения, \
        которые шли через туннель, останутся без сети (утечки не будет). \
        Требуется пароль администратора.
        """, comment: "")
        alert.addButton(withTitle: NSLocalizedString("Выключить", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Отмена", comment: ""))
        alert.alertStyle = .warning
        setBusy(true)
        alert.beginSheetModal(for: window) { [weak self] resp in
            guard let self else { return }
            guard resp == .alertFirstButtonReturn else {
                self.setBusy(false); self.refresh(); return
            }
            self.q.async {
                let script = NSAppleScript(source:
                    "do shell script \"launchctl bootout system/com.awgapprouter.daemon 2>/dev/null; "
                    + "pkill -TERM -x awgapprouter-box; rm -f /Library/LaunchDaemons/com.awgapprouter.daemon.plist; true\" "
                    + "with administrator privileges")
                var err: NSDictionary?
                script?.executeAndReturnError(&err)
                DispatchQueue.main.async {
                    self.setBusy(false)
                    self.refresh()
                    if err != nil { self.daemonHint.stringValue = NSLocalizedString("Отменено (нужен пароль) — автозапуск оставлен", comment: "") }
                }
            }
        }
    }

    // MARK: - автоподключение

    /// Применяется не сейчас, а на следующем старте демона (boot) — поэтому
    /// безConfirm: переключение ничего живого не рвёт.
    @objc private func autoConnectToggled() {
        guard !busy else { return }
        // U-24 (аудит 05.12): единственный рубильник окна без busy — два
        // быстрых переключения гоняли параллельные setAutoConnect, колбэки
        // переключали чекбокс под пальцем (ср. verboseToggled)
        setBusy(true)
        let wantOn = autoConnectCheck.state == .on
        autoConnectHint.stringValue = NSLocalizedString("Сохраняем…", comment: "")
        DaemonClient.shared.setAutoConnect(wantOn) { [weak self] ok, msg in
            guard let self else { return }
            self.setBusy(false)
            if ok {
                Store.shared.setAutostartConnect(wantOn)   // зеркало на случай offline
                self.refresh()
            } else {
                if DaemonClient.shared.daemonInstalled() {
                    // демон жив, но ОТКАЗАЛ (например, тюрьма) — намерение не
                    // сохраняем: явное «Выключить» приоритетнее рубильника
                    self.refresh()
                    self.autoConnectHint.stringValue = msg
                } else {
                    // демон не установлен: помним намерение локально —
                    // установщик засеет флаг из store при первом install
                    Store.shared.setAutostartConnect(wantOn)
                    self.autoConnectCheck.state = wantOn ? .on : .off
                    self.autoConnectHint.stringValue = String(format:
                        NSLocalizedString("Демон пока не принял (%1@). Намерение сохранено — применится при установке/перезагрузке.", comment: ""), msg)
                }
            }
        }
    }

    // MARK: - подробные логи (LR-32)

    /// G-14: причина отказа (демон стар/не отвечает) жила ровно до ближайшего
    /// асинхронного refresh-колбэка — тот ставил generic-текст, и пользователь
    /// терял «почему». Держим ошибку 20 с: за это время refresh hint не трогает
    private var verboseErrorAt: Date?
    /// v21: та же схема удержания ошибки, что verboseErrorAt (G-14)
    private var dnsInterceptErrorAt: Date?

    /// Флаг живёт у демона (файл-гейт). Галка ничего не рвёт и не рестартит —
    /// confirm не нужен; при отказе откатываемся по снимку (refresh).
    /// v21: галочка «перехватывать системный DNS». Переключение структурно
    /// меняет конфиг — демон перезапустит ядро (секунды без туннеля), ждём
    /// удлинённым бюджетом (setDNSIntercept внутри DaemonClient).
    @objc private func dnsInterceptToggled() {
        guard !busy else { return }
        let wantOn = dnsInterceptCheck.state == .on
        setBusy(true)
        dnsInterceptHint.stringValue = wantOn
            ? NSLocalizedString("Включаем: перезапуск ядра, несколько секунд…", comment: "")
            : NSLocalizedString("Выключаем…", comment: "")
        dnsInterceptErrorAt = nil
        DaemonClient.shared.setDNSIntercept(wantOn) { [weak self] ok, msg in
            guard let self else { return }
            self.setBusy(false)
            if !ok {
                self.dnsInterceptCheck.state = wantOn ? .off : .on   // до refresh с диска
                self.dnsInterceptHint.stringValue = msg
                self.dnsInterceptErrorAt = Date()                    // G-14: refresh не затрёт причину
                return
            }
            self.refresh()
        }
    }

    @objc private func verboseToggled() {
        guard !busy else { return }
        let wantOn = verboseCheck.state == .on
        setBusy(true)
        verboseHint.stringValue = NSLocalizedString("Сохраняем…", comment: "")
        verboseErrorAt = nil   // свежее намерение — старая ошибка не держит hint
        DaemonClient.shared.setVerboseLogging(wantOn) { [weak self] ok, msg in
            guard let self else { return }
            self.setBusy(false)
            if !ok {
                self.verboseCheck.state = wantOn ? .off : .on   // до refresh с disks
                self.verboseHint.stringValue = msg
                self.verboseErrorAt = Date()                    // G-14: не дать refresh затереть причину
                return
            }
            self.refresh()
        }
    }

    // MARK: - UI

    @objc private func guiToggled() {
        guard !busy else { return }
        let wantOn = guiCheck.state == .on
        setBusy(true)
        q.async {
            // SMAppService трогает launchd — пусть не висит на главном потоке
            var failure: String?
            if #available(macOS 13.0, *) {
                do {
                    if wantOn { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                } catch {
                    failure = error.localizedDescription
                }
            } else {
                failure = NSLocalizedString("SMAppService требует macOS 13+", comment: "")
            }
            DispatchQueue.main.async {
                self.setBusy(false)
                if let f = failure {
                    self.refresh()   // откатить галку по реальному состоянию
                    self.guiHint.stringValue = String(format: NSLocalizedString("Не удалось: %1@", comment: ""), f)
                } else {
                    self.refresh()
                }
            }
        }
    }
}

extension SettingsWindow: NSWindowDelegate {}
