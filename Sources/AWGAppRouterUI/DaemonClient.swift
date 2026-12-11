import AppKit
import AWGAppRouterKit

/// Клиент XPC к привилегированному демону.
/// v13: двусторонний канал — клиент экспортирует AWGAppRouterObserver,
/// демон пушит DaemonState при изменениях (onState); pull (status) остаётся
/// fallback: окно появилось, кнопка ⟳, старый демон без пуша.
public final class DaemonClient {
    public static let shared = DaemonClient()

    /// сюда прилетают снимки состояния (из пуша или pull) — всегда на main
    var onState: ((DaemonState) -> Void)?

    private var cachedInstalled: Bool?
    /// последняя версия, сообщённая демоном (из pull или push): для сверки
    /// «устарел» в installDaemon, где своего снимка состояния под рукой нет
    private(set) var cachedDaemonVersion: String?
    /// протокол демона из снимка (v18); «0»/nil — неизвестен (старый демон)
    private(set) var cachedDaemonProto: String?
    // U-1 (аудит 05.12): connect()/drop писались из main, global-очередей и
    // interruptionHandler без сериализации — два потока создавали по
    // соединению, первое инвалидировалось didSet'ом, вызовы на нём падали.
    private let connLock = NSLock()
    private var connection: NSXPCConnection? {
        didSet { oldValue?.invalidate() }
    }

    /// приёмник пушей: декларативно слабый — клиент-синглтон, живёт вечно.
    /// internal — тест трассировки (LR-34) подаёт снимки напрямую
    final class Observer: NSObject, AWGAppRouterObserver {
        func stateChanged(_ stateJSON: String) {
            // U-2 (аудит 05.12): и в пуше снимок без подписи (пустой bootID) —
            // мусор, тот же путь, что «не разобрался»: честный pull
            guard let s = try? JSONDecoder().decode(DaemonState.self,
                                                   from: Data(stateJSON.utf8)),
                  s.looksLikeRealSnapshot else {
                // пропуск пуша раньше был ТИХИМ — UI залипал на прошлом снимке
                // и никто не знал почему. Логируем и сами просим pull
                GuiLog.always("push: снимок не разобрался — запрашиваем pull")
                DispatchQueue.main.async {
                    DaemonClient.shared.status(from: "push-broken") { st in
                        if let st { DaemonClient.shared.onState?(st) }
                    }
                }
                return
            }
            // LR-34: каждый снимок с generation — видно КТО что прислал и в
            // каком порядке (разбор тайны двойной «(синхронизация)»)
            GuiLog.trace("xpc ← push gen=\(s.generation) mode=\(s.mode.rawValue)"
                       + " choice=\(s.globalChoice) actual=\(s.globalActual)")
            DispatchQueue.main.async {
                if !s.daemonVersion.isEmpty { DaemonClient.shared.cachedDaemonVersion = s.daemonVersion }
                if s.proto != "0" { DaemonClient.shared.cachedDaemonProto = s.proto }
                DaemonClient.shared.onState?(s)
            }
        }
    }
    private let observer = Observer()

