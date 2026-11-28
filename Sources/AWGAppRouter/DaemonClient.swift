import AppKit
import AWGAppRouterKit

/// Клиент XPC к привилегированному демону.
/// v13: двусторонний канал — клиент экспортирует AWGAppRouterObserver,
/// демон пушит DaemonState при изменениях (onState); pull (status) остаётся
/// fallback: окно появилось, кнопка ⟳, старый демон без пуша.
final class DaemonClient {
    static let shared = DaemonClient()

    /// сюда прилетают снимки состояния (из пуша или pull) — всегда на main
    var onState: ((DaemonState) -> Void)?

    private var cachedInstalled: Bool?
    /// последняя версия, сообщённая демоном (из pull или push): для сверки
    /// «устарел» в installDaemon, где своего снимка состояния под рукой нет
    private(set) var cachedDaemonVersion: String?
    private var connection: NSXPCConnection? {
        didSet { oldValue?.invalidate() }
    }

    /// приёмник пушей: декларативно слабый — клиент-синглтон, живёт вечно
    private final class Observer: NSObject, AWGAppRouterObserver {
        func stateChanged(_ stateJSON: String) {
            guard let s = try? JSONDecoder().decode(DaemonState.self,
                                                   from: Data(stateJSON.utf8)) else { return }
            DispatchQueue.main.async {
                if !s.daemonVersion.isEmpty { DaemonClient.shared.cachedDaemonVersion = s.daemonVersion }
                DaemonClient.shared.onState?(s)
            }
        }
    }
    private let observer = Observer()

    private func connect() -> NSXPCConnection {
        if let c = connection { return c }
        let c = NSXPCConnection(machServiceName: "com.awgapprouter.daemon",
                                options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: AWGAppRouterDaemon.self)
        // пуш-канал: демон шлёт stateChanged в этот exported-объект
        c.exportedInterface = NSXPCInterface(with: AWGAppRouterObserver.self)
        c.exportedObject = observer
        // демон перезапускается (⟳, reboot) — сокет рвётся; сбрасываем кэш,
        // следующий вызов откроет свежее соединение сам
        c.interruptionHandler = { [weak self] in self?.connection = nil }
        c.resume()
        connection = c
        handshake(c)
        return c
    }

