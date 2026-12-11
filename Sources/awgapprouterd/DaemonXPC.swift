import Foundation
import AWGAppRouterKit

/// XPC-фасад демона. v13: держим набор живых соединений — снимки состояния
/// пушится каждому клиенту, экспортирующему AWGAppRouterObserver (GUI).
/// Транспорт — mach-сервис NSXPC: события доставляются через ядро асинхронно,
/// без пайпов и общей памяти; сорванный клиент отваливается по errorHandler.
///
/// v15 (MAJ-1): mach-сервис доступен ЛЮБОМУ локальному процессу, а публичного
/// API «uid пира» у NSXPC нет (bitcast на xpc_connection_t не мостится — креш,
/// проверено). Поэтому на каждое соединение — свой exported-объект (ConnAgent)
/// с флагом авторизации: методы, кроме version, работают только после
/// успешного handshake(controlKey). Пуш снимков — тоже только авторизованным
/// (иначе любой юзер читает конфиги/эндпоинты из эфира stateChanged).
final class DaemonXPC: NSObject, NSXPCListenerDelegate {
    static let shared = DaemonXPC()

    private let clientsLock = NSLock()
    private var clients: [(agent: ConnAgent, conn: NSXPCConnection)] = []

    private override init() {
        super.init()
        // единственный канал доставки снимков: Supervisor → все GUI
        Supervisor.shared.onPublish = { [weak self] state in
            self?.broadcast(state)
        }
    }

    private func register(_ agent: ConnAgent, _ conn: NSXPCConnection) {
        clientsLock.lock(); clients.append((agent, conn)); clientsLock.unlock()
    }

    private func remove(_ conn: NSXPCConnection) {
        clientsLock.lock(); clients.removeAll { $0.conn === conn }; clientsLock.unlock()
    }

    private func broadcast(_ state: DaemonState) {
        guard let data = try? JSONEncoder().encode(state),
              let json = String(data: data, encoding: .utf8) else { return }
        clientsLock.lock()
        let targets = clients
        clientsLock.unlock()
        let authed = targets.filter { $0.agent.authenticated }
        // LR-40: push-строка — отладочный оракул (LR-35/36), под флагом
        // диагностики; события-ошибки в демоне и так пишутся без гейта
        if FileManager.default.fileExists(atPath: Paths.diagnosticsGate) {
            NSLog("%@", "awgapprouterd: xpc ⇒ push gen=\(state.generation)"
                      + " mode=\(state.mode.rawValue) choice=\(state.globalChoice)"
                      + " actual=\(state.globalActual) клиентам=\(authed.count)")
        }
        for (agent, conn) in targets where agent.authenticated {
            // errorHandler НЕ удаляет клиента: одна сбойная доставка (GUI во
            // время ресайза/сна) не должна глушить пуш навсегда — при этом
            // pull на том же соединении жив, и UI залипал на последнем снимке
            // (ручной тест 30.11: «залипает на запечатано, рефреш обновляет»).
            // Мёртвый пира чинят invalidationHandler/interruptionHandler.
            let observer = conn.remoteObjectProxyWithErrorHandler { _ in } as? AWGAppRouterObserver
            observer?.stateChanged(json)
        }
    }