    private func connect() -> NSXPCConnection {
        connLock.lock(); defer { connLock.unlock() }
        if let c = connection { return c }
        let c = NSXPCConnection(machServiceName: "com.awgapprouter.daemon",
                                options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: AWGAppRouterDaemon.self)
        // пуш-канал: демон шлёт stateChanged в этот exported-объект
        c.exportedInterface = NSXPCInterface(with: AWGAppRouterObserver.self)
        c.exportedObject = observer
        // демон перезапускается (⟳, reboot) — сокет рвётся; сбрасываем кэш,
        // следующий вызов откроет свежее соединение сам
        c.interruptionHandler = { [weak self] in self?.dropConnection() }   // U-1: тот же лок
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
            GuiLog.always("контрольный ключ не создан — демон отклонит команды")
            return
        }
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in } as? AWGAppRouterDaemon
        traceSend("handshake")
        proxy?.handshake(token) { [weak self] ok, msg in
            if ok { self?.traceGot("handshake ok") }
            else { GuiLog.always("handshake отклонён демоном: \(msg)") }
        }
    }

    /// ошибка XPC — соединение протухло: сбросить кэш
    private func dropConnection() {
        connLock.lock(); connection = nil; connLock.unlock()   // U-1
        // style#6 (аудит 05.12): кэш версии/протокола никогда не сбрасывался —
        // после переката демона blocksV17Sync мог решать по версии ПРЕЖНЕГО
        // экземпляра до первого снимка. Протухло соединение — протухла и
        // идентичность; первый же живой снимок заполнит кэш заново
        cachedDaemonVersion = nil
        cachedDaemonProto = nil
    }

    // LR-34 (запрос хостки 02.12 — «хочу сам видеть поток XPC»): каждая
    // команда пишется в gui.log с миллисекундами: → отправил, ← ответ,
    // ✗ отказ/таймаут. В песочнице AWG_NO_DAEMON строки тоже пишутся —
    // журнал не зависит от транспорта (тестируется напрямую)
    private func traceSend(_ s: String) { GuiLog.trace("xpc → \(s)") }
    private func traceGot(_ s: String) { GuiLog.trace("xpc ← \(s)") }
    // LR-40: ✗ — не трасса, а сбой: пишется безусловно (единственный след
    // «немого» демона для пользователя)
    private func traceNo(_ s: String) { GuiLog.always("xpc ✗ \(s)") }

    /// Синхронный pull снимка (для верификации после установки; reply приходит
    /// на фоновой очереди XPC — допустимо ждать и на вызывающем потоке).
    private func statusSync(timeout: TimeInterval = 3) -> DaemonState? {
        let sem = DispatchSemaphore(value: 0)
        var result: DaemonState?
        let proxy = connect().remoteObjectProxyWithErrorHandler { [weak self] _ in
            self?.dropConnection()
            sem.signal()
        } as? AWGAppRouterDaemon
        proxy?.status { json in
            var s = try? JSONDecoder().decode(DaemonState.self, from: Data(json.utf8))
            if s?.looksLikeRealSnapshot != true { s = nil }   // U-2, см. status
            result = s
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
        return result
    }

    /// Q-4 (ревью PR #1): бюджет команд, которые демон исполняет на applyQ
    /// (sync, setServer, setGlobalTunnel, powerOff). Худший случай структурного
    /// рестарта: terminateBox ≤ 1 с + killOrphans ≤ 8 с + pgrep ≈ 9–10 с.
    /// Бюджет 4 с срабатывал раньше ответа демона — GUI писал «демон не
    /// отвечает» над живым рестартом. R-6: команда может встать в очередь за
    /// уже идущим рестартом (applyQ сериализована) — тогда суммарно до ~20 с,
    /// поэтому 25 с. Быстрые команды (status, setAutoConnect,
    /// setVerboseLogging) остаются на 4 с, длинные (exportDiagnostics,
    /// resetFakeIPCache) — на своих.
    private static let applyBudget: TimeInterval = 25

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
    /// В тест-процессе демона НЕТ (LR-23): Mach-имя видно вне песочницы HOME,
    /// а daemonInstalled() на машине разработчика — true; без выключателя UI-тест,
    /// дёргающий syncNow, пушает песочные фикстуры в боевой демон
    private var testsForbidDaemon: Bool {
        ProcessInfo.processInfo.environment["AWG_NO_DAEMON"] == "1"
    }

    func daemonInstalled() -> Bool {
        if testsForbidDaemon { cachedInstalled = false; return false }
        let ok = FileManager.default.isExecutableFile(atPath: "/usr/local/lib/awgapprouter/awgapprouterd")
        cachedInstalled = ok
        return ok
    }

    func resetCache() {
        cachedInstalled = nil
        cachedDaemonVersion = nil    // style#6: «демона больше нет» — и версия его неведома
        cachedDaemonProto = nil
    }

    /// Наш релизный номер (из бандла; dev-сборка без plist — из кода).
    var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? appReleaseVersion
    }

    /// Установленный демон устарел? Сверяем с ПОРОГОМ minDaemonVersion, а не
    /// по любому расхождению: UI-only релиз (minDaemonVersion не меняли) НЕ
    /// требует переустановки рабочего демона. Демон приносит свою daemonVersion
    /// в status; ниже порога → «устарел». reportedVersion nil → берём кэш;
    /// пусто (старый демон без версии / снимка не было) → «устарел» (безопасно).
    func daemonNeedsUpdate(reportedVersion: String? = nil,
                           reportedProto: String? = nil) -> Bool {
        guard daemonInstalled() else { return false }
        return Self.daemonIsStale(version: reportedVersion ?? cachedDaemonVersion,
                                  proto: reportedProto ?? cachedDaemonProto)
    }

    /// Чистая проверка устаревания (без daemonInstalled — тестируется из-под
    /// LR-23, где демон объявлен мёртвым).
    static func daemonIsStale(version: String?, proto: String?) -> Bool {
        // LR-1 (ветка A): протокол важнее строки версии — предрелизные сборки
        // могут иметь равные версии при разном контракте. Неизвестный протокол
        // («0»/пусто — демона до v18) приговором не считает: решает версий-гейт.
        if let p = proto, p != "0", !p.isEmpty, p != appRouterProtocolVersion { return true }
        guard let version, !version.isEmpty else { return true }
        return daemonVersionOlderThan(version, than: minDaemonVersion)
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

    /// Гейт L-1 (ревью): новый GUI не должен слать v17-sync демону ниже
    /// minDaemonVersion — у того нет селектора sync:appsJSON:listsJSON:... и
    /// NSXPC разворачивает это в unrecognized selector, то есть падение
    /// демона (launchd restart, дёрганый туннель). Релиз с --daemon поднимает
    /// minDaemonVersion — с этого момента гейт и активен; unknown (снимка ещё
    /// не было, install-флоу) не блокируем вслепую.
    static func blocksV17Sync(daemonVersion reported: String?, proto: String? = nil) -> Bool {
        // чужой протокол опасен для sync независимо от версии (LR-1);
        // неизвестный («0») — как у демона до поля: решает версия
        if let proto, proto != "0", !proto.isEmpty, proto != appRouterProtocolVersion {
            return true
        }
        guard let reported else { return false }
        return daemonVersionOlderThan(reported, than: minDaemonVersion)
    }

    /// Низкоуровневые ошибки NSXPC («couldn't communicate (4099)», «Cannot
    /// find implementation» при несовпадении контрактов) — переводим в
    /// действие, а не в стек (LR-1)
    static func xpcFailureText(_ description: String) -> String {
        let d = description.lowercased()
        if d.contains("4099") || d.contains("cannot find implementation")
            || d.contains("couldn't communicate") {
            return String(format: NSLocalizedString("Демон несовместим с GUI или завис — «Обновить демон» (%1@)", comment: ""), description)
        }
        return String(format: NSLocalizedString("Демон недоступен: %1@", comment: ""), description)
    }

    /// LR-24: доказательство успешной переустановки — снимок демона,
    /// проходящего гейт. Ответ СТАРОГО демона таковым не считается: он отвечает
    /// так же охотно, и провал установки (codesign/карантин) выглядел бы
    /// успехом («демон установлен и запущен» при вечном баннере).
    static func installConfirmed(fresh state: DaemonState?) -> Bool {
        guard let state, !state.daemonVersion.isEmpty else { return false }
        return !daemonVersionOlderThan(state.daemonVersion, than: minDaemonVersion)
    }

    /// Синхронизировать серверы+приложения+списки и применить.
    func sync(servers: [ServerSpec], apps: [AppRule], lists: [AddressRule],
              mode: TunnelMode,
              completion: @escaping (Bool, String) -> Void) {
        // счётчики вместо payload: секретные ключи в журнал не пишутся
        traceSend("sync(servers=\(servers.count), apps=\(apps.count),"
                + " lists=\(lists.count), mode=\(mode.rawValue))")
        guard daemonInstalled() else {
            let m = NSLocalizedString("Демон не установлен. «Установить демон…»", comment: "")
            traceNo("sync: \(m)")
            completion(false, m)
            return
        }
        if Self.blocksV17Sync(daemonVersion: cachedDaemonVersion, proto: cachedDaemonProto) {
            let m = NSLocalizedString("Установленный демон устарел для списка изменений — «Обновить демон» (синхронизация не отправлена)", comment: "")
            traceNo("sync: \(m)")
            completion(false, m)
            return
        }
        func enc<T: Encodable>(_ v: T) -> String {
            String(data: (try? JSONEncoder().encode(v)) ?? Data("[]".utf8),
                   encoding: .utf8) ?? "[]"
        }
        guardXPC(timeout: DaemonClient.applyBudget, fallback: (false, NSLocalizedString("демон не отвечает — «⟳ Обновить демон»", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                self?.cachedInstalled = nil
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.sync(enc(servers), appsJSON: enc(apps), listsJSON: enc(lists),
                        mode: mode.rawValue) { ok, msg in
                settle((ok, msg))
            } ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("sync ok=\(ok) \(msg)")
            completion(ok, msg)
        }
    }

    /// Подключить/отключить один сервер.
    func setServer(id: String, enabled: Bool, completion: @escaping (Bool, String) -> Void) {
        traceSend("setServer(\(id), \(enabled ? "on" : "off"))")
        guard daemonInstalled() else {
            traceNo("setServer(\(id)): демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        guardXPC(timeout: DaemonClient.applyBudget, fallback: (false, NSLocalizedString("демон не отвечает — «⟳ Обновить демон»", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.setServer(id, enabled: enabled) { ok, msg in settle((ok, msg)) }
                ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("setServer(\(id)) ok=\(ok) \(msg)")
            completion(ok, msg)
        }
    }

    /// «Подключать нужные серверы при старте системы» (Настройки) — демоном.
    func setAutoConnect(_ on: Bool, completion: @escaping (Bool, String) -> Void) {
        traceSend("setAutoConnect(\(on ? "on" : "off"))")
        guard daemonInstalled() else {
            traceNo("setAutoConnect: демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        guardXPC(fallback: (false, NSLocalizedString("демон не отвечает — «⟳ Обновить демон»", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.setAutoConnect(on) { ok, msg in settle((ok, msg)) }
                ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("setAutoConnect ok=\(ok) \(msg)")
            completion(ok, msg)
        }
    }

    /// v19 (LR-32): гейт «демон знает селекторы LR-32». В отличие от
    /// blocksV17Sync здесь строже: неизвестный proto («0»/nil) тоже блок —
    /// unrecognized selector роняет процесс демона (урок L-1), а «версия
    /// подходит» для до-протокольных демонов не доказательство. Эволюция
    /// протокола аддитивная (v20 добавил селектор, ничего не убрав), поэтому
    /// селекторы v19 есть у любого демона с proto ≥ 19.
    static func supportsV19(proto: String?) -> Bool { supports(proto: proto, from: 19) }

    /// v20 (P-13): селектор resetFakeIPCache есть у демона с proto ≥ 20.
    static func supportsV20(proto: String?) -> Bool { supports(proto: proto, from: 20) }

    /// v21: селектор setDNSIntercept (галочка «перехват системного DNS») есть
    /// у демона с proto ≥ 21.
    static func supportsV21(proto: String?) -> Bool { supports(proto: proto, from: 21) }

    /// Числовой гейт селектора: неизвестный/нечисловой proto — блок
    /// (урок L-1: не гадать).
    private static func supports(proto: String?, from minimum: Int) -> Bool {
        guard let p = proto, let n = Int(p) else { return false }
        return n >= minimum
    }

    /// G-14: два отказа выглядят по-разному: «старый демон» (протокол известен,
    /// ниже нужного) vs «протокол ещё неизвестен» (до первого снимка) — второе
    /// самолечится, как только ответ придёт, и пугать «обновить демон» там стыдно
    private static func protoRefusal(proto: String?) -> String {
        (proto == nil || proto == "0")
            ? NSLocalizedString("демон ещё не ответил ни разу — чуть позже повторите (или «⟳ Обновить демон»)", comment: "")
            : NSLocalizedString("демон не знает эту команду — «⟳ Обновить демон»", comment: "")
    }

    /// «Подробные логи» (Настройки): включить/выключить трассировку демона.
    func setVerboseLogging(_ on: Bool, completion: @escaping (Bool, String) -> Void) {
        traceSend("setVerboseLogging(\(on ? "on" : "off"))")
        guard daemonInstalled() else {
            traceNo("setVerboseLogging: демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        guard Self.supportsV19(proto: cachedDaemonProto) else {
            let m = Self.protoRefusal(proto: cachedDaemonProto)
            if cachedDaemonProto == nil { status(from: "v19-gate") { _ in } }  // снимок подтянет proto
            traceNo("setVerboseLogging: \(m)")
            completion(false, m)
            return
        }
        guardXPC(fallback: (false, NSLocalizedString("демон не отвечает — «⟳ Обновить демон»", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.setVerboseLogging(on) { ok, msg in settle((ok, msg)) }
                ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("setVerboseLogging ok=\(ok) \(msg)")
            completion(ok, msg)
        }
    }

    /// «Сохранить диагностику» (окно Диагностика): обезвреженный архив на
    /// Рабочий стол. Долго (раунд зондов) — ждём до 120 с; кнопка на время
    /// ожидания глушится самим окном (повторный клик — только лишний раунд)
    func exportDiagnostics(completion: @escaping (Bool, String) -> Void) {
        traceSend("exportDiagnostics")
        guard daemonInstalled() else {
            traceNo("exportDiagnostics: демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        guard Self.supportsV19(proto: cachedDaemonProto) else {
            let m = Self.protoRefusal(proto: cachedDaemonProto)
            if cachedDaemonProto == nil { status(from: "v19-gate") { _ in } }
            traceNo("exportDiagnostics: \(m)")
            completion(false, m)
            return
        }
        guardXPC(timeout: 120, fallback: (false, NSLocalizedString("демон молчит 2 мин — архив не собран", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.exportDiagnostics { ok, msg in settle((ok, msg)) }
                ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("exportDiagnostics ok=\(ok)")
            completion(ok, msg)
        }
    }

    /// v21: галочка «Перехватывать системный DNS» (Настройки). Демон пишет
    /// гейт-файл, перезапускает ядро (конфиг меняется структурно) и поднимает
    /// или снимает pf-перехват. Ждём как resetFakeIPCache: рестарт ядра —
    /// секунды без туннеля, плюс очередь apply.
    func setDNSIntercept(_ on: Bool, completion: @escaping (Bool, String) -> Void) {
        traceSend("setDNSIntercept(\(on ? "on" : "off"))")
        guard daemonInstalled() else {
            traceNo("setDNSIntercept: демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        guard Self.supportsV21(proto: cachedDaemonProto) else {
            let m = Self.protoRefusal(proto: cachedDaemonProto)
            if cachedDaemonProto == nil { status(from: "v21-gate") { _ in } }  // снимок подтянет proto
            traceNo("setDNSIntercept: \(m)")
            completion(false, m)
            return
        }
        guardXPC(timeout: 45, fallback: (false, NSLocalizedString("демон не отвечает — «⟳ Обновить демон»", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.setDNSIntercept(on) { ok, msg in settle((ok, msg)) }
                ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("setDNSIntercept ok=\(ok) \(msg)")
            completion(ok, msg)
        }
    }

    /// v20 (P-13): «Сбросить fake-IP DNS-кэш» (окно Диагностика). Демон
    /// удаляет файл кэша ядра, при включённой защите перезапускает ядро с
    /// пустым стором и сбрасывает системный DNS-кэш macOS. Рестарт ядра —
    /// секунды без туннеля, поэтому ждём дольше дефолтных 4 с.
    func resetFakeIPCache(completion: @escaping (Bool, String) -> Void) {
        traceSend("resetFakeIPCache")
        guard daemonInstalled() else {
            traceNo("resetFakeIPCache: демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        guard Self.supportsV20(proto: cachedDaemonProto) else {
            let m = Self.protoRefusal(proto: cachedDaemonProto)
            if cachedDaemonProto == nil { status(from: "v20-gate") { _ in } }  // снимок подтянет proto
            traceNo("resetFakeIPCache: \(m)")
            completion(false, m)
            return
        }
        guardXPC(timeout: 45, fallback: (false, NSLocalizedString("демон не отвечает — «⟳ Обновить демон»", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.resetFakeIPCache { ok, msg in settle((ok, msg)) }
                ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("resetFakeIPCache ok=\(ok) \(msg)")
            completion(ok, msg)
        }
    }

    /// «Остальной трафик»: "direct" | id сервера. Хранится демоном; сервер↔сервер
    /// — hot, direct↔туннель — морг ядра (DNS-секция). Старый демон (v15) метод
    /// не знает — guardXPC отвалится по дедлайну с подсказкой «Обновить демон».
    func setGlobalTunnel(_ choice: String, completion: @escaping (Bool, String) -> Void) {
        traceSend("setGlobalTunnel(\(choice))")
        guard daemonInstalled() else {
            traceNo("setGlobalTunnel(\(choice)): демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        guardXPC(timeout: DaemonClient.applyBudget, fallback: (false, NSLocalizedString("демон не отвечает или устарел — «⟳ Обновить демон»", comment: ""))) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.dropConnection()
                settle((false, Self.xpcFailureText(error.localizedDescription)))
            } as? AWGAppRouterDaemon
            proxy?.setGlobalTunnel(choice) { ok, msg in settle((ok, msg)) }
                ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
        } completion: { [weak self] ok, msg in
            self?.traceGot("setGlobalTunnel(\(choice)) ok=\(ok) \(msg)")
            completion(ok, msg)
        }
    }

    /// Полное выключение ядра: сначала одноразовый admin-токен через osascript,
    /// потом команда демону. Диалог с паролем показывает система, не мы.
    func powerOff(completion: @escaping (Bool, String) -> Void) {
        traceSend("powerOff (запрашиваю admin-токен)")
        guard daemonInstalled() else {
            traceNo("powerOff: демон не установлен")
            completion(false, NSLocalizedString("Демон не установлен", comment: ""))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // osascript создаёт токен от root — это и есть парольные ворота
            let appleScript = NSAppleScript(source:
                "do shell script \"umask 077; touch /etc/awgapprouter/off-ack\" with administrator privileges")
            var errDict: NSDictionary?
            appleScript?.executeAndReturnError(&errDict)
            // U-3 (аудит 05.12): ключа NSErrorCode в словаре NSAppleScript нет
            // (верные NSAppleScriptError* — см. :531 этого же файла) — ветка
            // «отменено» была мертва, отмена диалога выглядела отказом демона
            if let err = errDict, (err["NSAppleScriptErrorNumber"] as? Int) == -128 {
                self.traceNo("powerOff: отменено (admin-токен не выдан)")
                DispatchQueue.main.async { completion(false, NSLocalizedString("отменено", comment: "")) }
                return
            }
            self.guardXPC(timeout: DaemonClient.applyBudget, fallback: (false, NSLocalizedString("демон не отвечает — «⟳ Обновить демон» перезапустит его", comment: ""))) { settle in
                let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] error in
                    self?.dropConnection()
                    settle((false, Self.xpcFailureText(error.localizedDescription)))
                } as? AWGAppRouterDaemon
                proxy?.powerOff { ok, msg in settle((ok, msg)) }
                    ?? settle((false, NSLocalizedString("демон недоступен", comment: "")))
            } completion: { [weak self] ok, msg in
                self?.traceGot("powerOff ok=\(ok) \(msg)")
                completion(ok, msg)
            }
        }
    }

    /// live-инструмент 02.12: pull'ы плодились быстрее, чем лог умел сказать КТО
    /// их дёрнул (heartbeat/tray/settle — три кандидата на один «status»).
    /// Источник теперь часть трассы: «xpc → status[heartbeat]».
    public func status(from: String = "ад-хок",
                       completion: @escaping (DaemonState?) -> Void) {
        traceSend("status[\(from)]")
        guard daemonInstalled() else {
            traceNo("status[\(from)]: демон не установлен")
            completion(nil)
            return
        }
        // зависший демон: reply не придёт, errorHandler не дёрнется — 4 с и offline
        guardXPC(fallback: nil as DaemonState?) { settle in
            let proxy = self.connect().remoteObjectProxyWithErrorHandler { [weak self] _ in
                self?.dropConnection()   // перезапуск демона — переподключимся на следующем тике
                settle(nil)
            } as? AWGAppRouterDaemon
            proxy?.status { json in
                // U-2 (аудит 05.12): неавторизованный демон отвечает "{}",
                // толерантный декод видел в нём «валидный снимок пустого
                // running-демона» и зеркалил globalChoice на direct.
                // Минимальная подпись живого снимка — непустой bootID
                var s = try? JSONDecoder().decode(DaemonState.self, from: Data(json.utf8))
                if s?.looksLikeRealSnapshot != true { s = nil }
                settle(s)
            } ?? settle(nil)
        } completion: { [weak self] (s: DaemonState?) in
            if let s {
                self?.traceGot("status gen=\(s.generation) mode=\(s.mode.rawValue)"
                             + " choice=\(s.globalChoice) actual=\(s.globalActual)")
            } else {
                self?.traceNo("status: снимок не получен (демон offline/таймаут)")
            }
            if let v = s?.daemonVersion, !v.isEmpty { self?.cachedDaemonVersion = v }
            if let p = s?.proto, p != "0" { self?.cachedDaemonProto = p }
            completion(s)
        }
    }

    /// Установка/обновление демона: один admin-промпт, дальше скрипт делает всё.
    /// Скрипт НЕ исполняется из бандла напрямую и НЕ из пользовательского каталога:
    /// свежескачанный бандл в карантине/Translocation — exec внутреннего блокируется,
    /// а файл в пользовательском TMPDIR — это root-RCE-окно для same-user малвари
    /// (F-2 ревью 28.11). Вместо этого: привилегированный шаг САМ проверяет бандл
    /// (codesign --strict) и копирует скрипт в /var/root (root-owned 0700) —
    /// root исполняет только root-принадлежащий файл.
    /// knownVersion — только что декодированный снимок вызывающего (наш кэш
    /// может быть на поколение старее после обновления демона).
    func installDaemon(force: Bool = false, knownVersion: String? = nil,
                       completion: @escaping (Bool, String) -> Void) {
        if daemonInstalled() && !force &&
            !daemonNeedsUpdate(reportedVersion: knownVersion ?? cachedDaemonVersion) {
            cachedInstalled = true
            completion(true, NSLocalizedString("демон уже установлен", comment: ""))
            return
        }
        let resDir = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).path
        let script = (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
            .appendingPathComponent("install-privileged.sh").path
        guard FileManager.default.fileExists(atPath: script) else {
            DispatchQueue.main.async { completion(false, NSLocalizedString("скрипт установки не найден в пакете", comment: "")) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // shell-quoting путей; весь cmd затем проходит asq (AppleScript-слой,
            // N-1): без него путь с апострофом = невалидный escape и установка
            // не компилируется никогда
            let appQuoted = AppleScriptCmd.shq(Bundle.main.bundlePath)
            let resQuoted = AppleScriptCmd.shq(resDir)
            let stage = "/var/root/awgapprouter-install-\(UUID().uuidString).sh"
            // 1) строгая проверка бандла (resource seal ловит подмену скрипта);
            // 2) root копирует скрипт себе в /var/root (0700 root — пользователь
            //    переписать не сможет); 3) исполняется только root-копия.
            let cmd = "codesign --verify --strict \(appQuoted) || exit 1; "
                + "install -m 0700 \(resQuoted)/install-privileged.sh \(stage) || exit 1; "
                + "AWG_RES=\(resQuoted) sh \(stage) 2>&1; rc=$?; rm -f \(stage); exit $rc"
            let appleScript = NSAppleScript(source: AppleScriptCmd.shellScriptSource(cmd))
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
            // ВАЖНО (ручной тест 30.11, ложное «не удалось» при живом демоне):
            // КАЖДУЮ итерацию рвём кэшированное соединение ЯВНО: probe получает
            // свежее и честно биндится к новому демону за 1-2 итерации.
            // R2-17 (прогон №2): цикл уехал на global(qos:.userInitiated),
            // «main занят» из комментария больше не аргумент — явный drop
            // остался только потому, что он и был причиной фикса, а не потому,
            // что мы на main
            var alive = false
            var fresh: DaemonState?
            for _ in 0..<10 {
                self.dropConnection()
                self.cachedInstalled = nil
                self.probe()
                if self.cachedInstalled == true {
                    // probe подтверждает лишь «соккет отвечает» — берём снимок;
                    // подтверждает установку только демона, проходящего гейт
                    // (LR-24: ответ старого демона — не успех)
                    fresh = self.statusSync()
                    if Self.installConfirmed(fresh: fresh) { alive = true; break }
                }
                Thread.sleep(forTimeInterval: 1.0)
            }
            DispatchQueue.main.async {
                self.cachedInstalled = alive
                if let s = fresh {
                    // кэш версии обновляем ВСЕГДА, баннер «устарел» пересчитается
                    // по честным данным — иначе он врал ещё минуту после установки
                    if !s.daemonVersion.isEmpty { self.cachedDaemonVersion = s.daemonVersion }
                    if s.proto != "0" { self.cachedDaemonProto = s.proto }
                    self.onState?(s)
                }
                completion(alive, alive ? NSLocalizedString("демон установлен и запущен", comment: "")
                    : (fresh.map { String(format: NSLocalizedString("демон не обновился: отвечает версия %1@ (нужна ≥ %2@) — права root не хватило?", comment: ""),
                                     $0.daemonVersion, minDaemonVersion) }
                       ?? errMsg ?? NSLocalizedString("демон не отвечает после установки", comment: "")))
            }
        }
    }
}