    /// v15 (MAJ-1): предъявить контрольный ключ. Вызываем ВСЕГДА первым на
    /// свежем соединении: XPC доставляет вызовы одного соединения по порядку,
    /// поэтому последующие status/sync придут уже авторизованными.
    /// Старый демон без handshake — вызов молча не дойдёт (селектора нет в
    /// его интерфейсе), но старый демон и так принимает всё — совместимость.
    private func handshake(_ c: NSXPCConnection) {
        let url = Paths.appSupport.appendingPathComponent(ControlKey.fileName)
        guard let token = ControlKey.loadOrCreate(at: url) else {
            NSLog("AWGAppRouter: контрольный ключ не создан — демон отклонит команды")
            return
        }
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in } as? AWGAppRouterDaemon
        proxy?.handshake(token) { ok, msg in
            if !ok { NSLog("AWGAppRouter: handshake отклонён демоном: %@", msg) }
        }
    }

    /// ошибка XPC — соединение протухло: сбросить кэш
    private func dropConnection() { connection = nil }

    /// Страховка от зависшего пира: если демон зарегистрирован в launchd, но
    /// его поток стоит, XPC НЕ возвращает ошибку — ни reply, ни errorHandler
    /// не срабатывают никогда. Без дедлайна UI замирал намертво (pending/
    /// syncing=true, кнопки глухи). Первый сработавший канал выигрывает.
    private func guardXPC<T>(timeout: TimeInterval = 4, fallback: T,
                             _ invoke: (@escaping (T) -> Void) -> Void,
                             completion: @escaping (T) -> Void) {
        let lock = NSLock()
        var done = false
        func settle(_ v: T) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            DispatchQueue.main.async { completion(v) }
        }
        invoke(settle)
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            lock.lock(); let late = done; lock.unlock()
            guard !late else { return }
            self.dropConnection()
            settle(fallback)
        }
    }

    /// Демон установлен (бинарь на месте)? Проверяем диск ВСЕГДА — кэш «false»
    /// раньше запирал UI («пропали кнопки») после временного разрыва XPC.
    /// cachedInstalled означает лишь «демон живо отвечал недавно» (для probe).
    func daemonInstalled() -> Bool {
        let ok = FileManager.default.isExecutableFile(atPath: "/usr/local/lib/awgapprouter/awgapprouterd")
        cachedInstalled = ok
        return ok
    }

    func resetCache() { cachedInstalled = nil }

    /// Наш релизный номер (из бандла; dev-сборка без plist — из кода).
    var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? appReleaseVersion
    }

    /// Установленный демон устарел? Сверяем с ПОРОГОМ minDaemonVersion, а не
    /// по любому расхождению: UI-only релиз (minDaemonVersion не меняли) НЕ
    /// требует переустановки рабочего демона. Демон приносит свою daemonVersion
    /// в status; ниже порога → «устарел». reportedVersion nil → берём кэш;
    /// пусто (старый демон без версии / снимка не было) → «устарел» (безопасно).
    func daemonNeedsUpdate(reportedVersion: String? = nil) -> Bool {
        guard daemonInstalled() else { return false }
        let v = reportedVersion ?? cachedDaemonVersion
        guard let v, !v.isEmpty else { return true }
        return daemonVersionOlderThan(v, than: minDaemonVersion)
    }

    /// Быстрая синхронная проверка присутствия демона (не больше 2 с).
    func probe() {
        let sem = DispatchSemaphore(value: 0)
        let proxy = connect().remoteObjectProxyWithErrorHandler { [weak self] _ in
            self?.dropConnection()
            self?.cachedInstalled = nil
            sem.signal()
        } as? AWGAppRouterDaemon
        proxy?.status { [weak self] _ in
            self?.cachedInstalled = true
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
    }

    /// Синхронизировать серверы+приложения и применить.
    func sync(servers: [ServerSpec], apps: [AppRule], mode: TunnelMode,
              completion: @escaping (Bool, String) -> Void) {
        guard daemonInstalled() else {
            completion(false, "Демон не установлен. «Установить демон…»")
            return
        }
        func enc<T: Encodable>(_ v: T) -> String {
            String(data: (try? JSONEncoder().encode(v)) ?? Data("[]".utf8),
                   encoding: .utf8) ?? "[]"
        }
        guardXPC(fallback: (false, "демон не отвечает — «⟳ Обновить демон»")) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                self?.cachedInstalled = nil
                settle((false, "Демон недоступен: \(error.localizedDescription)"))
            } as? AWGAppRouterDaemon
            proxy?.sync(enc(servers), appsJSON: enc(apps), mode: mode.rawValue) { ok, msg in
                settle((ok, msg))
            } ?? settle((false, "демон недоступен"))
        } completion: { ok, msg in completion(ok, msg) }
    }

    /// Подключить/отключить один сервер.
    func setServer(id: String, enabled: Bool, completion: @escaping (Bool, String) -> Void) {
        guard daemonInstalled() else {
            completion(false, "Демон не установлен")
            return
        }
        guardXPC(fallback: (false, "демон не отвечает — «⟳ Обновить демон»")) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, "Демон недоступен: \(error.localizedDescription)"))
            } as? AWGAppRouterDaemon
            proxy?.setServer(id, enabled: enabled) { ok, msg in settle((ok, msg)) }
                ?? settle((false, "демон недоступен"))
        } completion: { ok, msg in completion(ok, msg) }
    }

    /// «Подключать нужные серверы при старте системы» (Настройки) — демоном.
    func setAutoConnect(_ on: Bool, completion: @escaping (Bool, String) -> Void) {
        guard daemonInstalled() else {
            completion(false, "Демон не установлен")
            return
        }
        guardXPC(fallback: (false, "демон не отвечает — «⟳ Обновить демон»")) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, "Демон недоступен: \(error.localizedDescription)"))
            } as? AWGAppRouterDaemon
            proxy?.setAutoConnect(on) { ok, msg in settle((ok, msg)) }
                ?? settle((false, "демон недоступен"))
        } completion: { ok, msg in completion(ok, msg) }
    }

    /// Полное выключение ядра: сначала одноразовый admin-токен через osascript,
    /// потом команда демону. Диалог с паролем показывает система, не мы.
    func powerOff(completion: @escaping (Bool, String) -> Void) {
        guard daemonInstalled() else {
            completion(false, "Демон не установлен")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // osascript создаёт токен от root — это и есть парольные ворота
            let appleScript = NSAppleScript(source:
                "do shell script \"umask 077; touch /etc/awgapprouter/off-ack\" with administrator privileges")
            var errDict: NSDictionary?
            appleScript?.executeAndReturnError(&errDict)
            if let err = errDict, err["NSErrorCode"] as? Int != nil {
                DispatchQueue.main.async { completion(false, "отменено") }
                return
            }
            self.guardXPC(fallback: (false, "демон не отвечает — «⟳ Обновить демон» перезапустит его")) { settle in
                let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                    self?.dropConnection()
                    settle((false, "Демон недоступен: \(error.localizedDescription)"))
                } as? AWGAppRouterDaemon
                proxy?.powerOff { ok, msg in settle((ok, msg)) }
                    ?? settle((false, "демон недоступен"))
            } completion: { ok, msg in completion(ok, msg) }
        }
    }

    func status(completion: @escaping (DaemonState?) -> Void) {
        guard daemonInstalled() else { completion(nil); return }
        // зависший демон: reply не придёт, errorHandler не дёрнется — 4 с и offline
        guardXPC(fallback: nil as DaemonState?) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] _ in
                self?.dropConnection()   // перезапуск демона — переподключимся на следующем тике
                settle(nil)
            } as? AWGAppRouterDaemon
            proxy?.status { json in
                settle(try? JSONDecoder().decode(DaemonState.self, from: Data(json.utf8)))
            } ?? settle(nil)
        } completion: { s in
            if let v = s?.daemonVersion, !v.isEmpty { self.cachedDaemonVersion = v }
            completion(s)
        }
    }

    /// Установка/обновление демона: один admin-промпт, дальше скрипт делает всё.
    /// Скрипт НЕ исполняется из бандла напрямую: свежескачанный бандл в карантине
    /// и/или в App Translocation — exec внутреннего скрипта молча блокируется.
    /// Читаем содержимое и исполняем свою копию из /tmp: файлы, созданные нашим
    /// процессом, карантина не несут.
    /// knownVersion — только что декодированный снимок вызывающего (наш кэш
    /// может быть на поколение старее после обновления демона).
    func installDaemon(force: Bool = false, knownVersion: String? = nil,
                       completion: @escaping (Bool, String) -> Void) {
        if daemonInstalled() && !force &&
            !daemonNeedsUpdate(reportedVersion: knownVersion ?? cachedDaemonVersion) {
            cachedInstalled = true
            completion(true, "демон уже установлен")
            return
        }
        let resDir = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).path
        let script = (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
            .appendingPathComponent("install-privileged.sh").path
        guard FileManager.default.fileExists(atPath: script) else {
            DispatchQueue.main.async { completion(false, "скрипт установки не найден в пакете") }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // MIN-1: не общий /tmp (at symlink/symlink — плюс тривиальный race на
            // controllable path) — приватный TMPDIR пользователя (каталог 0700),
            // путь так же стабилен для osascript, file 0700 (root читает всегда)
            let tmp = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("awgapprouter-install-\(ProcessInfo.processInfo.processIdentifier).sh")
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: script))
                try data.write(to: URL(fileURLWithPath: tmp))
                try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                      ofItemAtPath: tmp)
            } catch {
                DispatchQueue.main.async {
                    completion(false, "не удалось подготовить скрипт установки: \(error.localizedDescription)")
                }
                return
            }
            // одиночные кавычки для AWG_RES (путь бандла с пробелом); апостроф
            // в пути экранируем по rules shell-quoting, чтобы не разваливало команду
            let resQuoted = "'" + resDir.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let cmd = "AWG_RES=\(resQuoted) sh \(tmp) 2>&1; rc=$?; rm -f \(tmp); exit $rc"
            let appleScript = NSAppleScript(source: "do shell script \"\(cmd)\" with administrator privileges")
            var errDict: NSDictionary?
            _ = appleScript?.executeAndReturnError(&errDict)
            // настоящая причина падения: ключи NSAppleScript-ошибки —
            // NSAppleScriptErrorMessage/BriefMessage/Number (не NSerrorString)
            let errMsg: String? = errDict.map { d in
                (d["NSAppleScriptErrorMessage"] as? String)
                    ?? (d["NSAppleScriptErrorBriefMessage"] as? String)
                    ?? (d["NSAppleScriptErrorNumber"].map { "osascript error \($0)" })
                    ?? d.description
            }
            // авторитет — живой демон, не код osascript: установка могла пройти,
            // а osascript споткнуться (гонка launchctl) — UI не должен врать.
            // launchd поднимает демона до нескольких секунд — ждём и перепроверяем
            var alive = false
            for _ in 0..<8 {
                self.cachedInstalled = nil
                self.probe()
                if self.cachedInstalled == true { alive = true; break }
                Thread.sleep(forTimeInterval: 1.0)
            }
            DispatchQueue.main.async {
                self.cachedInstalled = alive
                completion(alive, alive ? "демон установлен и запущен"
                                        : (errMsg ?? "демон не отвечает после установки"))
            }
        }
    }
}