    // NSXPCListenerDelegate
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // exported-объект НА СОЕДИНЕНИЕ: у методов NSXPC нет параметра
        // «кто звонит», так что флаг авторизации живёт у агента этого conn
        let agent = ConnAgent()
        agent.connection = newConnection
        newConnection.exportedInterface = NSXPCInterface(with: AWGAppRouterDaemon.self)
        newConnection.exportedObject = agent
        // LR-35 корневая (замер 02.12 через трассировку LR-34, механизм —
        // XPCPushDeliveryTests): без remoteObjectInterface каст прокси в
        // AWGAppRouterObserver даёт nil — «observer?.stateChanged(...)» молчал
        // ГОДАМИ: ни доставки, ни errorHandler. Демон рапортовал «⇒ push
        // клиентам=1», GUI не видел НИ ОДНОГО снимка: залипания и «двойная
        // синхронизация» — следствия. Проводка в Kit (PushChannel), оракул там же.
        PushChannel.enableObserver(newConnection)
        // D-12 (аудит 05.12): раньше замыкания держали newConnection сильно,
        // а соединение хранит хендлеры — цикл, и после remove() объект
        // conn+agent навсегда оставались недостижимым мусором (утечка на
        // каждое соединение; mach-сервис открыт любому локальному процессу).
        // Weak: пока соединение живо, его держит clients-массив
        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            // GUI умер — демон и не заметил: состояние живёт в /etc/awgapprouter
            guard let c = newConnection else { return }
            self?.remove(c)
        }
        newConnection.interruptionHandler = { [weak self, weak newConnection] in
            guard let c = newConnection else { return }
            self?.remove(c)
        }
        newConnection.resume()
        // регистрируем сразу, но broadcast фильтрует по agent.authenticated —
        // неавторизованное соединение не получает ни пушей, ни методов
        register(agent, newConnection)
        return true
    }

    // MARK: - exported-объект на соединение

    final class ConnAgent: NSObject, AWGAppRouterDaemon {
        // G-5 (ревью 02.12): флаг пишется на очереди соединения (handshake),
        // а читается из broadcast на applyQ/eventQ — обычный Bool = data race
        // (формально UB; практически — пропущенный/лишний один пуш). Leaf-lock
        // в стиле LR-28: с clientsLock не вкладывается (broadcast снимает
        // снапшот clients под clientsLock, а authenticated фильтрует уже ПОСЛЕ
        // освобождения)
        private let authLock = NSLock()
        private var authed = false
        fileprivate(set) var authenticated: Bool {
            get { authLock.lock(); defer { authLock.unlock() }; return authed }
            set { authLock.lock(); authed = newValue; authLock.unlock() }
        }
        weak var connection: NSXPCConnection?   // ставит listener при accept

        /// LR-34 (запрос хостки 02.12): каждый XPC-вызов виден в
        /// /var/log/awgapprouter-daemon.log (launchd льёт stderr сюда):
        /// «xpc → метод …» при входе, «xpc ← метод …» с итогом. Payload
        /// не пишется — только размеры и id (ключи не должны попасть в лог).
        /// LR-40 (запрос 02.12): по умолчанию ТИХО — строка только при
        /// /etc/awgapprouter/diagnostics (stat на вызов, включается на лету);
        /// force:true — сбойные ✗-строки, они пишутся всегда
        private func xlog(_ s: String, force: Bool = false) {
            guard force || FileManager.default.fileExists(atPath: Paths.diagnosticsGate)
            else { return }
            NSLog("%@", "awgapprouterd: xpc " + s)
        }

        /// бюджет force-строк на соединение (R2-11/R3-1): окно 60 с, не более
        /// 20 строк. Молчаливый отказ = отравленный оракул (хуже), но лог не
        /// должен становиться оружием: ни «отказ», ни «handshake ОТКЛОНЁН»
        /// (перебор ключа) не льются бесконечно. Вызовы одной connection —
        /// сериальны (очередь соединения), гонки нет
        private var denyWindowStart = Date.distantPast
        private var denyWindowCount = 0
        private func logWithinBudget(_ s: String) {
            let now = Date()
            if now.timeIntervalSince(denyWindowStart) > 60 {
                denyWindowStart = now
                denyWindowCount = 0
            }
            denyWindowCount += 1
            if denyWindowCount <= 20 { xlog(s, force: true) }
        }
        private func deny(_ reply: (Bool, String) -> Void) {
            logWithinBudget("✗ отказ (не авторизован handshake)")
            reply(false, "не авторизовано: нужен handshake контрольного ключа")
        }

        func handshake(_ token: String, reply: @escaping (Bool, String) -> Void) {
            // СИНХРОННО на очереди соединения: если убежать в global-очередь,
            // следующий за handshake status() может выполниться раньше, чем
            // встанет authenticated, — GUI получит пустой снимок (гонка).
            let ok = Supervisor.shared.verifyControlToken(token)
            // D-13 (аудит 05.12): повторный неудачный handshake НЕ снимает
            // авторизацию уже авторизованного соединения (битый/назойливый
            // клиент глушил бы сам себя до реконнекта); успех — подтверждает
            if ok { authenticated = true }
            if ok { xlog("← handshake OK", force: true) } else { logWithinBudget("← handshake ОТКЛОНЁН (ключ не совпал)") }
            if ok, let conn = connection,
               let data = try? JSONEncoder().encode(Supervisor.shared.lastState),
               let json = String(data: data, encoding: .utf8) {
                let observer = conn.remoteObjectProxyWithErrorHandler { _ in }
                    as? AWGAppRouterObserver
                observer?.stateChanged(json)
            }
            reply(ok, ok ? "ok" : "контрольный ключ не совпал")
        }

        func sync(_ serversJSON: String, appsJSON: String, listsJSON: String,
                  mode: String, reply: @escaping (Bool, String) -> Void) {
            handleSync(serversJSON: serversJSON, appsJSON: appsJSON,
                       listsJSON: listsJSON, mode: mode, reply: reply)
        }

        /// v16-шим (ревью L-1): трёхаргументный sync старого GUI. Списки при
        /// таком sync ПЕРЕДАЮТСЯ КАК ЕСТЬ (текущие с диска): v16 GUI шлёт их
        /// «пусто», потому что про списки не знает — стирать рабочие списки
        /// было бы тихим вандализмом. Остальное — полный sync.
        func sync(_ serversJSON: String, appsJSON: String, mode: String,
                  reply: @escaping (Bool, String) -> Void) {
            handleSync(serversJSON: serversJSON, appsJSON: appsJSON,
                       listsJSON: Supervisor.shared.currentListsJSON(),
                       mode: mode, reply: reply)
        }

        private func handleSync(serversJSON: String, appsJSON: String, listsJSON: String,
                                mode: String, reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ sync(servers=\(serversJSON.utf8.count)Б, apps=\(appsJSON.utf8.count)Б,"
               + " lists=\(listsJSON.utf8.count)Б, mode=\(mode))")
            DispatchQueue.global(qos: .userInitiated).async {
                guard let m = TunnelMode(rawValue: mode) else {
                    self.xlog("✗ sync: неизвестный режим \(mode)")
                    reply(false, "неизвестный режим: \(mode)")
                    return
                }
                // MAJ-1b+F-5: перевод running→off (снятие защиты) только со
                // СВЕЖИМ (≤60 с) одноразовым off-ack токеном от osascript-admin.
                // F-02 (прогон №14): решение и потребление токена — внутри
                // Supervisor.sync под applyQ (там же, где пишется mode):
                // чтение mode на этой очереди после D-7 давало stale-.off и
                // обход пароля в окне между enqueue и исполнением
                // F-1 (ревью): ok = «применено/сохранено», а не «функция вышла» —
                // отвергнутый ядром конфиг обязан приходить в GUI как ok=false
                let r = Supervisor.shared.sync(serversJSON: serversJSON, appsJSON: appsJSON,
                                               listsJSON: listsJSON, newMode: m)
                self.xlog("← sync ok=\(r.ok) \(r.msg)")
                reply(r.ok, r.msg)
            }
        }

        func setServer(_ id: String, enabled: Bool, reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ setServer(\(id), \(enabled ? "on" : "off"))")
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Supervisor.shared.setServer(id: id, enabled: enabled)
                self.xlog("← setServer(\(id)) ok=\(r.ok) \(r.msg)")
                reply(r.ok, r.msg)
            }
        }

        func setAutoConnect(_ on: Bool, reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ setAutoConnect(\(on ? "on" : "off"))")
            DispatchQueue.global(qos: .userInitiated).async {
                let msg = Supervisor.shared.setAutoConnect(on: on)
                // ok = флаг на диске действительно в состоянии on (отказ в тюрьме
                // даёт msg без записи флага → ok=false, GUI не должен его сохранять)
                let applied = FileManager.default.fileExists(atPath: Paths.autoConnect) == on
                self.xlog("← setAutoConnect ok=\(applied) \(msg)")
                reply(applied, msg)
            }
        }

        /// v21: галочка «перехват системного DNS». ok = файл-гейт на диске в
        /// запрошенном состоянии (отказ записи → ok=false, GUI откатит чекбокс).
        /// Внутри — структурный рестарт ядра, отвечаем нескоро; клиент ждёт
        /// удлинённым бюджетом (applyBudget+).
        func setDNSIntercept(_ on: Bool, reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ setDNSIntercept(\(on ? "on" : "off"))")
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Supervisor.shared.setDNSIntercept(on: on)
                let applied = FileManager.default.fileExists(atPath: Paths.dnsIntercept) == on
                self.xlog("← setDNSIntercept ok=\(applied) \(r.msg)")
                reply(applied && r.ok, r.msg)
            }
        }

        func setGlobalTunnel(_ choice: String, reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ setGlobalTunnel(\(choice))")
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Supervisor.shared.applyGlobalChoice(choice)
                // ok = выбор на диске совпал с запрошенным (отказ «сервера нет»
                // не пишет → ok=false, GUI не хранит несбывшийся выбор)
                let applied = Supervisor.shared.globalChoice == (choice.isEmpty ? "direct" : choice)
                self.xlog("← setGlobalTunnel ok=\(r.ok && applied) \(r.msg)")
                reply(r.ok && applied, r.msg)
            }
        }

        func powerOff(_ reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ powerOff")
            DispatchQueue.global(qos: .userInitiated).async {
                let msg = Supervisor.shared.powerOff()
                self.xlog("← powerOff \(msg)")
                reply(msg == "ok", msg)
            }
        }

        func status(_ reply: @escaping (String) -> Void) {
            guard authenticated else {
                deny { _, _ in }        // троттлинг denial-storm (R2-11)
                reply("{}")
                return
            }
            let s = Supervisor.shared.status()
            let data = (try? JSONEncoder().encode(s)) ?? Data()
            xlog("← status gen=\(s.generation) mode=\(s.mode.rawValue)"
               + " choice=\(s.globalChoice) actual=\(s.globalActual)")
            reply(String(data: data, encoding: .utf8) ?? "{}")
        }

        /// версия открыта: установщик и диагностика сверяют контракт до handshake
        func version(_ reply: @escaping (String) -> Void) {
            let v = Supervisor.shared.version()
            xlog("← version \(v)")
            reply(v)
        }

        // MARK: - LR-32 (v19): диагностика из GUI

        func setVerboseLogging(_ on: Bool, reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ setVerboseLogging(\(on ? "on" : "off"))")
            DispatchQueue.global(qos: .userInitiated).async {
                let msg = Supervisor.shared.setVerboseLogging(on: on)
                // ok = файл на диске в запрошенном состоянии (как setAutoConnect:
                // отказ/прав нет — GUI не должен сохранять несбывшуюся галку)
                let applied = FileManager.default.fileExists(atPath: Paths.diagnosticsGate) == on
                self.xlog("← setVerboseLogging ok=\(applied) \(msg)")
                reply(applied, msg)
            }
        }

        func exportDiagnostics(_ reply: @escaping (Bool, String) -> Void) {
            guard authenticated else {
                deny { _, _ in }
                reply(false, "не авторизовано: нужен handshake контрольного ключа")
                return
            }
            xlog("→ exportDiagnostics")
            // зонды до ~полуминуты — своя очередь, userInitiated: тики/пуши
            // не задерживаем; повторный клик гаснет на GUI (busy-кнопка)
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Supervisor.shared.exportDiagnostics()
                self.xlog("← exportDiagnostics ok=\(r.ok) \(r.msg)")
                reply(r.ok, r.msg)
            }
        }

        // MARK: - P-13 (v20): сброс fake-IP DNS-кэша

        func resetFakeIPCache(_ reply: @escaping (Bool, String) -> Void) {
            guard authenticated else { deny(reply); return }
            xlog("→ resetFakeIPCache")
            // при включённой защите внутри плановый рестарт ядра (секунды) —
            // своя очередь, userInitiated: тики и пуши не задерживаем
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Supervisor.shared.resetFakeIPCache()
                self.xlog("← resetFakeIPCache ok=\(r.ok) \(r.msg)")
                reply(r.ok, r.msg)
            }
        }
    }
}
