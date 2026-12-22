import Foundation
import AWGAppRouterKit

/// Супервизор ядра v13. Ядро ЖИВЁТ ВСЕГДА (кроме явного off с паролем).
///
/// Матрица применения (главное отличие от v12 — тумблы без рестарта):
///   • вкл/выкл сервера, выбор сервера приложением → clash PUT selector'ов,
///     ядро НЕ перезапускается, первый сервер НЕ переподключается;
///   • добавить/убрать сервер или приложение, смена IP/конфа → структурное
///     изменение конфига → рестарт ядра (неизбежно: состав endpoints);
///   • ядро рестартует → desired-выбор записан в default конфигa и
///     дополнительно перекалывается PUT'ом как только controllers поднимутся;
///   • tun мёртв (любой режим) → quick-блок WAN + рестарт box, автоснятие.
///
/// Состояние: единое хранилище снимков DaemonState — каждый тик сравниваем
/// fingerprint и при отличии пушим всем GUI (onPublish → DaemonXPC).
final class Supervisor {
    static let shared = Supervisor()

    /// LR-28 (TSan-прогон 02.12, spike/out/tsan-20261202-065649): этот лок НЕ
    /// был защитой от гонок — applyQ его никогда не брала, а имена
    /// *Locked означали «сериализовано очередью applyQ». Дисциплина теперь:
    /// String/Dictionary-поля, читаемые с чужих очередей (publish-пути
    /// computeState идёт с eventQ, глобальной и XPC), — за leaf-локами
    /// (clashLock/lastErrorLock/usedLock/desiredLock/connLock/startLock);
    /// слово-скаляры (mode/sealed/swapsPending) — принятый остаток: на arm64
    /// выровненные load/store атомарны, torn-чтение физически невозможно,
    /// TSan-рапорта на них не было. Ничего из leaf-локов не вкладывается.
    /// В ту же иерархию входит lk у RestartGovernor (Kit): leaf, main→governor
    /// разрешён (restartIfThrottled), обратно — нет (ревью C-9). sync-hop
    /// resetQueue→applyQ — единственный в кодовой базе, помечен на месте (C-6).
    private let lock = NSLock()
    private var box: Process?
    /// pid ядра, о котором известно: свой spawn или подобранный на boot осиротевший.
    /// Тик супервизора НЕ должен спавнить pgrep каждый секунд: pgrep может
    /// стоять в ядре намертво, пока другие процессы виснут в pf — так тик и
    /// встал 28.11 в 00:29 (waitUntilExit без дедлайна) и демон «залип».
    /// Живость проверяем дешёвым kill(pid, 0).
    private var trackedBoxPid: Int = 0
    /// LR-41: отметка планового снятия box супервизором (terminate,
    /// эскалация killOrphans, снятие stale): pid → когда решили снять.
    /// terminationHandler потребляет отметку и пишет «снят при рестарте»
    /// вместо криминального «завершился» (см. BoxExit в Kit). На каждом
    /// НОВОМ запуске box отметка этого pid вычищается (launchBoxLocked) —
    /// это защита от pid-reuse важнее TTL (G-4/G-11 ревью партии 1:
    /// хендлеры застрявших box приезжают минутами — боевой лог 18:26;
    /// короткий TTL красил бы плановое снятие авалией).
    private var plannedKills = [Int: Date]()
    private static let plannedKillTTL: TimeInterval = 300
    /// leaf-lock: внутри него основной `lock` брать нельзя
    private let pidLock = NSLock()
    private(set) var mode: TunnelMode = .running
    private(set) var sealed = false
    /// G-7 (ревью LR-27): пишут boot/applyQ, читают eventQ (tick, drain) и
    /// XPC — String не атомен (WS-поток, бывший четвёртым читателем, удалён
    /// в bc54a5b — лок остаётся: читателей всё ещё трое). Маленький
    /// leaf-lock, с основным `lock` не вкладывается (addrLock нигде не
    /// берётся под lock)
    private let addrLock = NSLock()
    private var expectedAddrStorage: String?
    private var expectedAddr: String? {
        get { addrLock.lock(); defer { addrLock.unlock() }; return expectedAddrStorage }
        set { addrLock.lock(); expectedAddrStorage = newValue; addrLock.unlock() }
    }
    private let emergencyLock = NSLock()   // leaf: пишет regenerateConfig (applyQ), читают тик/откат unseal (eventQ) — String? без лока = torn read на ребре seal
    private var emergencyRulesStorage: String?
    private var emergencyRules: String? {
        get { emergencyLock.lock(); defer { emergencyLock.unlock() }; return emergencyRulesStorage }
        set { emergencyLock.lock(); emergencyRulesStorage = newValue; emergencyLock.unlock() }
    }
    /// каждое изменение lastError поднимает версию — обёртка applyIntentLocked
    /// по ней отличает ошибку, написанную В ЭТОМ ЖЕ apply, от залипшего хвоста
    /// (F-22: сравнение текстов ломалось на повторных идентичных отказах).
    /// G-19/TSan 02.12: String писался с applyQ/eventQ (в т.ч. termination-
    /// handler) и читался publish-путями без лока — torn read = двойной free.
    /// lastErrorLock — leaf; счётчик пишется в том же лока, семантика didSet
    /// сохранена (bump только при фактической смене текста)
    private let lastErrorLock = NSLock()
    private var lastErrorStorage = ""
    private var lastErrorBumpsStorage = 0
    private var lastError: String {
        get { lastErrorLock.lock(); defer { lastErrorLock.unlock() }; return lastErrorStorage }
        set {
            lastErrorLock.lock()
            if newValue != lastErrorStorage { lastErrorBumpsStorage += 1 }
            lastErrorStorage = newValue
            lastErrorLock.unlock()
        }
    }
    private var lastErrorBumps: Int {
        lastErrorLock.lock(); defer { lastErrorLock.unlock() }
        return lastErrorBumpsStorage
    }
    /// атомарное read→transform→write под lastErrorLock: RMW через геттер/сеттер
    /// терял чужую запись между чтением и записью (termination-handler пишет
    /// «box exited» с eventQ параллельно apply). bump — только при фактической
    /// смене (семантика прежнего didSet). Возвращает, изменилось ли
    private func transformLastError(_ f: (String) -> String) -> Bool {
        lastErrorLock.lock(); defer { lastErrorLock.unlock() }
        let cleared = f(lastErrorStorage)
        guard cleared != lastErrorStorage else { return false }
        lastErrorBumpsStorage += 1
        lastErrorStorage = cleared
        return true
    }
    /// P-14/P-15 (21.12): сообщение связности перестало быть правдой — снять
    /// и опубликовать снимок (иначе Диагностика, шапка окна и трей вечно
    /// показывают «перезапускаю» при живом туннеле). Только eventQ: решения
    /// сторожей и off-ветка тика; transformLastError — атомарный RMW.
    private func clearConnectivityNotice(_ f: (String) -> String, _ why: String) {
        guard transformLastError(f) else { return }
        NSLog("awgapprouterd: сообщение связности снято (%@)", why)
        publishIfChanged()
    }
    private var usedIPs: [String: String] = [:]   // usedLock
    private var usedLock = NSLock()               // leaf: applyQ/regenerate пишет, computeState читает
    private var dnsCheckTime = Date.distantPast   // только eventQ (tick→recheck), lock не нужен
    /// LR-27 шаг 5: bounce-watchdog'и были «N тиков цикла 1 Гц» — с адаптивным
    /// интервалом счётчики тиков теряют смысл (3 тика ≠ 3 секунды). Стало два
    /// one-shot будильника на eventQ с отменой поколением (gen bump = cancel;
    /// fire сверяет gen). Поля — ТОЛЬКО с eventQ (tick и сами будильники),
    /// lock не нужен; арминг однократен (armed), иначе каждый 5-с тик
    /// отодвигал бы pending-будильник и тот не сработал бы никогда..
    private var mismatchArmed = false
    private var mismatchGen = 0
    private var rejectArmed = false
    private var rejectGen = 0
    private var lastTunUp = false        // ребра tun up/down для pf state flush (только eventQ)
    // P-14: отпечаток основной сети машины (интерфейс/адрес), в которой
    // запущено ядро; смена → рестарт ядра. Только eventQ.
    private var networkFP = ""
    private var lastNetworkCheck = Date.distantPast
    private var lastNetworkWake = Date.distantPast
    /// P-14: зонд связности ядра — решение только на eventQ (сам зонд едет
    /// на probeQ, чтобы тик не стоял на сетевых таймаутах)
    private var connWatch = ConnectivityWatch()
    private var nextConnProbe = Date.distantPast
    private var probeInFlight = false
    /// P-17 (21.12): «сеть пропала и вернулась» — сравнение отпечатков такого
    /// не видит (маршрут может вернуться тем же), а сокеты ядра остаются на
    /// мёртвой сети. Только eventQ.
    private var netReturn = NetworkReturnWatch()
    /// P-17: когда исполнялся последний ПОЛНЫЙ тик. Лёгкий тик под пробу не
    /// должен заморить тяжёлые гейты (pf/route/lsof/DNS-киперы). Только eventQ.
    private var lastFullTick = Date.distantPast
    /// P-15 (21.12): дедуп строки вердикта пробы — печатаем при смене причины
    /// и не чаще раза в 5 минут, пока она держится (проба ходит раз в 8–30 с).
    /// Только eventQ, как и сами решения сторожей.
    private var lastProbeDiag = ""
    private var lastProbeDiagAt = Date.distantPast
    /// P-15 (21.12): когда проба ушла в полёт — сторож зависшей пробы (см.
    /// checkCoreConnectivity). Только eventQ.
    private var probeStartedAt = Date.distantPast
    /// F-6 (ревью 23.12): счётчик отправок пробы. После watchdog-сброса
    /// опоздавший результат прежней пробы того же поколения ядра применялся
    /// ВТОРЫМ проходом (двойное кормление connWatch/endpointWatch и запись
    /// более старого среза в endpointHealth). Применяем только последний.
    private var probeDispatchSeq = 0
    /// P-15 (21.12): раз в 10 минут печатаем «всё живо», чтобы тишина в логе
    /// читалась как здоровье, а не как отсутствие проб.
    private var lastQuietDiagAt = Date.distantPast
    /// R-2 (ревью PR #1): эпоха ядра для проб — растёт и при старте, и при
    /// снятии ядра (boxGen растёт только на старте: им сверяются отчёты о
    /// выходе предшественника). Результат пробы, начатой до смены ядра,
    /// относится к прежнему поколению и отбрасывается. Под основным lock.
    private var probeEpoch = 0
    private let probeQ = DispatchQueue(label: "awgapprouter.probe", qos: .utility)
    /// P-15: туннель жив при живом ядре? Решение — на eventQ, проба едет на
    /// probeQ вместе с зондом связности.
    private var endpointWatch = EndpointWatch()
    /// P-15: тег urltest-группы → жив ли её эндпоинт по последней пробе.
    /// Пишет applyConnectivity (eventQ), сбрасывают старт/стоп ядра (Q-5),
    /// читает computeState — под endpointLock. R-2: результат пробы, начатой
    /// до смены ядра, отбрасывается (см. probeEpoch).
    private var endpointHealth: [String: Bool] = [:]
    private let endpointLock = NSLock()
    /// v21 детектор fake-IP роутера (фича 1): вердикт последней пробы.
    /// Пишет продолжение пробы на eventQ, читает computeState — под
    /// routerProbeLock (leaf). Задержку повтора и «проба в полёте» трогает
    /// только eventQ (как connWatch), поэтому без лока.
    private var routerFakeIPHitStorage = false
    private var routerFakeIPDetailStorage = ""
    private let routerProbeLock = NSLock()   // leaf: пишет eventQ, читает publish
    private var routerProbeBusy = false      // только eventQ
    private var nextRouterProbe = Date.distantPast   // только eventQ
    /// период зонда: смена лжи роутера — событие редкое, 10 мин достаточно
    static let routerProbeInterval: TimeInterval = 600
    /// домены пробы: публичные, стабильные A-записи, живут на любом рынке
    static let routerProbeHosts = ["github.com", "cloudflare.com"]
    /// «честные» резолверы probes: IP-литералы (не имена!) — fake-IP роутер
    /// не может подменить то, что не резолвит; имена же (dns.google) сами
    /// прошли бы через лгуна
    static let routerHonestResolvers = ["8.8.8.8", "1.1.1.1"]
    /// V21-05 (ревью 11.12): своя сериальная очередь — худший случай детектора
    /// (4 резолвера × 3 с таймаут + два getaddrinfo) не должен затыкать
    /// коннективити-зонды P-14/15/16 на probeQ
    private let routerProbeQ = DispatchQueue(label: "awgapprouter.routerprobe", qos: .utility)
    /// P-14: предшественник снят нечисто — стор fake-IP сбросить перед стартом.
    /// Пишут terminationHandler и terminateBox, читает launchBoxLocked — под
    /// основным lock (как sealed).
    private var storeDirty: BoxExit.Kind?
    /// P-14: поколение ядра — счётчик запусков. Хендлер предшественника может
    /// приехать с опозданием (боевой лог 03.12 18:26: ~21 мс после нового
    /// запуска; D-state — минутами): его отчёт о выходе уже не наш — стор
    /// fake-IP пачкать нельзя. Пишет launchBoxLocked (под основным lock),
    /// читают terminateBox/noteBoxStop.
    private var boxGen = 0
    /// P-16: принудительный рестарт ядра идёт прямо сейчас (applyQ). Сторож
    /// тика в это окно ядро не поднимает: иначе он успевает стартовать своё
    /// ядро между terminateBox() и startBoxIfDead(), apply снимает уже его,
    /// а свежее ядро не выходит по SIGTERM — двойной старт, SIGKILL и сброс
    /// стора fake-IP (живой лог 11.12 11:29:28). Под lock.
    private var applyRestartInFlight = false
    private var connCounts: [String: (direct: Int, tun: Int)] = [:]  // tag → сокеты; connLock
    /// P-18: троттл диагностики счётчика (не чаще раза в 60 с). Пишет
    /// refreshConnCounts с очередей publish-путей — под connLock, как и сам
    /// connCounts.
    private var lastConnDiagAt = Date.distantPast
    private var lastConnCheck = Date.distantPast   // connLock: refresh дерётся из publish-путей (computeState) с eventQ/глобальной/XPC
    private var connLock = NSLock()     // leaf: lsof выполняется ВНЕ лока, закрывается только сверка троттла и итог
    private var lastAddrRefresh = Date.distantPast
    private var startLock = NSLock()    // leaf: lastStart пишут spawn/restart с eventQ (под lock — но readers без), читают boot-гейты publish-путей
    private var lastStartStorage = Date.distantPast
    private var lastStart: Date {
        get { startLock.lock(); defer { startLock.unlock() }; return lastStartStorage }
        set { startLock.lock(); lastStartStorage = newValue; startLock.unlock() }
    }

    // clash состояние — все четыре поля за clashLock (leaf): писатели applyQ
    // (hot-путь, scheduleSelections) и eventQ (тик, вотчдоги), читатели —
    // publish-пути computeState с трёх очередей (TSan 02.12: clashNow —
    // Dictionary, torn = память на свободных узлах). clashRequest (HTTP по
    // петле) выполняется ВНЕ лока
    private let clashLock = NSLock()
    /// LR-49: кэш проверки «LISTEN порта держит наш box» (≤1 с). Скан fd-ов
    /// через libproc дорог при сотнях соединений — а connect уже установлен
    /// на конкретный pcb, так что 1-секундной давности достаточно для гейта.
    /// G-1 (ревью партии 1): любое снятие box обнуляет кэш через
    /// markPlannedKill — иначе ≤1 с после смерти вешал бы зелёный true на
    /// мёртвый pid, а connect тем временем уже сидел на чужом pcb.
    private let clashGateLock = NSLock()
    private var clashGateCache = (pid: 0, port: UInt16(0), until: Date.distantPast)
    private var clashNowStorage: [String: String] = [:]  // tag -> now ("" = ещё не live)
    private var clashOKStorage = false                     // /proxies отвечал на свежем снимке
    private var clashCacheTimeStorage = Date.distantPast
    private var clashUrgentUntilStorage = Date.distantPast
    /// поколение fetch (ревью C-2): инкремент под тем же захватом, что
    /// троттл-метка; завершившийся ответ пишет в кэш, только если он последний
    private var clashFetchGen = 0
    /// атомарная пара для снимка: actual валиден только если API отвечал
    private func clashSnapshot() -> (ok: Bool, now: [String: String]) {
        clashLock.lock(); defer { clashLock.unlock() }
        return (clashOKStorage, clashNowStorage)
    }
    private func clashNowRead(_ tag: String) -> String? {
        clashLock.lock(); defer { clashLock.unlock() }
        return clashNowStorage[tag]
    }
    private func clashNowWrite(_ tag: String, _ value: String) {
        clashLock.lock(); clashNowStorage[tag] = value; clashLock.unlock()
    }
    private var clashOKLive: Bool {
        clashLock.lock(); defer { clashLock.unlock() }
        return clashOKStorage
    }

    // применение
    private var appliedStruct = ""   // структурный хеш рабочего конфига; только applyQ (boot — до оживления очередей)
    /// Правда о ядре: ТЕЛА role-*, которые живое ядро реально несет. Перепекается
    /// на рестарте, на hot-пути дотягивается УСПЕШНЫМИ свапами (F-6-review:
    /// хранить «полный конфиг ядра» было бы ложью — default'ы селекторов
    /// hot-путём не доезжают; nil = не знаем — планировщик честно отправит
    /// на структурный рестарт, а не на недо-свап).
    private var appliedRoles: [String: DNSRoleSwapOp]?   // только applyQ (см. appliedStruct)
    /// Несделанный свап (частичный отказ API): фоновым тикам селекторов ходить
    /// нельзя — они не знают про план и перетыкнули бы трафик вперёд DNS
    /// (F-1-review). Снимается полным успешным применением или рестартом.
    /// word-scalar (Bool), writers/readers через applyQ/eventQ — принятый остаток
    private var swapsPending = false
    private var hotRetryScheduled = false
    private let governor = RestartGovernor(coalesce: 2)   // коалесинг составов,
    // backoff bounce tun и watchdog «box мёртв» — все паузы в одном месте
    private var desired: [String: String] = [:]   // selector tag -> target; desiredLock (leaf): пишет applyQ, читает computeState с трёх очередей + applySelections
    private let desiredLock = NSLock()
    private func desiredSnapshot() -> [String: String] {
        desiredLock.lock(); defer { desiredLock.unlock() }
        return desired
    }
    private let applyQ = DispatchQueue(label: "awgapprouter.apply")
    /// LR-27: сериализующая очередь супервизорного тика. События (PF_ROUTE,
    /// смерть ядра) и 1-Гц heartbeat въезжают в машину состояний по одному
    /// рельсу: тик никогда не исполняется параллельно самому себе, а GCD
    /// очередь, как и applyQ, сливает autorelease-пул после каждого блока
    /// (U-4). applyQ остаётся отдельной — её блоки могут ждать lock, тик не может.
    private let eventQ = DispatchQueue(label: "awgapprouter.event", qos: .utility)
    private var routeFD: Int32 = -1
    /// якорь удержания dispatch source (readers нет — сам источник жив, пока
    /// держим; cancel не предусматривается: монитор живёт весь процесс).
    /// routeFD — int32-скаляр: ложное чтение «−1» одним тиком безвредно
    private var routeSource: DispatchSourceRead?
    // LR-27 шаг4 (WS-подписка clash_api /proxies) УДАЛЁН 02.12: live-сессия +
    // исходники vendored-ядра (vendor/amnezia-box v1.260910.0, build-info
    // бинарника == vendor) доказали: /proxies в sing-box-слое — REST-only
    // (experimental/clashapi/proxies.go, ноль websocket в роутере). Клиент
    // жил в git-истории (201d631..ed75983) — восстановление оттуда, если
    // апстрим когда-то добавит WS. Свежесть списка: tickNow после команд +
    // healthy-heartbeat 30 с.
    /// debug-гейт живых векторов парсера (файл etcDir/route-debug): дампы первых
    /// сообщений в root-only файл — снять настоящие NEWADDR/DELADDR при первом
    /// bounce (живёт только на eventQ — там же, где drainRouteSocket)
    private var routeDump: DebugDump?
    // «залипшие» direct-сокеты приложений: pf tuple-kill по событию
    private let resetQueue = DispatchQueue(label: "awgapprouter.socket-reset")
    private var resetInFlight = false
    private var lastResetAt = Date.distantPast

    // publish
    private var generation = 0
    /// G-6 (ревью LR-27): публикация приезжает с eventQ (тик, вотчдоги),
    /// global (scheduleSelections) и XPC (status pull) — lastFP/lastState
    /// непотомные String (COW), гонка = torn read. publishLock сериализует
    /// сравнение-и-запись; onPublish — вне критической секции (ре-энтра в
    /// Supervisor из XPC-колбэка не должен нигде ждать publishLock)
    private let publishLock = NSLock()
    private var lastFP = ""
    /// идентичность этого экземпляра демона: GUI сбрасывает доверие к
    /// generation при её смене (иначе снимки после «⟳» отвергаются вечно)
    let bootID = "\(getpid())-\(Int(NSDate().timeIntervalSince1970))"
    private var lastStateStorage = DaemonState.empty
    var lastState: DaemonState {
        publishLock.lock(); defer { publishLock.unlock() }
        return lastStateStorage
    }
    var onPublish: ((DaemonState) -> Void)?
    /// «подключать нужные серверы при старте» (Настройки) — файл-флаг на диске
    private(set) var autoConnectOn = false
    /// «остальной трафик»: "direct" | id сервера (файл Paths.globalChoice).
    /// Хозяин — демон: выбор переживает переустановку GUI. Удалённый сервер
    /// сохраняется как выбор (sel-global → block, «молчит WAN»).
    /// ревью C-1 (02.12): applyGlobalChoice пишет с глобальной очереди XPC,
    /// читают computeState (три очереди) и regenerateConfig — тот же класс
    /// torn-String, что lastError; choiceLock — leaf, RMW-with-файлом не
    /// атомарен (pre-existing перекос двух setGlobalTunnel, без torn)
    private let choiceLock = NSLock()
    private var globalChoiceStorage = "direct"
    var globalChoice: String { choiceLock.withLock { globalChoiceStorage } }
    private func setGlobalChoice(_ v: String) {
        choiceLock.lock(); globalChoiceStorage = v; choiceLock.unlock()
    }

    // MARK: - запуск демона (launchd RunAtLoad)

    func boot() {
        // P-0 (прогон №11): усыновить и снять host-route резолверов, оставшиеся
        // от прошлой жизни демона (crash/SIGTERM/stop launchd не дают процессу
        // убраться самому). ДО подъёма своего tun и до любого seal.
        ResolverRouteKeeper.adoptAndClear()
        // P-12 (DNS-перехват): снять pf-правила перехвата, оставшиеся от прошлой
        // жизни демона (crash/SIGTERM/stop launchd не дают процессу убраться
        // самому), и привести в порядок кэш fakeip-стора (битый файл роняет
        // старт ядра, права 0644 выдают историю доменов).
        DNSRedirectKeeper.adoptAndClear()
        FakeIPCache.prepare(allowDelete: true)
        // LR-40 слой 2 (G-3/G-4 ревью 02.12): daemon/box-логи — вечный append.
        // Здоровый прогон на warning/✗ почти молчит, а crash-loop launchd
        // крутит демона часто — старт и есть главный колпак (+часовой guard
        // в tick и трим перед стартом box); firstBoot — ещё и вытирание
        // наследия debug-эры (R2-2: box.log 59 МиБ доменов на живой машине)
        scheduleHygiene(force: true, firstBoot: true)
        migrateLegacyFiles()
        // F-9/N-3 (ревью): счищаем осиротевшие временные файлы — и валидационные
        // .check-*, и скрытые temp атомарной записи. R2-5 (прогон №2): прежнее
        // обещание «в обоих секрет» было шире кода — .servers.json.* (приватные
        // ключи!) и .api.secret.* не убирались никогда. Foundation пишет temp как
        // «.<имя>.<random>» в том же каталоге: метим ТОЛЬКО имена с ведущей точкой
        // (боевые файлы не трогаем ни при каких масках). R3-4 (прогон №3):
        // «.global-choice» выкинут — боевое имя global_choice, точки нет,
        // запись была мертва
        // D-4 (аудит 05.12): критерий мусора — Kit.TempSweep (живой урок
        // Г-12: temp Foundation = «<файл>.sb-…» БЕЗ точки, точечные базы не
        // матчили ничего; тесты TempSweepTests фиксируют реальные имена)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: Paths.etcDir)) ?? []
        where TempSweep.isOrphan(name) {
            try? FileManager.default.removeItem(atPath: Paths.etcDir + "/" + name)
        }
        // R2-12 (прогон №2): нет/битый mode-файл — раньше ТИХО возвращало
        // .running, включая то, что выключали паролем администратора. Менять
        // дефолт нельзя (свежая установка законно живёт без файла), но молчать
        // демон не вправе — громкая строка в логе и в последующем описании
        if readModeFile() == nil {
            NSLog("awgapprouterd: !! mode-файл отсутствует/бит — считаем running "
                + "(если выключали «Выключить полностью» — выключите заново)")
        }
        lock.lock(); mode = readModeFile() ?? .running; lock.unlock()   // N-1: единый лок mode
        writeMode(mode)
        autoConnectOn = FileManager.default.fileExists(atPath: Paths.autoConnect)
        let gChoice = ((try? String(contentsOfFile: Paths.globalChoice, encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !gChoice.isEmpty { setGlobalChoice(gChoice) }
        if autoConnectOn && mode != .off {
            autoConnectApply("boot")
        }
        // подобрать осиротевшее ядро от прежнего демона (единственный pgrep
        // в горячем пути; bounded внутри) — ДО regenerateConfig: сирота крутит
        // конфиг, загруженный при своём старте, и врать про его роли нельзя
        // (F-4-review): доверяем срез на диске только если он байт-в-байт
        // совпадает со свежесгенерённым, иначе первое применение — рестарт
        trackedBoxPid = Self.pgrepBox().last.map(Int.init) ?? 0
        let orphanDiskConfig = trackedBoxPid != 0
            ? (try? String(contentsOfFile: Paths.configJSON, encoding: .utf8)) : nil
        do {
            let json = try regenerateConfig()
            appliedStruct = ConfigBuilder.structuralHash(of: json) ?? ""
            appliedRoles = ConfigBuilder.roleBodies(of: json)
            if trackedBoxPid != 0, orphanDiskConfig != json {
                NSLog("awgapprouterd: boot: сирота pid %@ с чужим конфигом в памяти —"
                      + " первое применение будет рестартом", "\(trackedBoxPid)")
                appliedStruct = ""
                appliedRoles = nil
            }
        } catch {
            lastError = "конфиг: \((error as NSError).localizedDescription)"
        }
        expectedAddr = Self.tunAddressFromConfig()
        emergencyRules = try? String(contentsOfFile: Paths.pfEmergency, encoding: .utf8)
        if mode != .off {
            NSLog("awgapprouterd: boot, режим %@ — старт ядра", mode.rawValue)
            startBoxIfDead()
            if appliedRoles == nil, trackedBoxPid != 0 {
                // сирота с чужими ролями в памяти: гонять селекторы по нему
                // нельзя (окно «трафик там, DNS старый», F-1 по boot-размеру) —
                // немедленно доводим честным структурным применением
                _ = applyQ.sync { applyIntentLocked("boot: сирота со старым конфигом") }
            } else {
                scheduleSelections(attempt: 0)
            }
        } else if runningBoxPid() != 0 {
            // NEW-C (ревью раунда 4): «Выключить» пережил bootout — осиротевшее
            // ядро крутит tun вопреки явному выключению. Убить.
            NSLog("awgapprouterd: boot в .off — осиротевшее ядро глушится")
            terminateBox()
        }
        // блок в ядре пережил рестарт демона (флаг в памяти новый, ruleset — старый):
        // если tun стоит — блок не нужен, снять немедленно
        if PFFirewall.isSealed() && (mode == .off || tunUp()) {
            PFFirewall.unseal()
            NSLog("awgapprouterd: boot — снятый orphan-блок pf убран")
        }
        publishNow()
        // LR-27 шаг 5: вместо потока-буди́льника 1 Гц — one-shot цепочка
        // (reschedule заводит первый будильник по таблице SupervisorSchedule).
        // ревью C-13: монитор первым — reschedule читает routeFD (<0 = cap 5 с),
        // порядок честный: монитор до первого взгляда на него
        startRouteMonitor()
        // R-3: снять остатки перехвата на буте не удалось — в .off тик приходит
        // раз в 300 с, поэтому повтор назначаем сразу (живая приёмка 17.5: без
        // этого правило прошлой жизни жило в pf до пяти минут). Именно в конце
        // бута: таймер на 5 с не должен сработать посреди синхронного хвоста
        // (terminateBox, unseal) и пересобрать ruleset из-под него.
        if DNSRedirectKeeper.staleRemovalPending {
            eventQ.async { [weak self] in self?.scheduleRemovalRetry() }
        }
        eventQ.async { [weak self] in self?.reschedule() }
    }

    /// старые одно-серверные файлы -> servers.json
    private func migrateLegacyFiles() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: Paths.serversJSON),
              let old = try? String(contentsOfFile: Paths.profileConf, encoding: .utf8),
              !old.isEmpty else { return }
        let oldMode = (try? String(contentsOfFile: Paths.modeFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "block"
        let spec = ServerSpec(id: "srv-1", name: "server-1", confText: old,
                              enabled: oldMode == "tunnel")
        try? writeServers([spec])
        NSLog("awgapprouterd: миграция profile.conf -> servers.json (enabled: \(spec.enabled))")
    }

    // MARK: - XPC-вызываемые операции (сериализованы на applyQ)

    func sync(serversJSON: String, appsJSON: String, listsJSON: String,
              newMode: TunnelMode) -> ApplyResult {
        // F-05 (ревью прогон №14): отвергнутые блоки не должны оставаться
        // только в NSLog — пометка летит в msg вызывающему (GUI печатает msg)
        var rejectedParts: [String] = []
        func noted(_ r: ApplyResult) -> ApplyResult {
            guard r.ok, !rejectedParts.isEmpty else { return r }
            return .ok(r.msg + " [" + rejectedParts.joined(separator: ", ")
                + " не обновлены: битый JSON]")
        }
        // D-2 (аудит 05.12): apps — только реально декодившийся [AppRule],
        // та же L-2-дисциплина, что у списков ниже: раньше битый JSON из GUI
        // необратимо стирал рабочий apps.json, loadApps() молча давал [],
        // весь app-трафик уходил в catch-all, а вызывающий получал ok
        // N-3 (ревью прогон №14): ВСЕ диск-записи и решение по токену — в
        // одном applyQ-блоке: прежний порядок «сначала записи, гейт в
        // очереди» оставлял изменённый диск при ok=false (тот же класс D-5:
        // «вернул fail, но уже лежит на диске»)
        func writePayload() {
        if appsJSON.data(using: .utf8).flatMap({ try? JSONDecoder().decode([AppRule].self, from: $0) }) != nil {
            try? appsJSON.write(toFile: Paths.appsJSON, atomically: true, encoding: .utf8)
        } else {
            rejectedParts.append("приложения")
            NSLog("awgapprouterd: apps.json НЕ переписан: прислан невалидный JSON "
                  + "(apply пойдёт со СТАРЫМИ приложениями)")
        }
        // списки (v17): пишем только то, что реально декодилось списком
        // AddressRule — битый JSON из GUI не должен стирать рабочий lists.json
        if listsJSON.data(using: .utf8).flatMap({ try? JSONDecoder().decode([AddressRule].self, from: $0) }) != nil {
            try? listsJSON.write(toFile: Paths.listsJSON, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: Paths.listsJSON)
        } else {
            // L-2 (ревью): молчаливый пропуск — честный след в логе: apply
            // пройдёт со СТАРЫМИ списками, вызывающий должен иметь чем
            // догадаться, почему снимок не изменился
            rejectedParts.append("списки")
            NSLog("awgapprouterd: lists.json НЕ переписан: прислан невалидный JSON "
                  + "(apply пойдёт со старыми списками)")
        }
        if let data = serversJSON.data(using: .utf8),
           let servers = try? JSONDecoder().decode([ServerSpec].self, from: data) {
            try? writeServers(servers)
            if newMode != .off { clearAutoConnectIfImprisoned(servers) }
        }
        }
        if newMode == .off {
            let r: ApplyResult = applyQ.sync {
                // F-02 (ревью прогон №14): гейт «off с running требует
                // admin-токен» ЖИВЁТ ЗДЕСЬ, в сериализации applyQ, а не на
                // XPC-потоке: mode пишется внутри очереди, и дослившийся
                // stale-read на глобальной очереди позволял authed-клиенту
                // снять защиту без пароля в окне между enqueue и исполнением.
                // N-2 (тот же прогон): токен потребляется ВСЕГДА при запросе
                // off, включая off→off — иначе честный пароль в уже
                // выключенном состоянии оставлял одноразовый off-ack на диске
                // до 60 с, и любой authed-клиент снимал protection replay'ем
                // (накопленное право, против которого писался F-5)
                let hadToken = consumeOffToken()
                guard mode == .off || hadToken else {
                    return .fail("выключение ядра требует подтверждения паролем администратора")
                }
                writePayload()
                let nApps = (appsJSON.data(using: .utf8).flatMap { try? JSONDecoder().decode([AppRule].self, from: $0) })?.count ?? 0
                NSLog("awgapprouterd: сохранено в .off: apps \(nApps), ядро не поднят")
                // D-7 (аудит 05.12): запись mode — ВНУТРИ applyQ, а не на
                // потоке вызова до очереди: два конкурентных sync с
                // противоположными режимами оставляли инверсию mode-файл vs
                // состояние ядра; плюс B-2-гейт читает mode из той же
                // сериализации, значит решение «off» обязательно переживёт
                // любой ранее поставленный в очередь рестрай. N-1 (прогон
                // №14): под общим `lock` — eventQ (тик) читает mode вне
                // очереди, без leaf-лока видимость чужой записи не контракт
                lock.lock(); mode = newMode; lock.unlock()
                writeMode(newMode)
                // P-12: tun сейчас исчезнет — перехват DNS снимаем СРАЗУ (тик
                // в .off уже не имеет права трогать ядро, а правило pf увело бы
                // DNS машины в исчезнувший интерфейс) и сбрасываем системный
                // DNS-кэш: в нём могли остаться fake-адреса нашего ядра
                if DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                          tunAddress: nil, scutil: { "" }) {
                    flushSystemDNSCache()
                }
                terminateBox()
                if PFFirewall.isSealed() { PFFirewall.unseal() }
                sealed = false
                publishNow()
                return .ok("ядро остановлено (защита СНЯТА)")
            }
            // Находка 4 (ревью шага 5): off-путь минует applyIntentLocked —
            // без этого будильник, заведённый под healthy (30 с), доживал бы
            // до естественного срабатывания (холостой тик; корректность не
            // страдала). tickNow переставляет heartbeat под off (300 с).
            tickNow()
            return noted(r)
        }
        return noted(applyQ.sync {
            let hadEnabled = loadServers().contains(where: \.enabled)
            writePayload()          // N-3: записи тоже в сериализации applyQ
            lock.lock(); mode = newMode; lock.unlock()   // D-7/N-1, см. off-ветку
            writeMode(newMode)
            // P-17: «Закрыть туннели → Включить туннели» обязано перезапустить
            // ядро, если туннель известен мёртвым или серверы только что
            // включили после тюрьмы: hot-select мёртвую сессию AWG не поднимает
            // (живой случай 21.12 — соединение не ожило)
            let revive = !hadEnabled && loadServers().contains(where: \.enabled)
            // ядро только что поднято — второй рестарт подряд ничего не даст
            let settled = Date().timeIntervalSince(lastStart) >= 15
            return applyIntentLocked("синхронизация",
                                     forceRestart: settled && (revive || tunnelKnownDead()))
        })
    }

    func setServer(id: String, enabled: Bool) -> ApplyResult {
        var servers = loadServers()
        guard let i = servers.firstIndex(where: { $0.id == id }) else {
            return .fail("сервер \(id) не найден")
        }
        let hadEnabled = servers.contains(where: \.enabled)
        servers[i].enabled = enabled
        // D-5 (аудит 05.12): проверка профиля ДО записи — раньше битый conf
        // возвращал .fail, но enabled=true уже лежал на диске: диск/GUI
        // показывали сервер включённым, хоть он юридически исключён из конфига
        if enabled, (try? servers[i].profile()) == nil {
            return .fail("conf сервера битый — он не будет подключён")
        }
        try? writeServers(servers)
        if mode != .off { clearAutoConnectIfImprisoned(servers) }
        guard mode != .off else {
            return .fail("ядро выключено — сервер сохранён, но не подключён")
        }
        // P-17: включение после тюрьмы и известный мёртвый туннель — повод
        // перезапустить ядро, а не ограничиться hot-select'ом
        let revive = enabled && !hadEnabled
        return applyQ.sync {
            let settled = Date().timeIntervalSince(lastStart) >= 15
            return applyIntentLocked("сервер \(id) → \(enabled ? "вкл" : "выкл")",
                                     forceRestart: settled && (revive || tunnelKnownDead()))
        }
    }

    /// P-17: последняя проба сказала, что туннель мёртв. Синхронизация в этом
    /// случае обязана перезапустить ядро: иначе «Закрыть → Включить туннели»
    /// лишь перетыкает селекторы на мёртвой сессии AWG (21.12).
    private func tunnelKnownDead() -> Bool {
        endpointHealthRead().values.contains(false)
    }

    /// Явная тюрьма (0 включённых серверов при active-режиме) сильнее старой
    /// настройки: стираем флаг автоподключения, иначе после reboot
    /// autoConnectApply молча отменит «Выключить» (иначе тюрьма не переживёт reboot).
    private func clearAutoConnectIfImprisoned(_ servers: [ServerSpec]) {
        guard autoConnectOn, !servers.isEmpty,
              !servers.contains(where: \.enabled) else { return }
        autoConnectOn = false
        try? FileManager.default.removeItem(atPath: Paths.autoConnect)
        NSLog("awgapprouterd: тюрьма — флаг автоподключения снят (явное «Выключить» приоритетнее настройки)")
        publishNow()
    }

    /// LR-32: рубильник подробных логов (галочка «Подробные логи» в
    /// Настройках — тот же гейт-файл, что sudo touch делает руками).
    /// Демон-трасса и push-строки появляются СРАЗУ (stat на каждый вызов);
    /// debug-уровень ядра — с ближайшей плановой перегенерацией конфига
    /// (structuralHash секцию log намеренно не видит — рестарт не триггерим).
    func setVerboseLogging(on: Bool) -> String {
        let fm = FileManager.default
        if on {
            try? Data("1".utf8).write(to: URL(fileURLWithPath: Paths.diagnosticsGate))
        } else {
            try? fm.removeItem(atPath: Paths.diagnosticsGate)
        }
        // событие пишется безусловно: xlog живёт ПОД этим гейтом, переключение
        // режима диагностики не должно исчезать из журнала вместе с ним
        NSLog("awgapprouterd: диагностика: подробные логи %@", on ? "ВКЛЮЧЕНЫ" : "выключены")
        publishNow()
        return on ? "включено: трассировка демона пишется сразу; debug ядра — после ближайшего перезапуска"
                  : "выключено: в журнале демона только события и ошибки"
    }

    /// Рубильник из «Настроек»: подключить нужные серверы при старте системы.
    /// Применяется не сейчас, а на следующем boot демона — флаг только храним.
    func setAutoConnect(on: Bool) -> String {
        // F-3 (ревью 28.11): в тюрьме флаг не включаем — иначе порядок кликов
        // (тюрьма → Настройки → ребут) обходит MAJ-4: boot тихо поднимет серверы.
        if on {
            let servers = loadServers()
            if mode != .off, !servers.isEmpty, !servers.contains(where: \.enabled) {
                return "включить нельзя: сейчас тюрьма (все серверы выключены) — сначала включите сервер"
            }
        }
        autoConnectOn = on
        if on {
            try? Data("1".utf8).write(to: URL(fileURLWithPath: Paths.autoConnect))
        } else {
            try? FileManager.default.removeItem(atPath: Paths.autoConnect)
        }
        NSLog("awgapprouterd: автоподключение при старте: %@", on ? "вкл" : "выкл")
        publishNow()
        return on ? "включено: после перезагрузки подключит нужные серверы сам"
                  : "выключено: после перезагрузки будет тюрьма"
    }

    /// Истина галочки «перехват системного DNS» — файл-гейт (как verbose/
    /// автоподключение): GUI узнаёт её только из снимка.
    var dnsInterceptOn: Bool { FileManager.default.fileExists(atPath: Paths.dnsIntercept) }

    /// v21 (решение хостки 11.12): включить/выключить перехват системного DNS
    /// (P-12 целиком). Флаг меняет конфиг СТРУКТУРНО (fakeip-сервер, правила
    /// перехвата, resolve, cache_file) → applyIntentLocked сам перезапускает
    /// ядро; pf-перехват поднимет/снимет ближайший тик (keeper активен только
    /// при флаге). В тюрьме файл пишем сразу, применится при включении.
    func setDNSIntercept(on: Bool) -> ApplyResult {
        let fm = FileManager.default
        if on {
            try? Data("1".utf8).write(to: URL(fileURLWithPath: Paths.dnsIntercept))
        } else {
            try? fm.removeItem(atPath: Paths.dnsIntercept)
        }
        NSLog("awgapprouterd: перехват системного DNS: %@", on ? "ВКЛЮЧЁН" : "выключен")
        // отказ записи (диск/права) честен через повторное чтение файла в
        // DaemonXPC (applied = файл в запрошенном состоянии), как setAutoConnect
        let r = applyQ.sync { [weak self] () -> ApplyResult in
            guard let self else { return .fail("нет надзирателя") }
            return self.applyIntentLocked("перехват DNS → \(on ? "вкл" : "выкл")")
        }
        // детектор больше не нужен, пока перехват включён; после выключения
        // переспрашиваем без ожидания периода (поле трогает только eventQ)
        if on { routerFakeIPClear() } else {
            eventQ.async { [weak self] in self?.nextRouterProbe = .distantPast }
            tickNow()
        }
        return r
    }

    /// «Остальной трафик» (глобальный туннель): "direct" | id сервера.
    /// Сервер↔сервер — hot (default селектора sel-global). direct↔туннель с
    /// DNS v2 — тоже hot-пара (шаг ⑥): PUT /dns/swap роли-final + PUT
    /// sel-global, без рестарта ядра. Побег из «молчит WAN» намеренно дёшев:
    /// этот путь не проходит через bounce-backoff (тот гейтит только
    /// watchdog-рестарты), задержка — окно коалесинга ≤2 с.
    /// В тюрьме (mode=.off) выбор всё равно запоминается: ядро молчит, но
    /// при следующем включении режим будет выбранный.
    func applyGlobalChoice(_ choice: String) -> ApplyResult {
        let normalized = choice.isEmpty ? "direct" : choice
        if normalized != "direct",
           !loadServers().contains(where: { $0.id == normalized }) {
            return .fail("сервер \(normalized) не существует — сначала добавьте его")
        }
        if normalized == globalChoice { return .ok("уже выбран") }
        let previous = globalChoice
        setGlobalChoice(normalized)
        // F-8 (ревью): ok=true при unverifiable записи = ложь; сбой — откат
        do {
            try Data(normalized.utf8).write(to: URL(fileURLWithPath: Paths.globalChoice),
                                            options: .atomic)   // style#24 (аудит 05.12)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: Paths.globalChoice)
        } catch {
            setGlobalChoice(previous)
            // F-12 (ревью-раунд 2): откат должен быть и на диске — иначе
            // «неудавшийся» выбор переживёт рестарт демона
            try? Data(previous.utf8).write(to: URL(fileURLWithPath: Paths.globalChoice),
                                           options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: Paths.globalChoice)
            return .fail("не удалось сохранить выбор: \(error.localizedDescription)")
        }
        NSLog("awgapprouterd: остальной трафик: %@", normalized)
        // в off-режиме ядро не поднимаем НИ ЧЕМ (политика «ничего не включает
        // без явного включения защиты»): выбор сохранён, boot его применит
        if mode == .off {
            publishNow()
            return .ok("ядро выключено — выбор сохранён, применится при включении защиты")
        }
        // G-7 (ревью 02.12): applyIntentLocked публикует на каждой ветке (LR-36),
        // и внешний publishIfChanged делал ТРЕТИЙ полный computeState (диски +
        // clash + lsof) ради fingerprint-сравнения — мёртвая работа на XPC-очереди.
        // Охранка: если во время команды generation подрос, публикатор уже вещал
        // (сама apply-ветка — она always publishNow, или параллельный status-pull,
        // пересчитавший уже актуальный снимок) — молчим. Чистая охранка осталась
        // в ветке «никто не вещал»: publishIfChanged проверяет как раньше. Двойная
        // неисправность («ветка забыла publishNow» + параллельный bump) ловится
        // живой трассой LR-34/36: «ровно один ⇒ push на команду»
        lock.lock(); let genBefore = generation; lock.unlock()
        let msg = applyQ.sync { applyIntentLocked("остальной трафик → \(normalized)") }
        // LR-36 (живой трек 02.12): applyIntentLocked ПУБЛИКУЕТ на каждой ветке
        // (hot :763, рестарт :664, каждая ошибка) — прежний безусловный
        // publishNow() поднимал generation второй раз за команду и слал
        // КЛИНОВИДНЫЙ снимок (замер: «⇒ push gen=10» и «gen=11» в одну
        // миллисекунду). publishIfChanged оставляет гарантию «после команды
        // демон точно вещал», но только когда видимое содержимое правда изменилось.
        lock.lock(); let publishedDuringApply = generation != genBefore; lock.unlock()
        if !publishedDuringApply { publishIfChanged() }
        return msg
    }

    /// «как кнопка Подключиться», но на boot демона: включить серверы, к которым
    /// привязаны приложения или списки (если к такому никто не привязан — первый
    /// сервер). Вызывается до генерации конфига и старта ядра — туннель сразу
    /// правильный.
    private func autoConnectApply(_ reason: String) {
        var servers = loadServers()
        guard !servers.isEmpty else { return }
        // «авто» ("") и direct привязкой не считаются (Kit-хелпер, тест в
        // AddressRuleTests): раньше "" попадал в bound, фолбэк «первый
        // сервер» глох и после reboot не включалось ничего (ревью L-3)
        let bound = ConfigBuilder.autoConnectBoundServerIDs(apps: loadApps(),
                                                            lists: loadLists())
        var names: [String] = []
        for i in servers.indices where !servers[i].enabled {
            if bound.contains(servers[i].id) || (bound.isEmpty && i == 0) {
                servers[i].enabled = true
                names.append(servers[i].name)
            }
        }
        guard !names.isEmpty else { return }
        try? writeServers(servers)
        NSLog("awgapprouterd: автоподключение (%@): включены %@",
              reason, names.joined(separator: ", "))
    }

    /// одноразовый off-ack токен с TTL (F-5 ревью 28.11): «подтвердил пароль»
    /// не может быть накопленным правоюликом — если XPC-вызов сорвался после
    /// osascript, старый токен не должен снимать защиту через часы без пароля.
    /// true = токен был, свежий (≤60 с) и теперь потреблён.
    func consumeOffToken(maxAge: TimeInterval = 60) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: Paths.offToken),
              let mtime = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(mtime) <= maxAge else { return false }
        do { try fm.removeItem(atPath: Paths.offToken) } catch { return false }
        return true
    }

    func powerOff() -> String {
        // F-02 (прогон №14): токен НЕ потребляется заранее — решает off-ветка
        // sync внутри applyQ (там же, где пишется mode); пре-консюм без
        // перехода «running→off» сжигал одноразовый токен впустую
        let r = sync(serversJSON: serversJSONText(), appsJSON: appsJSONText(),
                     listsJSON: listsJSONText(), newMode: .off)
        return r.ok ? "ok" : r.msg
    }

    /// P-13: ручной сброс fake-IP DNS-кэша (кнопка в «Диагностике»).
    /// Шаги — FakeIPCacheReset.steps(coreRunning:) (Kit). При включённой
    /// защите это плановый рестарт ядра: живой стор fake-адресов лежит в
    /// памяти box'а, hot-API на его очистку нет. Файл удаляем ПОСЛЕ остановки
    /// ядра — живой box держит его открытым и писал бы в отвязанный inode.
    /// Явное действие пользователя: окно коалесинга структурных рестартов его
    /// не откладывает, но рестарт регистрируется — отложенная заявка не
    /// рестартнёт ядро следом. Ядро поднимается и при отказе удаления:
    /// оставлять защиту лежащей из-за неудаляемого файла нельзя.
    func resetFakeIPCache() -> ApplyResult {
        applyQ.sync {
            lock.lock(); let m = mode; lock.unlock()
            let running = ApplyGate.mayTouchCore(m)
            let steps = FakeIPCacheReset.steps(coreRunning: running)
            if steps.contains(.stopCore) {
                // как структурный рестарт: блок снимаем из ЯДРА, а не только
                // флагом в памяти (иначе WAN остался бы заблокирован)
                if PFFirewall.isSealed() { PFFirewall.unseal() }
                sealed = false
                // P-12: ядро снимаем ради сброса стора — перехват DNS убираем
                // вместе с ним (вернёт тик после подъёма tun)
                _ = DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                           tunAddress: nil, scutil: { "" })
                terminateBox()
                // P-14: снято чужое ядро — его код выхода демону неизвестен,
                // стор считаем нечистым (файл всё равно удаляется ниже)
                if killStaleBoxes() { noteBoxStop(.killed) }
                // D-9: поздний GET /proxies не должен воскресить протухшие actual
                clashLock.lock(); clashFetchGen += 1
                clashNowStorage = [:]; clashOKStorage = false; clashLock.unlock()
                governor.structuralRestarted(at: Date())
            }
            let del = FakeIPCache.delete()
            if steps.contains(.startCore) {
                startBoxIfDead()
                clashLock.lock(); clashUrgentUntilStorage = Date().addingTimeInterval(15); clashLock.unlock()
                scheduleSelections(attempt: 0)
            }
            flushSystemDNSCache()
            publishNow()
            tickNow()
            if let err = del.error {
                return .fail("не удалось удалить кэш fake-IP: \(err)")
            }
            let msg = FakeIPCacheReset.summary(coreRunning: running, fileExisted: del.existed)
            NSLog("awgapprouterd: сброс fake-IP: %@", msg)
            return .ok(msg)
        }
    }

    func status() -> DaemonState {
        // снимок: после команд — мгновенно (tickNow), иначе не старше
        // healthy-heartbeat 30 с. clash — из кэша тика; но сам снимок
        // недешёв: publishIfChanged→refreshConnCounts (lsof≤8с + GET
        // /connections, троттл 2 с) — был таким и до LR-42
        refreshClashCache(force: false)
        publishIfChanged()
        return lastState
    }

    /// Проверка контрольного ключа GUI (MAJ-1): читаем ctl.key из home
    /// владельца /dev/console (мы root — можем), сверяем за пост. время.
    func verifyControlToken(_ token: String) -> Bool {
        guard let path = ControlKey.consoleKeyPath(),
              let disk = (try? String(contentsOfFile: path, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) else {
            NSLog("awgapprouterd: ctl.key не найден (консольный пользователь?)")
            return false
        }
        return ControlKey.matches(stored: disk, offered: token)
    }

    /// Секрет clash_api (MAJ-2): свой, случайный, сгенерирован при первом boot;
    /// храним root:wheel 0600. Публичный захардкоженный секрет позволял любому
    /// локальному процессу крутить селекторы трафика через 127.0.0.1:39080.
    /// F-8 (ревью 28.11): значение КЭШИРУЕМ — при сбое записи не перегенерируем
    /// на каждый вызов (иначе structuralHash разъезжается → флэп рестартов + 401).
    private let secretLock = NSLock()   // leaf: читается clashRequest с publish-очередей, пишется applyQ/boot
    private var apiSecretCacheStorage: String?
    private var apiSecretCache: String? {
        get { secretLock.lock(); defer { secretLock.unlock() }; return apiSecretCacheStorage }
        set { secretLock.lock(); apiSecretCacheStorage = newValue; secretLock.unlock() }
    }
    /// RMW-на-промахе не атомарен (pre-existing): держится на порядке main.swift
    /// (boot→regenerateConfig заполняет кэш ДО listener.resume, ревью C-14 —
    /// сдвиг resume()/boot() местами откроет окно); обе ветки пишут файл
    /// атомарно — принятый остаток
    private func apiSecretFile() -> String {
        if let s = apiSecretCache { return s }
        if let s = (try? String(contentsOfFile: Paths.apiSecret, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), s.count >= 32 {
            apiSecretCache = s
            return s
        }
        let s = ControlKey.generate()
        apiSecretCache = s   // записалось или нет — в этом процессе секрет один
        // атомарно + 0600 (файл в 0700 каталоге, но права явны — defense in depth)
        if let data = s.data(using: .utf8) {
            try? data.write(to: URL(fileURLWithPath: Paths.apiSecret), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: Paths.apiSecret)
        } else {
            NSLog("awgapprouterd: ВНИМАНИЕ: секрет api.secret не записан (диск/права)")
        }
        NSLog("awgapprouterd: сгенерирован новый секрет clash_api")
        return s
    }

    func version() -> String { appRouterProtocolVersion }

    // MARK: - применение намерения (единственная точка, под applyQ)

    /// Единственная точка, где применение признано успешным: снимает
    /// «протухшие» ошибки ПРЕДЫДУЩИХ неудачных попыток (инцидент 30.11 —
    /// «конфиг: …» висело в статусе вечно после последующих успешных apply).
    /// F-15/F-22 (ревью-раунды 3/4): ошибка, написанная В ЭТОМ ЖЕ вызове
    /// (hot-select при отвергнутых PUT возвращает ok и пишет правду), — не
    /// трогается: стереть её = вернуть ложное «всё хорошо» (NEW-D, раунд 4).
    /// Признак «в этом же» — счётчик записей, не текст: повторный отказ пишет
    /// идентичный текст, и строковое сравнение стирало его как протухший.
    private func applyIntentLocked(_ reason: String,
                                   forceRestart: Bool = false) -> ApplyResult {
        let bumps = lastErrorBumps
        let r = applyIntentInnerLocked(reason, forceRestart: forceRestart)
        if r.ok {
            // одним захватом (ревью C-10): text+счётчик читаются вместе —
            // между двумя отдельными захватами termination-handler мог вписать
            // свежую ошибку, и touched ошибся бы в false, стерев её как «хвост»
            let changed = lastErrorLock.withLock { () -> Bool in
                let touched = lastErrorBumpsStorage != bumps
                let cleared = StaleError.clearedAfterSuccess(lastErrorStorage,
                                                             touchedDuringApply: touched)
                guard cleared != lastErrorStorage else { return false }
                lastErrorBumpsStorage += 1
                lastErrorStorage = cleared
                return true
            }
            if changed {
                publishNow()   // ветки успеха публикуют снимок ДО возврата — обновить
            }
        }
        // LR-27 шаг 5: прежде после любой мутации heartbeat догонял состояние
        // за ≤1 с бесплатно. Теперь единственный будильник мог быть заведён
        // в old-режиме (off → 300 с), а применить мутацию могли с applyQ/XPC:
        // тик+reschedule переставляют heartbeat под новое состояние и дают
        // машине состояний сойтись сразу (ребра tun/seal не ждут 300 с в
        // деградированном режиме без PF_ROUTE). async на eventQ — не блокирует
        // applyQ; applyIntent нигде не исполняется на eventQ — циклов нет
        tickNow()
        return r
    }

    /// v13: перегенерировали конфиг → сравнили СТРУКТУРУ (без selector default):
    ///  • структура та же и ядро живо → только clash PUT (мгновенно, без разрывов);
    ///  • иначе → рестарт ядра с последующей доводкой выбора через PUT.
    private func applyIntentInnerLocked(_ reason: String,
                                         forceRestart: Bool = false) -> ApplyResult {
        // B-2 (аудит 05.12): «Выключить полностью» не преодолимо НИ ЧЕМ
        // (:517 политика, гейт — Kit/ApplyGate). Коалесинг (:727), hotRetry (:871) и bounce-цепочки
        // входят сюда из asyncAfter с задержкой: если на огне mode уже .off,
        // ядро поднималось вопреки явному выключению и тик в .off его не
        // убивал. Легитимные вызывающие гейтят mode сами (boot :322,
        // setServer, applyGlobal), гейт здесь закрывает отложенные и будущие.
        // Читается внутри applyQ (единая очередь записи с D-7-правки sync).
        if !ApplyGate.mayTouchCore(mode) {
            publishNow()
            return .ok("ядро выключено — изменения применятся при включении защиты")
        }
        let json: String
        do { json = try regenerateConfig() }
        catch {
            // localizedDescription, не интерполяция NSError — «Error Domain=…»
            // в статусной строке нечитабельно (скриншот 30.11)
            lastError = "конфиг: \((error as NSError).localizedDescription)"
            // полный текст провала — в лог демона (только там он и читается
            // целиком; статусная строка и диагностика показывают обрезок)
            NSLog("awgapprouterd: !! применение не удалось (%@): %@", reason, lastError)
            publishNow()
            return .fail(lastError)
        }
        expectedAddr = Self.tunAddressFromConfig()
        guard let newStruct = ConfigBuilder.structuralHash(of: json) else {
            lastError = "не могу разложить конфиг"
            publishNow()
            return .fail(lastError)
        }
        let running = runningBoxPid() != 0
        let booting = running && Date().timeIntervalSince(lastStart) < 8
        // P-14: forceRestart — ядро обязано перезапуститься, даже если структура
        // конфига та же (сменилась сеть машины / ядро потеряло связность)
        if !forceRestart, newStruct == appliedStruct, running, tunUp() || booting,
           let hot = hotApplyLocked(json: json, reason: reason, booting: booting) {
            return hot
        }
        // серия структурных команд за короткое окно = ОДИН рестарт: свежая
        // заявка переносится на конец окна (конфиг перегенерится и соберёт
        // все команды). Раньше каждый sync/добавление = terminate+spawn.
        let nowD = Date()
        if !forceRestart, !governor.structuralRestartAllowed(at: nowD) {
            applyQ.asyncAfter(deadline: .now() + governor.coalesce) { [weak self] in
                _ = self?.applyIntentLocked("коалесинг")
            }
            publishNow()
            return .ok("изменения применятся через мгновение")
        }
        appliedStruct = newStruct
        appliedRoles = ConfigBuilder.roleBodies(of: json)
        swapsPending = false   // рестарт пёк роли по desired — срез свежий, gate не нужен
        governor.structuralRestarted(at: nowD)
        // P-16: окно рестарта — сторож тика ядро не поднимает (см.
        // applyRestartInFlight); флаг снимаем на любом выходе.
        lock.lock(); applyRestartInFlight = true; lock.unlock()
        defer { lock.lock(); applyRestartInFlight = false; lock.unlock() }
        // снять блок из ЯДРА, а не только флаг: флаг в памяти мог быть уже
        // сброшен, а правила pf — остаться (иначе WAN заблокирован навсегда)
        if PFFirewall.isSealed() { PFFirewall.unseal() }
        sealed = false
        // P-12: структурный рестарт — tun на миг исчезнет; перехват DNS
        // снимаем ДО остановки ядра, иначе DNS машины ушёл бы в исчезнувший
        // интерфейс. Вернёт его тик, когда tun поднимется снова.
        // V21-10 (ревью 11.12): неудачу пишем в журнал — тик с флагом OFF
        // повторит снятие (keeper держит applied при отказе, F-2), но без
        // строки в логе «правило пережило рестарт» было бы невидимо
        if !DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                   tunAddress: nil, scutil: { "" }) {
            NSLog("awgapprouterd: v21: снятие DNS-перехвата перед реструктуризацией "
                  + "не прошло — повторит тик")
        }
        terminateBox()
        // P-14: снято чужое ядро — его код выхода демону неизвестен, стор
        // fake-IP считаем нечистым
        if killStaleBoxes() { noteBoxStop(.killed) }
        // D-9 (аудит 05.12): очистка кэша без инкремента гена позволяла уже
        // идущему GET /proxies пройти ген-проверку (:1821) и воскресить
        // протухшие actual — инвариант «поздний ответ выбрасывается» ломался
        clashLock.lock(); clashFetchGen += 1
        clashNowStorage = [:]; clashOKStorage = false; clashLock.unlock()
        startBoxIfDead()
        clashLock.lock(); clashUrgentUntilStorage = Date().addingTimeInterval(15); clashLock.unlock()
        scheduleSelections(attempt: 0)
        let n = loadServers().filter(\.enabled).count
        NSLog("awgapprouterd: применено (\(reason)): серверов вкл \(n)/\(loadServers().count)")
        publishNow()
        return .ok(n > 0 ? "туннель(и) поднимаются" : "тюрьма активна (защита включена)")
    }

    /// Hot-путь шага ⑥ («всё hot») с НАПРАВЛЕННЫМ порядком (ревью ⑥ F-1/F-2/F-3):
    /// 1) свапы ролей В ТУННЕЛЬ/БЛОК — до PUT селекторов (инвариант «DNS не
    ///    отстаёт от трафика»; обе половины окна — туннельные резолверы или
    ///    чёрная дыра, течь нечем);
    /// 2) PUT селекторов;
    /// 3) свапы ролей К ПРОВАЙДЕРУ (direct-тела) — ПОСЛЕ селекторов: иначе при
    ///    отказе API залегало бы «трафик в туннеле, DNS у провайдера».
    /// Частичный провал: appliedRoles := nil (следующий план честно уходит на
    /// структурный рестарт — единственным источником правды о ролях),
    /// swapsPending := true (фоновые тики селекторов gate'ятся: они не знают
    /// про план и перетыкнули бы трафик вперёд DNS — F-1). nil = hot невозможен
    /// (набор ролей разошёлся / applied nil / API мёртв) — структурный путь.
    private func hotApplyLocked(json: String, reason: String, booting: Bool) -> ApplyResult? {
        // своя же заявка имеет право довести свапы: флаг previous-провала
        // чистим на входе, провалимся — взведём заново на fail-ветках
        swapsPending = false
        let plan = ConfigBuilder.roleSwapPlan(applied: appliedRoles, newJSON: json)
        var toTunnel: [DNSRoleSwapOp] = []
        var toProvider: [DNSRoleSwapOp] = []
        switch plan {
        case .hot(let a, let b): toTunnel = a; toProvider = b
        case .requiresRestart: return nil
        case .unchanged: break
        }
        if !toTunnel.isEmpty || !toProvider.isEmpty {
            refreshClashCache(force: true)
            guard clashOKLive else {
                if booting {
                    // ядро только стартовало, API ещё биндится: убивать его
                    // структурным путём — бессмысленный churn (F-7). Отложенный
                    // повтор всей пары; до него gate держит фоновые селекторы.
                    swapsPending = true
                    scheduleHotRetryLocked(reason)
                    publishNow()
                    return .ok("ядро стартует — переключение применётся автоматически")
                }
                return nil   // свап доставить нечем — печатай рестартом
            }
            let failed = performSwapsLocked(toTunnel)
            if !failed.isEmpty {
                // Селекторы не тронуты: трафик весь ещё на старых маршрутах,
                // уехавшие роли — туннельные/блоковые (окно приватнее старых
                // состояний). Но срез applied теперь врёт — гасим в nil.
                appliedRoles = nil
                swapsPending = true
                lastError = "ядро не приняло свап DNS-ролей (\(failed.count) из \(toTunnel.count)):"
                    + " \(failed.joined(separator: ", ")) — маршруты не переключены,"
                    + " следующее применение выполнится рестартом"
                NSLog("awgapprouterd: !! hot-DNS свап отвергнут (%@): %@", reason, lastError)
                publishNow()
                return .fail(lastError)
            }
            if !toTunnel.isEmpty, var s = appliedRoles {
                for op in toTunnel { s[op.tag] = op }
                appliedRoles = s
            }
        }
        applySelectionsLocked()   // тумбла: перетыкаем selector'ы, ядро не трогаем
        // NEW-D(a) (раунд 5): мёртвый GET (боевой зомби со старым секретом) —
        // attempted==0 и счётчики молчат; без этой строки hot-select рапортовал
        // «туннель поднимается» при 100% 401. В booting-API может биндиться
        // медленно — там ложная паника не нужна.
        if !clashOKLive, !booting {
            // zombie-ядро со старым секретом: PUT selector'а не исполнился —
            // рапортовать ok нельзя (F-1, ревью 30.11). Роль-срез при этом
            // честный (stage-A уже влит), pending не нужен: недо-свапнутых
            // provider-ролей direction-safe — DNS ещё в туннеле.
            lastError = "ядро не отвечает на управляющий API"
            publishNow()
            return .fail("ядро не отвечает на управляющий API — изменения могли не примениться")
        }
        if !toProvider.isEmpty {
            let failed = performSwapsLocked(toProvider)
            if !failed.isEmpty {
                // Селекторы уже перетыкнуты: traffic на цели (direct), DNS этих
                // маршрутов ещё в туннеле — приватнее запрошенного, не leak.
                appliedRoles = nil
                swapsPending = true
                lastError = EventErrors.dnsRolesNotDelivered + ": \(failed.joined(separator: ", "))"
                    + " — трафик уже direct, их DNS ещё в туннеле,"
                    + " следующее применение выполнится рестартом"
                NSLog("awgapprouterd: !! hot-DNS provider-свап отвергнут (%@): %@",
                      reason, lastError)
                publishNow()
                return .fail(lastError)
            }
            if var s = appliedRoles {
                for op in toProvider { s[op.tag] = op }
                appliedRoles = s
            }
        }
        swapsPending = false
        let swapped = toTunnel.count + toProvider.count
        NSLog("awgapprouterd: hot-select (\(reason))"
              + (swapped == 0 ? "" : " + свалено ролей \(swapped)"))
        publishNow()
        let n = loadServers().filter(\.enabled).count
        return .ok(n > 0 ? "туннель(и) поднимаются" : "тюрьма активна (защита включена)")
    }

    /// PUT /dns/swap по списку; возвращает теги, которые ядро НЕ приняло.
    /// Идемпотентность 204-пройденных — контракт verify-dns-swap.sh (S2/S9),
    /// поэтому повторный план безопасно пересвапывает всё.
    private func performSwapsLocked(_ ops: [DNSRoleSwapOp]) -> [String] {
        var failed: [String] = []
        for op in ops where clashRequest("PUT", "/dns/swap", op.payloadJSON) == nil {
            failed.append(op.tag)
        }
        return failed
    }

    /// Очередная заявка поверх booting-ядра (F-7): одна отложенная попытка
    /// полного hot-применения, не наслаиваясь.
    private func scheduleHotRetryLocked(_ reason: String) {
        guard !hotRetryScheduled else { return }
        hotRetryScheduled = true
        applyQ.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self else { return }
            self.hotRetryScheduled = false
            _ = self.applyIntentLocked("\(reason) (после старта ядра)")
        }
    }

    /// desired = жёлтая дорожка того, что должно быть: app-<i> → srv или block.
    /// Считается из servers.json/apps.json тем же порядком, что и конфиг.
    private func computeDesiredLocked(builder: ConfigBuilder, apps: [AppRule],
                                      lists: [AddressRule] = []) {
        var d: [String: String] = [:]
        for (i, app) in apps.enumerated() {
            d[ConfigBuilder.selectorTag(appIndex: i)] = builder.selection(for: app)
        }
        // селекторы list-<i> существуют только у непустых списков (тот же
        // фильтр, что и в генерации) — desired строго по реально существующим
        for (i, list) in lists.enumerated() where !list.isEmpty {
            d[ConfigBuilder.listSelectorTag(listIndex: i)] = builder.selectionForList(list)
        }
        d[ConfigBuilder.aiSelector] = builder.enabledTags.first ?? "block"
        d[ConfigBuilder.globalSelector] = builder.globalSelection()
        desiredLock.lock(); desired = d; desiredLock.unlock()
    }

    /// PUT только туда, где фактический выбор отличается от желаемого.
    /// После смены — DELETE /connections: закрытые сессии браузер прозрачно
    /// переоткроет уже по новому селектору (иначе sticky keep-alive соединения
    /// дотекают через отключённый сервер и вкладка «помнит» старый IP).
    /// Если селектор ушёл block→туннель — плюс flush pf-состояний: сокеты,
    /// жившие до включения туннеля, Clash не видит (они вне tun), их рвёт только pf.
    private func applySelectionsLocked() {
        // F-1-review: пока свап не доделан, селекторы не трогаем — фоновый тик
        // не знает про план и перетыкнул бы трафик вперёд его DNS. applyIntent
        // (декларативная заявка) перепланирует свапы и доведёт до конца.
        guard !swapsPending else { return }
        refreshClashCache(force: true)
        guard clashOKLive else { return }
        // NEW-F (регресс, раунд 5): как только API ожил — снимаем свои
        // API-ошибки (в т.ч. «не отвечает» из hot-select). Чужие не трогаем.
        _ = transformLastError {
            ($0.hasPrefix("ядро не приня") || $0.hasPrefix("ядро не отвечает")) ? "" : $0
        }
        var changed = false
        var attempted = 0, rejected = 0
        for (tag, target) in desiredSnapshot() where clashNowRead(tag) != target {
            attempted += 1
            if clashRequest("PUT", "/proxies/" + tag, "{\"name\":\"\(target)\"}") != nil {
                clashNowWrite(tag, target)
                changed = true
            } else {
                rejected += 1
            }
        }
        // NEW-D (ревью раунда 4): отказ PUT был невидим — hot-select рапортовал
        // «туннель поднимается» при 100% 401. Теперь честная запись в lastError
        // (bounce-страховки всё равно свои, но пользователь видит правду сразу).
        // Сброс — выше по clashOK (NEW-F).
        if attempted > 0, rejected > 0 {
            lastError = rejected == attempted
                ? "ядро не приняло переключение селекторов (отказ API)"
                : "ядро приняло не все селекторы (\(attempted - rejected)/\(attempted))"
        }
        if changed {
            // смена маршрута обязана порвать старую путь: DELETE /connections
            // закрывает потоки внутри ядра (переоткроются по новому селектору),
            // killStates — прямые pf-состояния, killStickyDirect — залипшие
            // прямые сокеты приложений, у которых маршрут закейсен в pcb
            // (иначе после block они продолжают качать через en0 — проверено)
            NSLog("awgapprouterd: рвём соединения после смены селектора")
            _ = clashRequest("DELETE", "/connections", nil)
            PFFirewall.killStates()
            killStickyDirect()
        }
    }

    /// после рестарта: ждём clash-контроллер (до 20 с) и доводим выбор
    private func scheduleSelections(attempt: Int) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.7) {
            if attempt > 28 { return }
            let ok: Bool = self.applyQ.sync {
                guard self.mode != .off, self.runningBoxPid() != 0 else { return false }
                self.refreshClashCache(force: true)
                guard self.clashOKLive else { return false }
                self.applySelectionsLocked()
                let snap = self.clashSnapshot()
                return self.desiredSnapshot().allSatisfy { snap.now[$0.key] == $0.value }
            }
            if ok {
                // туннель живой: прямые состояния pf, прибитые к en0 до его
                // подъёма, — дыра в защите (даже в тюрьме!). Сбрасываем их,
                // приложения прозрачно переподключатся через tun.
                PFFirewall.killStates()
            }
            self.publishIfChanged()
            if !ok {
                // Апгрейд поверх живого демона (залатано в v1.0.7): boot подбирает
                // осиротевшее ядро СТАРОЙ версии — оно крутится со старым секретом
                // clash_api, и весь контроль нового демона упирается в 401 навсегда
                // (селекторы не переключаются, туннель «не поднимается»). Молча
                // колотиться 20 попыток — ок; после ~7 с упорного отказа — bounce:
                // убиваем чужое ядро, поднимаем своё со своим секретом.
                // Троттлит governor (10→300 с), шторм из-за битого конфига не он.
                if attempt >= 10, attempt % 10 == 0 {
                    self.applyQ.async {
                        guard self.mode != .off, self.runningBoxPid() != 0,
                            // NEW-E: своё ядро, запущенное <8 с назад, не трогать —
                            // API может биндиться медленно на холодную; bounce-ить
                            // становящееся ядро бессмысленно, цепочка сама дождётся
                            Date().timeIntervalSince(self.lastStart) >= 8,
                            self.governor.tryFireBounce(at: Date()) else { return }
                        self.appliedStruct = ""   // structural-галочка не должна спасать
                        NSLog("awgapprouterd: clash API не отвечает >7с — перезапускаю ядро (bounce)")
                        _ = self.applyIntentLocked("bounce: API ядра молчит/не признаёт секрет")
                    }
                }
                self.scheduleSelections(attempt: attempt + 1)
            }
        }
    }

    // MARK: - конфиг

    private func serversJSONText() -> String {
        (try? String(contentsOfFile: Paths.serversJSON, encoding: .utf8)) ?? "[]"
    }

    private func appsJSONText() -> String {
        (try? String(contentsOfFile: Paths.appsJSON, encoding: .utf8)) ?? "[]"
    }

    /// Текущий lists.json как текст (для v16-shima sync в DaemonXPC: старый
    /// GUI про списки не знает, демон обязан передать свои, а не «[]»)
    func currentListsJSON() -> String { listsJSONText() }

    private func listsJSONText() -> String {
        (try? String(contentsOfFile: Paths.listsJSON, encoding: .utf8)) ?? "[]"
    }

    private func writeServers(_ servers: [ServerSpec]) throws {
        let data = try JSONEncoder().encode(servers)
        try data.write(to: URL(fileURLWithPath: Paths.serversJSON), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: Paths.serversJSON)
    }

    /// LR-32: pid ядра для секции снимков (runningBoxPid — private)
    func currentBoxPid() -> Int { runningBoxPid() }

    func loadServers() -> [ServerSpec] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: Paths.serversJSON)),
              let s = try? JSONDecoder().decode([ServerSpec].self, from: data) else { return [] }
        return s
    }

    private func loadApps() -> [AppRule] {
        guard let data = appsJSONText().data(using: .utf8),
              let apps = try? JSONDecoder().decode([AppRule].self, from: data) else { return [] }
        return apps
    }

    func loadLists() -> [AddressRule] {
        guard let data = listsJSONText().data(using: .utf8),
              let lists = try? JSONDecoder().decode([AddressRule].self, from: data) else { return [] }
        return lists
    }


    /// Генерирует и валидирует конфиг, меняет рабочий файл.
    /// В конфиг идут ВСЕ валидные серверы (и выключенные тоже — тёплые):
    /// тумбла включения/выключения не меняет структуру и не рестартует ядро.
    private func regenerateConfig() throws -> String {
        var endpoints: [ConfigBuilder.Endpoint] = []
        var unresolved: [String] = []
        var brokenEnabled: [String] = []
        for spec in loadServers() {
            guard let p = try? spec.profile() else {
                // F-4 (ревью): исключённый ВКЛЮЧЁННЫЙ сервер — не тихая NSLog-дыра
                if spec.enabled { brokenEnabled.append("«\(spec.name)»") }
                NSLog("awgapprouterd: сервер %@ — conf битый, пропускаю", spec.id)
                continue
            }
            // ядро требует IP в peer address (хост = FATAL на старте, check не ловит)
            guard let ip = EndpointResolver.address(for: p.endpointHost) else {
                // G-2 (прогон №7): hostname эндпоинта НЕЛЬЗЯ ни в lastError
                // (он едет в daemon-log → архив LR-32, а маска режет только
                // IPv4), ни в NSLog — домен сервера утекал в «пришли без страха»
                if spec.enabled { unresolved.append("«\(spec.name)»") }
                NSLog("awgapprouterd: сервер %@: endpoint не разрешился в IP — пропускаю",
                    spec.id)
                continue
            }
            usedLock.lock(); usedIPs[spec.id] = ip; usedLock.unlock()
            endpoints.append(ConfigBuilder.Endpoint(id: spec.id, profile: p,
                                                   enabled: spec.enabled, peerIP: ip))
        }
        // оба блока — одним атомарным transform (LR-28): прежде чужая запись
        // могла вклиниться между проверкой и стиранием; локальная последовательность
        // веток идентична прежней построчной
        _ = transformLastError { cur in
            // D-6 (аудит 05.12): обе причины склеиваются, а не затирают друг
            // друга — раньше при двух блоках пользователь видел только
            // «не разрешился эндпоинт», исключённые серверы терялись
            var notes: [String] = []
            if !brokenEnabled.isEmpty {
                notes.append("битый conf: " + brokenEnabled.joined(separator: ", ")
                    + " — не будет подключён")
            }
            if !unresolved.isEmpty {
                notes.append("не разрешился эндпоинт: " + unresolved.joined(separator: ", "))
            }
            if !notes.isEmpty { return notes.joined(separator: "; ") }
            if cur.hasPrefix("битый conf") || cur.hasPrefix("не разрешился") { return "" }
            return cur
        }
        var apps = loadApps()
        let lists = loadLists()
        let gw = Gateway.current() ?? "192.168.1.1"
        let builder = ConfigBuilder(servers: endpoints, apps: apps, lists: lists,
                                    gateway: gw,
                                    apiSecret: apiSecretFile(),
                                    globalChoice: globalChoice,
                                    // LR-40: ядро болтает (debug, каждое соединение
                                    // с доменом) только под /etc/awgapprouter/diagnostics.
                                    // structuralHash секцию log выбрасывает — флаг сам
                                    // по себе рестарт не вызывает, уровень доживёт
                                    // до ближайшей плановой перегенерации+перезапуска
                                    boxLogDebug: FileManager.default.fileExists(atPath: Paths.diagnosticsGate),
                                    // v21: галочка перехвата — истина в гейт-файле
                                    dnsIntercept: FileManager.default.fileExists(atPath: Paths.dnsIntercept))
        computeDesiredLocked(builder: builder, apps: apps, lists: lists)
        let json = try builder.buildJSON()
        // валидация ядром во УНИКАЛЬНОМ tmp (параллельные генерации не дерутся),
        // затем атомарная замена рабочего файла: .atomic = temp+rename внутри,
        // рабочего окна «нет конфига» не существует в principle
        let tmp = Paths.configJSON + ".check-\(UUID().uuidString)"
        try json.write(toFile: tmp, atomically: true, encoding: .utf8)
        // F-9: валидационный tmp тоже содержит секрет — 0600; осиротевшие
        // .check-* (kill до defer) счищаются на boot
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: Paths.boxBinary)
        check.arguments = ["check", "-c", tmp]
        let pipe = Pipe(); check.standardError = pipe; check.standardOutput = pipe
        try check.run()
        // F-4 (ревью 28.11): читаем ДО waitUntilExit — при выводе >64 KB ребёнок
        // блокируется на записи, wait не вернётся никогда, applyQ вешает демона.
        // Watchdog 8с как в capture(): зависшее check убивается, applyQ не виснет
        // F-01 (ревью прогон №14): прежний вотчдог — только terminate(): box,
        // зависший в syscall с игнором SIGTERM, вешал readDataToEndOfFile
        // под applyQ навсегда (демон молчит, GUI в офлайне). Тот же
        // эскалирующий вотчдог, что у остальных спавнов
        Self.armSpawnWatchdog(check)
        let checkOut = String(
            data: (try? pipe.fileHandleForReading.readDataToEndOfFile()) ?? Data(),
            encoding: .utf8) ?? ""
        check.waitUntilExit()
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
        guard check.terminationStatus == 0 else {
            // N-4 (ревью прогон №14): после эскалирующего вотчдога «пустой
            // вывод» — плохой индикатор kill'а: разговорчивый check, убитый
            // TERM/KILL, оставляет хвост и rc≠0 — прежняя логика обвиняла
            // ядро («отвергло конфиг»), которого не было. Смотрим, КАК он
            // завершился (класс BoxExit/terminationReason, LR-41).
            let killed = check.terminationReason == .uncaughtSignal
            let why = killed
                ? "проверка конфига убита вотчдогом (>8 с — перегрузка?), конфиг не проверен"
                : "ядро отвергло конфиг: \(checkOut.prefix(2000))"
            throw NSError(domain: "awgapprouter", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: why])
        }
        // применение ИДЕТ — вчерашний провал check'а в статусной строке врать не должен
        _ = transformLastError { StaleError.clearedAfterSuccess($0) }
        try json.write(toFile: Paths.configJSON, atomically: true, encoding: .utf8)
        // F-9 (ревью): config.json содержит секрет clash_api — явные 0600,
        // не полагаясь на umask/каталог
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: Paths.configJSON)
        try builder.pfEmergencyRules().write(toFile: Paths.pfEmergency, atomically: true, encoding: .utf8)
        emergencyRules = builder.pfEmergencyRules()
        NSLog("awgapprouterd: конфиг перегенерирован (endpoints: \(endpoints.count), apps: \(apps.count))")
        return json
    }

    // MARK: - снимок состояния

    private func computeState(generation gen: Int) -> DaemonState {
        let running = runningBoxPid() != 0
        let tun = tunUp()
        let booting = running && Date().timeIntervalSince(lastStart) < 8
        let clash = clashSnapshot()   // TSan 02.12: ok+now одним захватом — actual валиден только при отвечавшем API
        let used = usedLock.withLock { usedIPs }   // читается с чужих очередей
        let desiredNow = desiredSnapshot()
        let states = loadServers().map { spec -> ServerState in
            let valid = used[spec.id] != nil
            let phase: ServerPhase
            if !spec.enabled {
                phase = .off
            } else if !valid {
                phase = .down
            } else if !running || !tun {
                phase = booting ? .starting : .down
            } else if !clash.ok {
                phase = .starting
            } else if let alive = endpointHealthRead()[spec.id] {
                // P-15: проба эндпоинта — единственный честный признак: `now`
                // urltest-группы не пустеет и при мёртвом эндпоинте (у srv-N
                // единственный участник awg-N) — на нём иконка врала «зелёным»
                phase = alive ? .up : .down
            } else {
                phase = (clash.now[spec.id] ?? "").isEmpty ? .down : .up
            }
            return ServerState(id: spec.id, name: spec.name, enabled: spec.enabled,
                               phase: phase, endpoint: spec.endpointDisplay)
        }
        var apps = loadApps()
        // раз в 2 с: кто реально через tun, кто залип direct
        refreshConnCounts(desired: desiredNow, clash: clash)
        // снимок ПОСЛЕ refresh (ревью C-7): старый код читал живой словарь —
        // счётчики в том же снимке должны быть свежие, не на цикл старше
        let conn = connLock.withLock { connCounts }
        let routes = apps.enumerated().map { (i, app) -> AppRouteState in
            let tag = ConfigBuilder.selectorTag(appIndex: i)
            let actual = clash.ok ? (clash.now[tag] ?? "") : ""
            let carrying = !actual.isEmpty && actual != "block"
                && !(clash.now[actual] ?? "").isEmpty
            let c = conn[tag] ?? (0, 0)
            return AppRouteState(name: app.name, selector: tag,
                                 desired: desiredNow[tag] ?? "block",
                                 actual: actual, carrying: carrying,
                                 directConns: c.direct, tunConns: c.tun)
        }
        // списки: своих сокетов не считаем (нет процесса-владельца), только
        // desired/actual/carrying — «куда едет список сейчас»
        let listsForState = loadLists()
        let lroutes: [ListRouteState] = listsForState.enumerated().compactMap { (i, list) in
            guard !list.isEmpty else { return nil }   // селектора нет
            let tag = ConfigBuilder.listSelectorTag(listIndex: i)
            let actual = clash.ok ? (clash.now[tag] ?? "") : ""
            let carrying = !actual.isEmpty && actual != "block"
                && !(clash.now[actual] ?? "").isEmpty
            return ListRouteState(name: list.name, selector: tag,
                                  desired: desiredNow[tag] ?? "block",
                                  actual: actual, carrying: carrying)
        }
        return DaemonState(generation: gen, bootID: bootID, mode: mode,
                           boxRunning: running, tunUp: tun, sealed: sealed,
                           lastError: lastError, servers: states, appRoutes: routes,
                           listRoutes: lroutes,
                           autostartConnect: autoConnectOn,
                           daemonVersion: daemonVersion,
                           proto: appRouterProtocolVersion,
                           globalChoice: globalChoice,
                           globalActual: clash.ok
                               ? (clash.now[ConfigBuilder.globalSelector] ?? "") : "",
                           verboseLogging: FileManager.default
                               .fileExists(atPath: Paths.diagnosticsGate),
                           dnsIntercept: dnsInterceptOn,
                           routerFakeIP: routerProbeLock.withLock { routerFakeIPHitStorage },
                           routerFakeIPDetail: routerProbeLock.withLock { routerFakeIPDetailStorage })
    }

    private func publishNow() {
        lock.lock(); generation += 1; let gen = generation; lock.unlock()
        let s = computeState(generation: gen)
        publishLock.lock()
        lastFP = s.fingerprint
        lastStateStorage = s
        publishLock.unlock()
        onPublish?(s)
    }

    private func publishIfChanged() {
        let s = computeState(generation: 0)
        publishLock.lock()
        let dirty = s.fingerprint != lastFP
        publishLock.unlock()
        if dirty { publishNow() }
    }

    // MARK: - адаптивный heartbeat (LR-27 шаг 5: цикл 1 Гц умер)

    /// поколение heartbeat: asyncAfter НЕ отменяется — сброс поколения
    /// инвалидирует его на входе. Поля трогает только eventQ (reschedule —
    /// из обёртки tickNow и тел watchdog'ей) — lock не нужен
    private var tickGen = 0
    /// watchdog подтвердил bounce — следующий тик контрольный через 1 с,
    /// не по таблице (bouncePending в SupervisorSchedule)
    private var tickUrgent = false
    /// F-2: внеочередной тик после неудачного снятия перехвата DNS уже
    /// назначен (не копим цепочки, если тик разбудили ещё и событием). eventQ.
    private var removalRetryScheduled = false
    /// R-1: серия неудачных снятий перехвата DNS — пауза внеочередного тика
    /// растёт (SupervisorSchedule.removalRetryDelay), сбрасывается на успехе
    /// или когда снимать нечего. eventQ.
    private var removalRetryAttempts = 0

    /// единственный источник будильников: one-shot по таблице
    /// SupervisorSchedule (off→300 с, старт ждём→5 с, healthy→30 с).
    /// События (PF_ROUTE, terminationHandler, XPC) будят
    /// машину состояний сами и через tickNow→reschedule переставляют
    /// таймер под новое состояние; таймер страхует «дрейф» (box, поднятый
    /// руками, забытый флаг). Поток-опрос 1 Гц (~86к spawn pfctl/сутки) убран.
    private func reschedule() {
        tickGen += 1
        let gen = tickGen
        lock.lock(); let m = mode; lock.unlock()
        let heavy = SupervisorSchedule.nextInterval(mode: m, tunUp: tunUp(),
                                                    bouncePending: tickUrgent)
        // полный тик отсчитывается от ПОСЛЕДНЕГО полного: лёгкие тики под пробу
        // не должны отодвигать тяжёлые гейты (pf/route/lsof/DNS-киперы)
        var dt = min(heavy, max(1, heavy - Date().timeIntervalSince(lastFullTick)))
        // Находка 1 (ревью шага 5): без PF_ROUTE-монитора события tun не
        // прилетают — прежний «heartbeat 1 с» уже не спасает (его нет). Не
        // возвращаем 1 Гц (зачем плодить то, что убили), но и healthy-30-с
        // не оставляем: тихая смерть tun иначе герметировалась бы до 30 с.
        // Худший случай деградации — 5 с (было 1 с; цена — честная).
        if routeFD < 0 { dt = min(dt, 5) }
        // P-17: быстрый рельс пробы связности — лёгкий тик (только зонд и
        // публикация снимка). Раньше проба ехала раз в 30 с, и «туннель умер»
        // доходило до иконки за 30–40 с.
        var probeOnly = false
        if let due = probeLaneDelay(mode: m), due < dt {
            dt = due
            probeOnly = true
        }
        tickUrgent = false
        eventQ.asyncAfter(deadline: .now() + dt) { [weak self] in
            guard let self, gen == self.tickGen else { return }  // событие будило раньше
            self.tickNow(probeOnly: probeOnly)
        }
    }

    /// P-17: через сколько секунд пора пробовать связность. nil — не пора:
    /// защита выключена, ядра нет или tun лежит (там работает полный тик).
    private func probeLaneDelay(mode: TunnelMode) -> TimeInterval? {
        guard mode == .running, runningBoxPid() != 0, tunUp() else { return nil }
        let due = nextConnProbe.timeIntervalSinceNow
        return due <= 0 ? 1 : due
    }

    /// F-2: снятие перехвата DNS не удалось, правила остались в pf. В .off
    /// таблица даёт 300 с — для чёрной дыры DNS это слишком долго, поэтому
    /// повторяем внеочередным тиком, пока правила не уйдут. Один назначенный
    /// повтор за раз. R-1: пауза растёт 5 → 10 → 20 → 40 → 60 с — при
    /// постоянном отказе pf вечный цикл в 5 с стоил бы два спавна pfctl
    /// каждые 5 с (~34 тыс./сутки).
    private func scheduleRemovalRetry() {
        guard !removalRetryScheduled else { return }
        removalRetryScheduled = true
        let delay = SupervisorSchedule.removalRetryDelay(attempt: removalRetryAttempts)
        removalRetryAttempts = min(removalRetryAttempts + 1, 10)
        eventQ.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.removalRetryScheduled = false
            self.tickNow()
        }
    }

    /// LR-27: единая точка входа тика. Heartbeat, PF_ROUTE-события и
    /// terminationHandler ядра въезжают в машину состояний по одному рельсу
    //  (eventQ сериализует): тик не исполняется параллельно самому себе,
    //  повторные тики — дешёвые no-op (tunUp/fingerprint дедуплицируют).
    //  force=true — пришло НАСТОЯЩЕЕ событие (не будильник): снимок
    //  пересматривается даже в off (G-18 ревью LR-27, см. tick).
    /// LR-40 слой 2: колпаки живых журналов (root /var/log). 4 МиБ потолок,
    /// 1 МиБ хвоста — диагностики хватает, диск пользователя (и системный)
    /// не истирается. ВСЯ файловая работа — на сериальной hygieneQ (R2-6/7
    /// прогона №2: трим box.log держал глоковый lock, а тримы из разных
    /// очередей могли перетереть друг друга; lastHygiene теперь тоже только
    /// на hygieneQ). trimIfOversized под колпаком содержимое не читает и
    /// mtime не будит; ошибки глотает — страж не мешает оберегаемому
    private let hygieneQ = DispatchQueue(label: "awgapprouter.hygiene")
    private var lastHygiene = Date.distantPast   // только на hygieneQ!
    private func scheduleHygiene(force: Bool = false, firstBoot: Bool = false) {
        hygieneQ.async { [weak self] in
            guard let self else { return }
            if !force && Date().timeIntervalSince(self.lastHygiene) <= 3600 { return }
            self.lastHygiene = Date()
            if firstBoot {
                // R2-2: box.log эпохи log.level=debug — на живой машине замер
                // 59 МиБ посещённых доменов в world-readable файле. С нового
                // warning-уровня прирост копеечный, значит >1 МиБ на старте
                // НОВОГО демона = наследие debug-эры: вытереть ПОЛНОСТЬЮ —
                // сохранять «хвост» этой приватщины при апгрейде нельзя
                _ = try? LogRotate.wipeIfOversized(Paths.boxLog, maxBytes: 1 << 20)
            }
            _ = try? LogRotate.trimIfOversized(Paths.daemonLog, maxBytes: 4 << 20, keepBytes: 1 << 20)
            _ = try? LogRotate.trimIfOversized(Paths.boxLog, maxBytes: 4 << 20, keepBytes: 1 << 20)
        }
    }

    private func tickNow(force: Bool = false, probeOnly: Bool = false) {
        eventQ.async { [weak self] in
            guard let self else { return }
            autoreleasepool { self.tick(forced: force, probeOnly: probeOnly) }
            // LR-40: часовой страж журналов — тик только бросает задачу на
            // hygieneQ («созрел ли час?» решается там же, под своей очередью)
            self.scheduleHygiene()
            // шаг 5: каждое исполнение тика переставляет heartbeat под
            // итоговое состояние (off → 300 с, ждём старт → 5 с, healthy → 30)
            self.reschedule()
        }
    }

    // MARK: - bounce-watchdog'и (шаг 5: time-based one-shot вместо счётчиков тиков)

    /// «box жив, tun не наш» ≥3 с → bounce (тот же темп, что прежние 3 тика
    /// при 1 Гц; governor и экспоненциальный backoff — как были). Арминг
    /// однократен: повторный 5-с тик не должен отодвигать pending-будильник.
    private func armMismatch() {
        guard !mismatchArmed else { return }
        mismatchArmed = true
        mismatchGen += 1
        let gen = mismatchGen
        eventQ.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, gen == self.mismatchGen, self.mismatchArmed else { return }
            self.mismatchArmed = false
            // за 3 с всё могло измениться — решает состояние на ОГНЕ
            guard self.mode != .off, self.runningBoxPid() != 0, !self.tunUp(),
                  self.governor.tryFireBounce(at: Date()) else { return }
            NSLog("awgapprouterd: tun не совпадает с конфигом — перезапускаю ядро")
            self.applyQ.async {
                self.appliedStruct = ""   // structural-галочка не должна спасать
                _ = self.applyIntentLocked("bounce tun mismatch")
            }
            self.tickUrgent = true
            self.reschedule()             // контрольный тик через 1 с
        }
    }

    private func disarmMismatch() {
        mismatchArmed = false
        mismatchGen += 1
    }

    /// «ядро живёт, tun стоит, секрет clash_api упорно отвергается» ≥10 с
    /// + ПОДТВЕРЖДЕНИЕ вторым сэмплом через 2 с → bounce (бывшие ~10 тиков
    /// цикла 1 Гц — та же абсолютная пауза, «10 подряд» прежнего вотчдога
    /// живёт как два сэмпла). governor/троттлинг — ВНУТРИ applyQ (NEW-A ревью
    /// раунда 4): ровно один bounce на два вотчдога, не два (иначе двойное
    /// убийство ядра).
    private func armReject() {
        guard !rejectArmed else { return }
        rejectArmed = true
        rejectGen += 1
        let gen = rejectGen
        eventQ.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, gen == self.rejectGen, self.rejectArmed else { return }
            self.rejectArmed = false
            guard self.mode != .off, self.runningBoxPid() != 0, self.tunUp() else { return }
            // свежая проверка ДО решения: за 10 с heartbeat (30 с) мог не
            // успеть — bounce обязан опираться на живой clashOK, не на stale
            self.refreshClashCache(force: true)
            guard !self.clashOKLive else { return }
            // Находка 2 (ревью шага 5): прежний вотчдог требовал 10 ПОДРЯД
            // неудач — односэмплное подтверждение на огне дало бы bounce на
            // однократном таймауте API. Второй сэмпл через 2 с; gen-проверка
            // и здесь: условие распалось — отмена
            self.eventQ.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, gen == self.rejectGen,
                      self.mode != .off, self.runningBoxPid() != 0, self.tunUp() else { return }
                self.refreshClashCache(force: true)
                guard !self.clashOKLive else { return }
                self.applyQ.async {
                    guard self.mode != .off, self.runningBoxPid() != 0,
                        self.governor.tryFireBounce(at: Date()) else { return }
                    self.appliedStruct = ""
                    NSLog("awgapprouterd: ядро не признаёт секрет clash_api — перезапускаю ядро (bounce)")
                    _ = self.applyIntentLocked("bounce: ядро не признаёт секрет")
                }
                self.tickUrgent = true
                self.reschedule()
            }
        }
    }

    private func disarmReject() {
        rejectArmed = false
        rejectGen += 1
    }

    // MARK: - LR-27: PF_ROUTE-монитор (переходы tun — событием, а не опросом)

    /// socket(PF_ROUTE) читается и без root — но демон и так root. Ошибка
    /// открытия НЕ фатальна: деградируем на heartbeat (cap 5 с в reschedule,
    /// было 1 с до шага 5 — быстрее, но с 86к spawn/сутки; переходы tun
    /// теряют ускорение, не корректность). bind с фильтром darwin не
    /// принимает — фильтрация строгая по содержимому (matchesTun), иначе
    /// проснёмся на каждый DHCP.
    private func startRouteMonitor() {
        let fd = socket(AF_ROUTE, SOCK_RAW, 0)
        guard fd >= 0 else {
            NSLog("awgapprouterd: PF_ROUTE не открыт (errno %d) — переходы tun на heartbeat с cap 5 с", errno)
            return
        }
        routeFD = fd
        // G-12 (ревью LR-27): демон пачками спавнит детей (pfctl, kill) —
        // root'овский PF_ROUTE-сокет им не нужен; диспетчеру чтения — nonblock
        // (требование dispatch-источников, формальность честнее)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: eventQ)
        src.setEventHandler { [weak self] in self?.drainRouteSocket() }
        src.setCancelHandler { close(fd) }
        src.resume()
        routeSource = src
    }

    private func drainRouteSocket() {
        var buf = [UInt8](repeating: 0, count: 65_536)
        let n = read(routeFD, &buf, buf.count)
        guard n > 0 else { return }
        let data = Data(bytes: buf, count: n)
        // живой вектор парсера: touch etcDir/route-debug — и первые 24
        // сообщения (hex) упадут в root-only route-debug.log; снять настоящие
        // NEWADDR/DELADDR при первом же bounce и вшить в тесты вместо кроеных
        // по структурам (файл, не лог: NSLog-дампы Tahoe режет в <private>)
        if FileManager.default.fileExists(atPath: Paths.routeDebugGate) {
            if routeDump == nil {
                routeDump = DebugDump(path: Paths.routeDebugLog, budget: 32)
            }
            routeDump?.write("pfroute \(DebugDump.stamp()) exp=\(expectedAddr ?? "none") "
                             + DebugDump.hex(data))
        }
        let want = expectedAddr
        let events = RouteMessage.parse(data)
        if events.contains(where: { $0.matchesTun(expectedAddr: want) }) {
            // событие только УСКОРЯЕТ решение (лаг tun-перехода 1 с → доли
            // секунды); само решение — по-прежнему за tick()/tunUp().
            // force: и в off настоящее событие будит честный снимок (G-18)
            tickNow(force: true)
            return
        }
        // P-14: адрес любого интерфейса появился/исчез (кабель выдернули →
        // Wi-Fi) — повод пересмотреть отпечаток основной сети. Полный тик на
        // чужом адресном событии не поднимаем: он дорог (pfctl, lsof), а
        // DHCP-шторм гонял бы его без конца — пересчитываем только отпечаток
        // (один спавн route + getifaddrs). Троттл 2 с.
        guard events.contains(where: { $0.addresses != nil }) else { return }
        let now = Date()
        guard now.timeIntervalSince(lastNetworkWake) >= 2 else { return }
        lastNetworkWake = now
        // те же гарды, что в ветке tunUp() тика: без ядра и без tun отпечаток
        // ничего не решает (в .off ядро не трогаем вовсе)
        guard mode != .off, runningBoxPid() != 0, tunUp() else { return }
        evaluateNetworkFingerprint()
    }

    // MARK: - залипшие сокеты (kernel route cache)

    /// pid'ы защищённых приложений → selector-тег. Тот же матчинг, что и в
    /// конфиге: точный путь бинаря + (если включено) helper'ы из бандла.
    /// LR-27 шаг6: перепись процессов через libproc вместо спавна `ps`
    /// (стабильное API; root видит чужие процессы; proc_pidpath == ps comm
    /// по семантике — полный путь исполняемого). Сбой pidpath (гонка смерти) —
    /// пропускаем процесс, как и ps: пропущенный pid просто не попадёт в tally.
    private func appPidMap(_ apps: [AppRule]) -> [String: String] {
        let matches = apps.map {
            AppMatch(path: $0.path, bundlePath: $0.bundlePath,
                     includeChildren: $0.matchesChildren, pattern: $0.pattern)
        }
        guard !matches.isEmpty else { return [:] }
        var procs: [(pid: Int, path: String)] = []
        // P-18 (22.12): proc_listallpids возвращает ЧИСЛО pid'ов, а не байты.
        // Деление на размер элемента (G-10) на macOS 27 давало 121 из 484
        // заполненных ячеек — демон видел четверть процессов: счётчик
        // «напрямую / в туннеле» молчал нулями у Vivaldi (его помощник не
        // попадал в перепись), а killStickyDirect видел лишь четверть
        // залипших прямых сокетов. Буфер берём с запасом от числа процессов.
        let total = Int(proc_listallpids(nil, 0))
        var capacity = max(total + 64, 256)
        var pids = [pid_t](repeating: 0, count: capacity)
        let raw = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        if raw >= capacity {   // всплеск влез ровно впритык — один повтор вдвое
            capacity *= 2
            pids = [pid_t](repeating: 0, count: capacity)
            _ = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        }
        // заполненная часть буфера — по нулям в хвосте: чтение не зависит от
        // того, вернула ли функция число pid'ов или байты
        for pid in pids where pid > 0 {
            // PROC_PIDPATHINFO_MAXSIZE — макрос libproc.h в Swift не виден: 4096
            var pathBuf = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0, pathBuf[0] != 0 {
                procs.append((Int(pid), String(cString: pathBuf)))
            }
        }
        var map: [String: String] = [:]
        for (pid, idx) in PidMatcher.match(procs, apps: matches) {
            map[String(pid)] = ConfigBuilder.selectorTag(appIndex: idx)
        }
        return map
    }

    struct SockLine { let tag: String; let proto: String; let v6: Bool
        let lh: String; let lp: String; let rh: String; let rp: String }

    /// established-сокеты всех pid'ов одним прогоном lsof (LISTEN отброшен)
    private func appSocketLines(_ pidTag: [String: String]) -> [SockLine] {
        guard !pidTag.isEmpty else { return [] }
        let out = capture("/usr/sbin/lsof", ["-nP", "-i", "-sTCP:ESTABLISHED", "-a",
                                              "-p", pidTag.keys.joined(separator: ",")])
        var res: [SockLine] = []
        for line in out.split(separator: "\n").dropFirst() {
            let c = line.split(separator: " ", omittingEmptySubsequences: true)
            guard c.count >= 9 else { continue }
            guard let tag = pidTag[String(c[1])] else { continue }
            let name = String(c[8])
            guard name.contains("->") else { continue }
            let v6 = String(c[4]).contains("IPv6")
            // lsof печатает протокол отдельным столбцом NODE (TCP/UDP);
            // прежняя проверка "(UDP)" в строке на нашем lsof не срабатывала —
            // UDP-строки уезжали в "tcp" и после C-1 джойнились бы к чужому
            // ключу. Неизвестный протокол не считаем вовсе.
            let protoTok = String(c[7]).uppercased()
            let proto: String
            if protoTok.contains("UDP") { proto = "udp" }
            else if protoTok.contains("TCP") { proto = "tcp" }
            else { continue }
            let pair = name.split(separator: "->", maxSplits: 1)
            guard pair.count == 2,
                  let (lh, lp) = Self.splitAddrPort(String(pair[0])),
                  let (rh, rp) = Self.splitAddrPort(String(pair[1])) else { continue }
            res.append(SockLine(tag: tag, proto: proto, v6: v6,
                                lh: lh, lp: lp, rh: rh, rp: rp))
        }
        return res
    }

    /// lan/loopback/link-local — by design идут мимо ядра (роутер, печать,
    /// airplay): не считать их ни утечкой, ни туннелем
    static func isPrivateDest(_ rh: String) -> Bool {
        if rh.hasPrefix("192.168.") || rh.hasPrefix("10.") || rh.hasPrefix("127.")
            || rh.hasPrefix("169.254.") || rh.hasPrefix("fe80") || rh.hasPrefix("::1") { return true }
        if rh.hasPrefix("172."), let o2 = Int(rh.split(separator: ".")[1]) {
            return (16...31).contains(o2)
        }
        return false
    }

    /// сколько established-сокетов у каждого приложения через tun и мимо него.
    /// Выход берём из ядра (ClashEgress, LR-42), lsof-адрес — лишь fallback.
    /// Прямой сокет с адресом физ. интерфейса = залипший (kernel route cache) —
    /// починить нельзя, только показать и попросить рестарт приложения
    private func refreshConnCounts(desired: [String: String],
                                   clash: (ok: Bool, now: [String: String])) {
        // ревью C-3: метка ставится В ТОМ ЖЕ захвате, что проверка (как было
        // до LR-28) — иначе N publish-очередей одновременно проходят due и
        // спавнят N lsof по 8 с (шторм против бюджета шага 6). lsof — вне лока
        let due = connLock.withLock { () -> Bool in
            guard Date().timeIntervalSince(lastConnCheck) >= 2 else { return false }
            lastConnCheck = Date()
            return true
        }
        guard due else { return }
        let apps = loadApps()
        let tunIP = (expectedAddr ?? "").split(separator: "/").first.map(String.init) ?? ""
        // LR-42 (03.12): при живой защите bind ОДНОГО tun-интерфейса у всех
        // сокетов — эвристика `lh == tunIP` для direct-приложений врёт
        // систематически (curl выходил домашним IP, а сокет сидел на tun).
        // Настоящий выход берем у ядра: GET /connections, join ПО ПРОТОКОЛУ
        // И ЛОКАЛЬНОМУ концу сокета (proto|lh:lp == network|sourceIP:sourcePort,
        // F-1 + C-1), chains содержат «direct» ⇒ вывод наружу. Порядок:
        // сначала lsof (ВНЕ connLock, до 8 с), нет сокетов — никакого
        // HTTP-похода (F-10); clashRequest вне замка (RCVTIMEO 1 с, тот же
        // троттл 2 с). Молчащий API (responded == false) — tally ложится на
        // прежнюю эвристику; ответивший — отсутствие ключа означает «ядро
        // это соединение не несёт» (C-2: протухший idle-UDP-трекер).
        let pidTag = appPidMap(apps)             // перепись процессов — до lsof
        var lines: [ClashEgress.SockLine] = []
        for s in appSocketLines(pidTag) {   // lsof — ВНЕ connLock (до 8 с)
            if Self.isPrivateDest(s.rh) { continue }
            lines.append(.init(tag: s.tag, proto: s.proto,
                               lh: s.lh, lp: s.lp, rh: s.rh, rp: s.rp))
        }
        let egress = lines.isEmpty ? ClashEgress.Egress.silent
            : ClashEgress.egressMap(clashRequest("GET", "/connections", nil))
        // 11.12 (qBittorrent): сокета нет в карте ядра, а приложение
        // отправлено «Напрямую» — туннеля быть не может (ядро не туннелирует
        // то, чего не знает), локальный адрес tun IP при живой защите есть у
        // любого сокета. Набор тегов — тот же, по которому UI рисует строку
        // «напрямую по вашему выбору»: желаемый выбор или фактический (пока
        // API отвечает).
        var directTags = Set(desired.compactMap { $0.value == "direct" ? $0.key : nil })
        if clash.ok {
            directTags.formUnion(clash.now.compactMap { $0.value == "direct" ? $0.key : nil })
        }
        let counts = ClashEgress.tally(lines, egress: egress.bySocket, tunIP: tunIP,
                                       directTags: directTags,
                                       apiResponded: egress.responded)
        connLock.lock(); connCounts = counts; connLock.unlock()
        logConnCounts(lines: lines, egress: egress, counts: counts,
                      tunIP: tunIP, pids: pidTag.count)
    }

    /// P-18 (22.12): счётчик «напрямую / в туннеле» молчал нулями.
    /// Живой случай: у Vivaldi 13 установленных сокетов на адресе tun, ядро
    /// видит их в `/connections` (`chains=['awg-1','srv-1','app-2']`), а
    /// счётчик показывал 0/0 — и ни одной строки в логе: сокет, не найденный
    /// в карте ядра при ответившем API, выбрасывается из подсчёта молча
    /// (`counted = false`). Печатаем срез конвейера: сколько процессов
    /// сопоставлено, сколько сокетов дошло, сколько не нашли ключа, ответил
    /// ли API, плюс примеры ключей с обеих сторон. Строка меняется — сразу,
    /// держится — раз в 60 с.
    private func logConnCounts(lines: [ClashEgress.SockLine],
                               egress: ClashEgress.Egress,
                               counts: [String: (direct: Int, tun: Int)],
                               tunIP: String, pids: Int) {
        let unmatched = lines.filter {
            egress.bySocket[ClashEgress.socketKey(proto: $0.proto, lh: $0.lh, lp: $0.lp)] == nil
        }
        // подозрительно: сокет без ключа в ответившей карте ядра или API молчит
        // при живых сокетах. Здоровый конвейер молчит. F-4 (ревью 23.12):
        // «pids == 0» как сигнал убран — при настроенных, но закрытых
        // приложениях это штатное состояние (сокетов ведь нет), а реальный
        // P-18-класс (часть pid'ов не переписана) ловится unmatched-веткой:
        // сокет lsof даёт, ключа в карте нет.
        let suspicious = !unmatched.isEmpty || (!lines.isEmpty && !egress.responded)
        guard suspicious else { return }
        let now = Date()
        guard now.timeIntervalSince(lastConnDiagAt) >= 60 else { return }
        lastConnDiagAt = now
        NSLog("awgapprouterd: счётчик соединений: процессов %d · сокетов %d · "
              + "без ключа в карте %d · API %@ (ключей %d) · tunIP %@",
              pids, lines.count, unmatched.count,
              egress.responded ? "ответил" : "молчит",
              egress.bySocket.count, tunIP.isEmpty ? "—" : tunIP)
        if let s = unmatched.first {
            NSLog("awgapprouterd: счётчик: сокет без ключа — %@|%@:%@ (тег %@, lh==tunIP: %@, назначение %@:%@)",
                  s.proto, s.lh, s.lp, s.tag, s.lh == tunIP ? "да" : "нет", s.rh, s.rp)
        }
        if let k = egress.bySocket.keys.sorted().first {
            NSLog("awgapprouterd: счётчик: пример ключа ядра — %@", k)
        }
        let tags = counts.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.direct)/\($0.value.tun)" }
            .joined(separator: " ")
        NSLog("awgapprouterd: счётчик: итог — %@", tags.isEmpty ? "пусто" : tags)
    }

    /// macОС кэширует маршрут в pcb established-сокета: смена селектора и
    /// DELETE /connections до «залипших» прямых сокетов не достают (они вне
    /// tun, ядро их не видит) — прямые keep-alive продолжают прокачивать трафик
    /// мимо block/seal. Рвём pf-кортежами: TCP → return-rst (приложение
    /// прозрачно переоткроется через tun), UDP → drop. Проверено: убивает
    /// основную массу залипших (94→52 за минуту); остаток — бейдж «⚠».
    /// Только по событию и не чаще раза в 8 с — иначе прошлый вариант
    /// превращался в spam pf-перезагрузок каждые 3 секунды.
    private func killStickyDirect() {
        resetQueue.async {
            guard !self.resetInFlight else { return }
            guard Date().timeIntervalSince(self.lastResetAt) >= 8 else { return }
            self.resetInFlight = true
            self.lastResetAt = Date()
            defer { self.resetInFlight = false }
            var apps = self.loadApps()
            let tunIP = (self.expectedAddr ?? "").split(separator: "/").first.map(String.init) ?? ""
            let pidTag = self.appPidMap(apps)
            guard !pidTag.isEmpty else { return }
            var rules: [String] = []
            var seen = Set<String>()
            for s in self.appSocketLines(pidTag) {
                // tun-сокет — ядро управляет им сам (DELETE /connections)
                if !tunIP.isEmpty && s.lh == tunIP { continue }
                if Self.isPrivateDest(s.rh) { continue }   // LAN/airplay/DNS роутера — штатно мимо tun
                let tuple = "\(s.proto)|\(s.lh)|\(s.lp)|\(s.rh)|\(s.rp)"
                guard seen.insert(tuple).inserted else { continue }
                let action = s.proto == "tcp" ? "block return-rst" : "block drop"
                rules.append("\(action) out quick proto \(s.proto) from \(s.lh) port \(s.lp) to \(s.rh) port \(s.rp)")
                if rules.count >= 400 { break }
            }
            let hasRules = !rules.isEmpty
            if hasRules, !PFFirewall.loadTemp(rules.joined(separator: "\n")) {
                NSLog("awgapprouterd: socket-reset: pf не принял правила (\(rules.count))")
                return
            }
            // ПОРЯДОК КРИТИЧЕН (debug-sticky v2): pf матчит established-пакеты
            // по state ДО правил — killStates обязан быть ПОСЛЕ загрузки block
            PFFirewall.killStates()
            if hasRules {
                NSLog("awgapprouterd: socket-reset: \(rules.count) direct-потоков, pids=\(pidTag.count)")
                Thread.sleep(forTimeInterval: 2)
            }
            // откат: вернуть актуальный режим (seal, если tun снова умер).
            // ГЕННАДИЙ C-6 (единственный sync-hop чужой очереди → applyQ, и
            // он же единственная очередь с Thread.sleep): ДИСЦИПЛИНА — путь
            // applyQ НИКОГДА не должен sync-ждёт resetQueue (все его выходы в
            // resetQueue — async). Нарушение = классический взаимный sync
            let sealedNow = self.applyQ.sync { self.sealed }
            if sealedNow, let rules = self.emergencyRules {
                _ = PFFirewall.seal(emergencyRules: rules)
            } else {
                PFFirewall.unseal()
            }
        }
    }

    /// "1.2.3.4:5678" / "[::1]:53" → (host, port)
    private static func splitAddrPort(_ s: String) -> (String, String)? {
        guard let colon = s.lastIndex(of: ":") else { return nil }
        let host = String(s[s.startIndex..<colon]).replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
        let port = String(s[s.index(after: colon)...])
        guard !host.isEmpty, !port.isEmpty else { return nil }
        return (host, port)
    }

    /// D-19 (диагностика 08.12): сбой спавна раньше был невидим (capture
    /// глушил throw в ""), и месяцы выглядел как «пустой вывод утилиты».
    /// Лог один раз на причину — тик 1 Гц не должен печатать мусор.
    private static let noteLock = NSLock()
        private static var notedKeys = Set<String>()
    static func noteOnce(_ key: String, _ msg: String) {
        noteLock.lock(); defer { noteLock.unlock() }
        guard !notedKeys.contains(key) else { return }
        notedKeys.insert(key)
        NSLog("awgapprouterd: %@", msg)
    }

    /// F-9 (ревью 23.12): сброс ключа noteOnce, когда событие реально
    /// повторимо по природе (потеря сети → возврат → потеря). Без этого
    /// «net-route-lost» печатался один раз за аптайм демона.
    static func noteReset(_ key: String) {
        noteLock.lock(); defer { noteLock.unlock() }
        notedKeys.remove(key)
    }

    /// X-4 (аудит 05.12) + F-01 (прогон №14): единая эскалация вотчдога
    /// всех спавнов (capture, pfctl, scutil, route, box check): SIGTERM
    /// через 8 с, SIGKILL ещё через 3 с. Прежний terminate() не лечил ребёнка,
    /// игнорирующего SIGTERM: readDataToEndOfFile вис навечно, вешая
    /// вызвавшую очередь — ровно то, чему вотчдог и мешает. D-state не
    /// лечится ничем, но ordinary-игнор SIGTERM — закрывается.
    static func armSpawnWatchdog(_ p: Process, termAfter: TimeInterval = 8,
                                 killAfter: TimeInterval = 3) {
        DispatchQueue.global().asyncAfter(deadline: .now() + termAfter) {
            guard p.isRunning else { return }
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + killAfter) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
    }

    /// Выполнить утилиту, вернуть stdout. СНАЧАЛА readDataToEndOfFile,
    /// ПОТОМ waitUntilExit: если наоборот — при выводе >64 КБ (pipe buffer)
    /// ребёнок блокируется на write, родитель на wait — взаимная блокировка
    /// (именно так boot вешался на `ps -axo`: 78 КБ вывода, XPC не отпускался).
    /// Watchdog 8 с — зависший lsof не должен вешать тик/загрузку.
    /// internal (LR-32): DiagnosticsExport переиспользует ту же дисциплину.
    func capture(_ exe: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            // D-19: ENOENT (утилиты нет по пути) теперь ВИДЕН в логе один
            // раз на путь, а не маскируется под «утилита выдала пусто»
            // RD15-05 (прогон №15): ключ — путь+код errno, иначе первая
            // транзитная EAGAIN на exe навсегда глушит поздний честный ENOENT
            Self.noteOnce("spawn:\(exe):\((error as NSError).code)",
                          "спавн \(exe) невозможен: \(error.localizedDescription) "
                          + "— проверьте путь (SystemTool-кандидаты)")
            return ""
        }
        Self.armSpawnWatchdog(p)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        // macOS-26 Foundation НЕ закрывает fd'ы Pipe при выходе ребёнка —
        // практически +1 fd на каждый спавн, за час тиков EMFILE (errno 24)
        // и отказ записи конфига (залипание GUI-кнопок, 28.11 03:49). Явно:
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func tick(forced: Bool = false, probeOnly: Bool = false) {
        if !probeOnly { lastFullTick = Date() }
        lock.lock()
        let m = mode
        lock.unlock()
        // LR-27 шаг2: в off computeState был чистой «полупустой» работой —
        // всё видимое в off меняют только XPC-команды, а они публикуют сами
        // (publishNow на каждой мутации), GUI-подключению снимок отдаёт
        // status() (pull тоже publishIfChanged). Поллинг в off — ноль.
        // G-18 (ревью LR-27): заморозка — только против БУДИЛЬНИКА.
        // Настоящее событие (ядро умерло, tun упал, box подняли руками)
        // обязано обновить снимок и в off: иначе boxRunning залипает в GUI
        // stale до следующей XPC-мутации/переподключения.
        guard m != .off else {
            if forced { publishIfChanged() }
            // 21.12: в off ядра нет и рестарта не будет — сообщение связности
            // («туннель не оживает — перезапускаю») снимаем, иначе оно
            // залипает в статусе выключенной защиты навсегда
            clearConnectivityNotice(StaleError.clearedWhenNoRestartPending,
                                    "защита выключена")
            // Г-2 (гейт 1.5.0): в .off tun мёртв — снять host-route резолверов
            // и сбросить lastTunUp СРАЗУ: kernel унесёт маршруты с интерфейсом,
            // но applied-срез и залипший lastTunUp лишили бы up-ребро силы
            // (force-sync и P-7-флеш пропустились бы до гонки с tickNow)
            if lastTunUp {
                lastTunUp = false
                ResolverRouteKeeper.sync(tunUp: false, force: true, tunName: nil,
                                         endpoints: [], scutil: { "" })
            }
            // P-12: защиту выключили — перехват DNS снимаем (сброс кэша, если
            // правила реально ушли). F-2 (ревью PR #1): вызов ВНЕ `lastTunUp` —
            // снятие могло не удаться (pf отклонил откат), и тогда его повторяет
            // каждый тик, а не один раз на переходе; при пустом applied вызов
            // ничего не стоит (pfctl не спавнится).
            // R-3: бот мог не суметь снять остатки перехвата прошлой жизни —
            // повторяем, пока правила не уйдут из pf (no-op, когда снимать нечего)
            let staleSettled = DNSRedirectKeeper.retryStaleDrop()
            if DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                      tunAddress: nil, scutil: { "" }) {
                flushSystemDNSCache()
                removalRetryAttempts = 0
            } else if DNSRedirectKeeper.removalPending || !staleSettled {
                // F-2: правила остались в pf, а в .off тик по таблице раз в
                // 300 с — столько DNS машины уходил бы в мёртвый tun.
                // R-1: пауза повтора растёт, серию сбрасывает успех.
                scheduleRemovalRetry()
            } else {
                removalRetryAttempts = 0
            }
            return
        }
        // P-17: лёгкий тик под пробу связности — только зонд и публикация
        // снимка. Тяжёлые гейты (pf, route, lsof, DNS-киперы) исполняет полный
        // тик по своему расписанию; если tun лежит или ядра нет — полный тик.
        if probeOnly, tunUp(), runningBoxPid() != 0 {
            // снимок выбора селекторов — свежий: список in-use эндпоинтов
            // берётся из него, а полный тик обновляет его раз в 30 с
            refreshClashCache(force: true)
            checkCoreConnectivity()
            publishIfChanged()
            return
        }
        if tunUp() {
            disarmMismatch()   // tun наш — watchdog не нужен (бывш. tunMismatch = 0)
            if !lastTunUp {
                // tun ТОЛЬКО что поднялся (включили защиту/реанимация): pf-состояния,
                // прибитые к en0 пока tun не было, — прямая дыра в защите (даже в
                // тюрьме: залипшие сессии дотекают мимо ядра). Рвём их сразу.
                lastTunUp = true
                governor.tunCameUp(at: Date())   // backoffbounce/crash — снова к базе
                PFFirewall.killStates()
                killStickyDirect()
                // P-0: tun поднялся — резолверы машины обязаны пойти через
                // ядро (иначе dns-роли мёртвы для LAN-резолверов, прогон №11)
                ResolverRouteKeeper.sync(tunUp: true, force: true,
                                         tunName: tunName(),
                                         endpoints: endpointIPs(),
                                         scutil: scutilDNSText)
                // P-12: tun поднялся — уводим DNS mDNSResponder в tun правилом pf
                // (дальше идёт общий P-7-флеш: mDNSResponder перечитает конфиг)
                DNSRedirectKeeper.sync(active: dnsInterceptOn, force: true,
                                       tunName: tunName(), tunAddress: tunAddressIP(),
                                       scutil: scutilDNSText,
                                       routeInterface: { [weak self] in
                                           self?.defaultRouteInterface()
                                       })
                // P-7: окно тюн-дауна могло напоить mDNSResponder отказами/
                // отравой (hijack в это время не работает) — сбрасываем
                // системный DNS-кэш, иначе приложения ещё TTL будут жить
                // на закэшированном мимо туннеля ответе
                flushSystemDNSCache()
            }
            // индикатор — ядро, не память: блок мог остаться после рестарта
            // демона (наш флаг тогда чист), а интернет лежать
            if sealed || PFFirewall.isSealed() {
                PFFirewall.unseal()
                sealed = false
                NSLog("awgapprouterd: tun есть — аварийный блок СНЯТ")
                PFFirewall.killStates()   // после снятия блока — тот же редирект трафика
                killStickyDirect()
                flushSystemDNSCache()   // P-7: под seal туннельные роли молчали
            }
            recheckEndpointDNS()
            // P-14: ядро держит сокеты на прежней сети — смена основного
            // интерфейса/адреса машины требует рестарта ядра; кроме того,
            // tun может стоять при мёртвом прямом трафике ядра
            checkNetworkChange()
            checkCoreConnectivity()
            // v21: детектор fake-IP роутера (фича 1) — рядом с зондами P-14/15,
            // решение пишется в снимок (предупреждение у «Остальной трафик»)
            checkRouterFakeIP()
            // P-0: резолверы меняются с DHCP/сетью — освежаем план с троттлом
            // 60 с внутри Keeper'а (scutil спавнится только после троттла)
            ResolverRouteKeeper.sync(tunUp: true, force: false,
                                     tunName: tunName(),
                                     endpoints: endpointIPs(),
                                     scutil: scutilDNSText)
            // P-12: смена сети/DHCP/интерфейса — освежаем правила перехвата;
            // кэш сбрасываем только если состояние реально изменилось.
            // v21: под галочкой перехвата — при выключенном флаге sync(active:false)
            // снимает остатки правил (no-op, когда применять нечего)
            let redirected = DNSRedirectKeeper.sync(
                active: dnsInterceptOn, force: false,
                tunName: tunName(), tunAddress: tunAddressIP(),
                scutil: scutilDNSText,
                routeInterface: { [weak self] in self?.defaultRouteInterface() })
            if redirected { flushSystemDNSCache() }
            // R-1: защита снова включена и tun жив — серия неудач снятия
            // относится к прошлому эпизоду, следующий отказ считаем с нуля
            removalRetryAttempts = 0
        } else {
            // tun мёртв: индикаторы серверов больше не доверять
            if lastTunUp {
                // P-0: tun умер — host-route резолверов снять НЕМЕДЛЕННО,
                // иначе резолв машины уйдёт в исчезнувший utun целиком
                ResolverRouteKeeper.sync(tunUp: false, force: true,
                                         tunName: nil, endpoints: [],
                                         scutil: { "" })
            }
            // P-12: tun умер — перехват DNS снимаем СРАЗУ, иначе DNS машины
            // ушёл бы в исчезнувший интерфейс. F-2 (ревью PR #1): вызов ВНЕ
            // `lastTunUp` — неудачное снятие повторяется каждым тиком (в этом
            // состоянии он раз в 5 с), пока правила реально не уйдут из pf
            // (см. .off-ветку выше).
            if DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                      tunAddress: nil, scutil: { "" }) { flushSystemDNSCache() }
            // R-1: серию неудач забываем, как только снимать нечего
            // (внеочередной повтор нужен только в .off)
            if !DNSRedirectKeeper.removalPending { removalRetryAttempts = 0 }
            lastTunUp = false
            // D-9 (аудит 05.12): см. рестарт-ветку — инвалидация обязана
            // убивать и in-flight ответы, иначе stale actual виден тик-два
            clashLock.lock(); clashFetchGen += 1
            clashNowStorage = [:]; clashOKStorage = false; clashLock.unlock()
            // ядро живо, но tun не соответствует конфигу (осиротевший box со старым
            // конфигом пережил bootout) — bounce, иначе seal навсегда. Шаг 5:
            // вместо счётчика тиков — one-shot watchdog «продержалось 3 с»
            // (тот же темп, что прежние 3 тика при 1 Гц; governor с экспоненциальным
            // backoff и фильтром ложных срабатываний — как был). Box мёртв —
            // отмена: ритм за restartIfThrottled.
            if runningBoxPid() != 0 { armMismatch() } else { disarmMismatch() }
            // N-1 (ревью прогон №14): tun мог упасть ЗАКОННО — пока этот тик
            // исполнял спавны, applyQ отработал queued off (D-7/F-02 пишут
            // mode в очереди). Действовать по входу-старому значило: seal
            // вернул бы WAN-блок после «Выключить полностью» (интернет лёг),
            // а restartIfThrottled поднял бы ядро вопреки выключению — и в
            // .off тик сюда больше не заходит, залипло бы до ручного цикла.
            // Перечитываем mode под lock; off — только Г-2-тимвдаун, как на
            // входе тика.
            lock.lock(); let stillProtected = ApplyGate.mayTouchCore(mode); lock.unlock()
            guard stillProtected else {
                if lastTunUp {
                    lastTunUp = false
                    ResolverRouteKeeper.sync(tunUp: false, force: true, tunName: nil,
                                             endpoints: [], scutil: { "" })
                    if DNSRedirectKeeper.sync(active: false, force: true, tunName: nil,
                                              tunAddress: nil, scutil: { "" }) { flushSystemDNSCache() }
                }
                publishIfChanged()
                return
            }
            // tun мёртв: seal + реанимация
            if sealed && !PFFirewall.isSealed() {
                if let rules = emergencyRules, PFFirewall.seal(emergencyRules: rules) {
                    NSLog("awgapprouterd: block перезагружен (его кто-то стёр)")
                }
            } else if !sealed {
                if let rules = emergencyRules, PFFirewall.seal(emergencyRules: rules) {
                    sealed = true
                    NSLog("awgapprouterd: tun исчез — WAN запечатан (LAN/DHCP/mDNS/endpoint жив)")
                } else {
                    NSLog("awgapprouterd: !! не удалось загрузить аварийный блок")
                }
            }
            // туннель лежит: IP эндпоинтов мог смениться (динамический DNS) — раз в
            // минуту перерезолвливаем и перезаливаем конфиг + pf-блок, иначе блок
            // отрежет новый адрес ядра и мы останемся запечатаны навсегда
            refreshEndpointAddrsIfNeeded()
            restartIfThrottled()
        }
        refreshClashCache(force: Date() < clashLock.withLock { clashUrgentUntilStorage })
        // watchdog «ядро-зомби по секрету» (v1.0.7): ядро живо, tun стоит, а
        // clash_api упорно не принимает наш секрет (типично: ядро v1.0.5 с
        // публичным секретом пережило апгрейд демона на v1.0.6 со случайным).
        // Без этого такое состояние стабильно вечно: трафик по-старому,
        // команды — впустую. Шаг 5: вместо ~10 тиков цикла — one-shot на 10 с
        // (та же абсолютная пауза; условие распалось — отмена, см. disarm).
        if clashOKLive || runningBoxPid() == 0 || !tunUp() {
            disarmReject()
        } else {
            armReject()
        }
        publishIfChanged()
    }

    private func refreshEndpointAddrsIfNeeded() {
        guard Date().timeIntervalSince(lastAddrRefresh) > 60 else { return }
        lastAddrRefresh = Date()
        EndpointResolver.flush()
        applyQ.async { _ = self.applyIntentLocked("tun down: перечитать IP эндпоинтов") }
        if sealed, let rules = try? String(contentsOfFile: Paths.pfEmergency, encoding: .utf8) {
            _ = PFFirewall.seal(emergencyRules: rules)   // обновить IP в блоке
        }
    }

    /// раз в 5 мин сверяем IP эндпоинтов с DNS: у хостингов адреса меняются,
    /// а в конфиг записан IP (ядро хосты не варит) — иначе туннель тихо умрёт
    private func recheckEndpointDNS() {
        guard Date().timeIntervalSince(dnsCheckTime) > 300 else { return }
        dnsCheckTime = Date()
        let used = usedLock.withLock { usedIPs }   // снимок: пишет applyQ из regenerateConfig
        for spec in loadServers() where spec.enabled {
            guard let p = try? spec.profile() else { continue }
            let host = p.endpointHost
            guard !host.isEmpty else { continue }
            guard let ip = EndpointResolver.address(for: host) else { continue }
            if used[spec.id] != ip {
                NSLog("awgapprouterd: %@ сменил IP: %@ → %@ — переподключаю",
                    spec.id, used[spec.id] ?? "—", ip)
                applyQ.async { _ = self.applyIntentLocked("DNS эндпоинта сменился") }
                return
            }
        }
    }

    // MARK: - clash-api: живость urltest и фактический выбор selector'ов

    private func refreshClashCache(force: Bool) {
        clashLock.lock()
        if !force, Date().timeIntervalSince(clashCacheTimeStorage) < 2 {
            clashLock.unlock()
            return
        }
        // ревью C-2: метку ставим ДО I/O (как было до LR-28) — иначе каждый
        // concurrent publish-путь гонит свой GET, пока один висит. Поколение:
        // поздний ответ на РАННИЙ запрос обязан быть выброшен, а не затереть
        // свежий ok=true ложным ok=false (фантомный bounce на сэмплах armReject)
        clashCacheTimeStorage = Date()
        clashFetchGen += 1
        let gen = clashFetchGen
        clashLock.unlock()
        // HTTP по петле — ВНЕ clashLock (leaf-дисциплина: под ним нет I/O)
        guard let body = clashRequest("GET", "/proxies", nil),
              let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxies = obj["proxies"] as? [String: Any] else {
            clashLock.lock()
            if gen == clashFetchGen { clashOKStorage = false }   // протух — решит чужой свежий ответ
            clashLock.unlock()
            return
        }
        var parsed: [String: String] = [:]
        for (tag, v) in proxies {
            // srv-* (живость urltest), app-*/list-* (маршрут сущности),
            // sel-ai/sel-global (страховка/остальной трафик). Раньше list-*
            // и sel-global сюда не попадали — их actual в снимке был вечно
            // "", GUI рисовал «ждём туннель…», а applySelectionsLocked
            // перетыкал их PUT'ом на каждый проход (clashNow не совпадал
            // никогда)
            guard tag.hasPrefix("srv-") || tag.hasPrefix("app-")
                    || tag.hasPrefix("list-")
                    || tag == ConfigBuilder.aiSelector
                    || tag == ConfigBuilder.globalSelector else { continue }
            // urltest/selector: now непустой = избрал участника (жив / выбран)
            if let d = v as? [String: Any], let nowValue = d["now"] as? String {
                parsed[tag] = nowValue
            }
        }
        clashLock.lock()
        if gen == clashFetchGen {
            clashOKStorage = true
            // мержим, не перезатирая цельный словарь: параллельный
            // clashNowWrite (PUT-подтверждение с applyQ) старше ответа, но
            // свежее его снимка — прежнее поведение тоже не трогало чужие ключи
            for (tag, nowValue) in parsed { clashNowStorage[tag] = nowValue }
        }
        clashLock.unlock()
    }

    /// LR-49: держит ли НАШ box LISTEN на clash-порту (скан fd-ов процесса
    /// через libproc). Да — connect() ядром гарантированно приведёт к нему:
    /// второй bind на порт без SO_REUSEPORT (Go его не включает) даёт
    /// EADDRINUSE, т.е. слушатель на порту ровно один. Нет — секрет не шлём
    /// (чужак в окно рестарта; вызывающий увидит «API недоступен» — штатный
    /// bounce-путь). Pure-сравнение фактов — ClashPeer.ownsListener (Kit).
    private func boxHoldsClashListener(port: UInt16) -> Bool {
        let pid = Int32(runningBoxPid())
        guard pid > 0 else { return false }
        let now = Date()
        clashGateLock.lock()
        if clashGateCache.pid == Int(pid), clashGateCache.port == port,
           clashGateCache.until > now {
            clashGateLock.unlock()
            return true
        }
        clashGateLock.unlock()
        // G-7 (ревью партии 1): якорь доверия — путь бинаря, а не только
        // «отслеживаемый» pid: декой, подобранный на boot по pgrep -x, стал
        // бы «нашим» для гейта; совпадение пути с Paths.boxBinary отсекает
        // самозванцев (демон root, box наш — proc_pidpath доступен всегда)
        var pathBuf = [CChar](repeating: 0, count: 1024)
        guard proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0,
              String(cString: pathBuf) == Paths.boxBinary else { return false }
        var facts: [ClashPeer.SocketFact] = []
        let n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard n > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(),
                                count: max(1, Int(n) / stride))   // G-10: байты → элементы
        let m = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, n)
        guard m > 0 else { return false }
        for i in 0..<max(1, Int(m) / stride) {
            guard fds[i].proc_fdtype == Int32(PROX_FDTYPE_SOCKET) else { continue }
            var si = socket_fdinfo()
            let r = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO,
                                   &si, Int32(MemoryLayout<socket_fdinfo>.size))
            guard r > 0, si.psi.soi_type == Int32(SOCK_STREAM) else { continue }
            facts.append(.init(isTCP: true,
                               isListening: si.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN),
                               localPortBigEndian: UInt16(truncatingIfNeeded: si.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)))
        }
        let ok = ClashPeer.ownsListener(facts, port: port)
        clashGateLock.lock()
        clashGateCache = ok ? (Int(pid), port, now.addingTimeInterval(1)) : (0, 0, .distantPast)
        clashGateLock.unlock()
        return ok
    }

    /// HTTP GET/PUT поверх TCP-петли clash_api (127.0.0.1:39080 + Bearer-секрет).
    /// PUT /proxies/<selector> {"name":"srv-1"} — горячее переключение (204).
    /// LR-32: internal вход в clash-API для диагностики (сам clashRequest —
    /// файловый private; секретный путь защищён гейтом LR-49 внутри него).
    /// recvTimeout — штатный ответ ядра приходит за <1 с; delay-зонду ядро
    /// само даёт до 4 с (timeout=4000), ждём дольше, иначе ложный FAIL
    func clashAPIGet(_ path: String, recvTimeout: Int = 1) -> String? {
        clashRequest("GET", path, nil, recvTimeout: recvTimeout)
    }

    /// P-15 (21.12): результат обращения к clash API С причиной отказа. Раньше
    /// любой не-200 молча превращался в nil, и «delay-тест не прошёл» (503)
    /// было не отличить от «API не отвечает вовсе» — диагностика P-15 на этом
    /// врала (живой разбор 21.12).
    enum ClashResult {
        case ok(String)             // 200/204 + декодированное тело
        case http(Int, String)      // другой статус; тело — как есть
        case unreachable            // connect не удался (порт не слушает)
        case gateBlocked            // LR-49: порт держит не наш box
        case timeout                // ответ не пришёл за recvTimeout
        case malformed              // в ответе нет заголовков / тело не декодировалось
    }

    private func clashRequest(_ method: String, _ path: String, _ body: String?,
                              recvTimeout: Int = 1) -> String? {
        if case .ok(let b) = clashRequestDetailed(method, path, body, recvTimeout: recvTimeout) {
            return b
        }
        return nil
    }

    private func clashRequestDetailed(_ method: String, _ path: String, _ body: String?,
                                      recvTimeout: Int = 1) -> ClashResult {
        let parts = ConfigBuilder.clashAPI.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else { return .unreachable }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unreachable }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let connected = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return .unreachable }
        // LR-49: секрет — только убедившись, что LISTEN порта держит НАШ box
        // (скан fd-ов ядра через libproc; LOCAL_PEERPID на TCP не работает —
        // EPROTONOSUPPORT, замерено). ≤1 с кэш: connect уже установлен на
        // конкретный pcb, окно пересечения пренебрежимо против цены скана
        guard boxHoldsClashListener(port: port) else {
            // G-8 (ревью): без varargs-%d для Int — строка целиком (pid и так
            // виден в соседних строках лога, а TOCTOU-перевызов только врал бы)
            NSLog("awgapprouterd: !! на clash-порту нет нашего box — секрет не отправляю")
            return .gateBlocked
        }
        var tv = timeval(tv_sec: recvTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let bodyData = body.map { Data($0.utf8) }
        var req = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
            + "Authorization: Bearer \(apiSecretFile())\r\nConnection: close\r\n"
        if let b = bodyData {
            req += "Content-Type: application/json\r\nContent-Length: \(b.count)\r\n\r\n"
        } else {
            req += "\r\n"
        }
        req.withCString { _ = send(fd, $0, strlen($0), 0) }
        if let b = bodyData { _ = b.withUnsafeBytes { send(fd, $0.baseAddress!, b.count, 0) } }
        var resp = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        var timedOut = false
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 { resp.append(contentsOf: buf[..<n]); continue }
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK { timedOut = true }
            break
        }
        guard let range = resp.range(of: Data("\r\n\r\n".utf8)) else {
            return timedOut ? .timeout : .malformed
        }
        let head = String(data: resp[..<range.lowerBound], encoding: .utf8) ?? ""
        let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let status = Int(firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "") ?? 0
        // LR-42 (03.12): Go отдаёт большие streaming-ответы chunked без
        // Content-Length (GET /connections на 30+ соединениях) — сырое тело
        // не JSON, нужен декдер, иначе egressMap молча пустеет
        guard let decoded = ClashHTTP.decodeBody(head: head, resp[range.upperBound...]) else {
            return .malformed
        }
        // PUT отвечает 204 без тела — это успех
        guard status == 200 || status == 204 else { return .http(status, decoded) }
        return .ok(decoded)
    }

    // MARK: - box-процесс

    private func startBoxIfDead() {
        lock.lock(); defer { lock.unlock() }
        guard ApplyGate.mayTouchCore(mode) else { return }   // N-1 (прогон №14): off не будит ядро ни откуда
        guard box == nil, runningBoxPid() == 0 else { return }
        lastStart = Date()
        launchBoxLocked()
    }

    private func restartIfThrottled() {
        lock.lock(); defer { lock.unlock() }
        guard ApplyGate.mayTouchCore(mode) else { return }   // N-1 (прогон №14)
        guard !applyRestartInFlight else { return }   // P-16: рестарт идёт — старт за apply
        guard box == nil, runningBoxPid() == 0 else { return }
        // было: каждые 5 с до бесконечности — краш-петля битого конфига
        // долбила ядро; теперь 5 → 10 → 20 → … 60 с, сброс при oживлении tun
        let nowD = Date()
        guard governor.tryFireCrashRestart(at: nowD) else { return }   // K-9
        NSLog("awgapprouterd: box мёртв — рестарт")
        lastStart = nowD
        launchBoxLocked()
    }

    private func launchBoxLocked() {
        // Q-5 (ревью PR #1): здоровье эндпоинтов прежнего поколения ядра
        // сбрасываем — до первой пробы нового иконка показывала бы чужое.
        endpointLock.lock(); endpointHealth = [:]; endpointLock.unlock()
        routerFakeIPClear()   // v21: вердикт детектора относится к прежнему ядру
        // P-14: поколение ядра — всё, что приедет от предшественника с
        // опозданием, уже не наш отчёт (см. noteBoxStop).
        boxGen += 1
        probeEpoch += 1   // R-2: проба, начатая до старта ядра, — не наша
        let gen = boxGen
        // P-14: нечистое снятие предшественника — стор сбрасываем ДО старта
        // (иначе пул откатится и раздаст занятые адреса чужим доменам).
        if let kind = storeDirty {
            storeDirty = nil
            let r = FakeIPCache.delete()
            NSLog("awgapprouterd: P-14: %@ — стор fake-IP сброшен перед стартом ядра (%@)",
                  FakeIPCacheReset.storeResetNote(kind),
                  r.existed ? "файл удалён" : "файла не было")
        }
        // P-12: кэш fakeip-стора проверяем ПЕРЕД стартом ядра (битый файл =
        // FATAL на старте). Три сисколла — не тяжёлая гигиена, под lock можно.
        FakeIPCache.prepare(allowDelete: true)
        // LR-40: box crash-loop (FATAL на плохом конфиге) крутит этот путь
        // без перезапуска демона — колпак на каждом старте. R2-6 (прогон №2):
        // НЕ делать I/O под lock — scheduleHygiene только бросает задачу на
        // свою сериальную очередь, файловая работа пойдёт без всех лока
        scheduleHygiene(force: true)
        // вывод ядра — надёжно: sh exec с >> (FileHandle из-под launchd не долетал,
        // а FATAL без лога — не диагностика)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "exec " + Paths.boxBinary + " run -c " + Paths.configJSON
                      + " >> " + Paths.boxLog + " 2>&1"]
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            // LR-41: плановое снятие предшественника — не падение; строка
            // и lastError различаются (иначе лог-оракул врёт читателю)
            let planned = self.consumePlannedKill(Int(proc.processIdentifier))
            let note = BoxExit.describe(rc: proc.terminationStatus, planned: planned)
            self.lock.lock()
            if self.box === proc { self.box = nil }
            if note.isFailure {
                self.lastError = "box exited rc=\(proc.terminationStatus)"
            }
            self.lock.unlock()
            self.pidLock.lock()
            if self.trackedBoxPid == Int(proc.processIdentifier) { self.trackedBoxPid = 0 }
            self.pidLock.unlock()
            // P-14: нечистый выход — стор fake-IP сбросить перед следующим
            // стартом. Поколение: хендлер предшественника, приехавший с
            // опозданием, стор не пачкает — его выход уже классифицирован
            // в terminateBox.
            self.noteBoxStop(BoxExit.classify(
                uncaughtSignal: proc.terminationReason == .uncaughtSignal,
                status: proc.terminationStatus), generation: gen)
            NSLog("awgapprouterd: %@", note.log)
            // LR-27: смерть ядра — событие; тик не ждут секунду (реанимация
            // внутри тика тот же, дедуплицированный). force — снимок обязан
            // обновиться и в off (G-18: boxRunning не должна залипать)
            self.tickNow(force: true)
        }
        do {
            try p.run()
            box = p
            pidLock.lock()
            trackedBoxPid = Int(p.processIdentifier)
            // G-4 (ревью партии 1): новый box не наследует чужие отметки —
            // pid-reuse за TTL не может окрасить реальный crash плановым
            plannedKills.removeValue(forKey: Int(p.processIdentifier))
            pidLock.unlock()
            clashGateLock.lock()
            if clashGateCache.pid == Int(p.processIdentifier) {
                clashGateCache = (0, 0, .distantPast)   // свежий box: гейт считает заново
            }
            clashGateLock.unlock()
            NSLog("awgapprouterd: box запущен pid=%d", p.processIdentifier)
            // P-14: отпечаток сети, в которой ядро стартовало (спавн под
            // lock нельзя — снимок едет на eventQ)
            eventQ.async { [weak self] in self?.sampleNetworkBaseline() }
        } catch {
            lastError = "spawn box: \(error)"
            NSLog("awgapprouterd: !! %@", lastError)
        }
    }

    private func terminateBox() {
        // Q-5 (ревью PR #1): здоровье эндпоинтов относится к снятому ядру —
        // до следующей пробы иконка сервера показывала бы чужой результат
        // (тот же класс, что чинил P-15). Пишем под endpointLock, как проба.
        endpointLock.lock(); endpointHealth = [:]; endpointLock.unlock()
        routerFakeIPClear()   // v21: вердикт детектора относится к прежнему ядру
        lock.lock()
        let p = box
        let gen = boxGen
        probeEpoch += 1   // R-2: проба, начатая до снятия ядра, — не наша
        box = nil
        lock.unlock()
        p?.terminationHandler = nil
        var ownPid: Int32 = 0
        if let p {
            ownPid = p.processIdentifier
            markPlannedKill(Int(ownPid))   // LR-41
            p.terminate() // SIGTERM — ядро корректно снимает маршруты
        }
        // осиротевшие box от прежних запусков демона (launchd bootout не убивает
        // детей) — снимаем маршруты и tun у них тоже, иначе вечный mismatch.
        // Своё ядро повторным SIGTERM не трогаем: оно уже снято выше.
        let report = killOrphans(excluding: ownPid)
        // P-14: чем закончил наш box — от этого зависит судьба fakeip-стора.
        // Ждём не дольше секунды: процесс уже мёртв (pgrep пуст), Foundation
        // обычно уже знает об этом.
        if let p {
            var waited = 0
            while p.isRunning, waited < 10 { usleep(100_000); waited += 1 }
            if p.isRunning {
                // выхода не дождались — считаем нечистым
                noteBoxStop(.killed, generation: gen)
            } else {
                p.waitUntilExit()      // уже мёртв — мгновенно, статус готов
                noteBoxStop(BoxExit.classify(
                    uncaughtSignal: p.terminationReason == .uncaughtSignal,
                    status: p.terminationStatus), generation: gen)
            }
        }
        // P-14: чужие ядра (осиротевшие/усыновлённые) — их код выхода демону не
        // принадлежит: ни terminationHandler, ни waitUntilExit. Консервативно
        // считаем нечистыми; SIGKILL — нечистое снятие по определению.
        if !report.termed.isEmpty || !report.killed.isEmpty { noteBoxStop(.killed) }
    }

    /// P-14: ядро закончило работу нечисто — стор fake-IP сбросить перед
    /// следующим стартом (см. FakeIPCacheReset.mustResetStore). Лог — один раз
    /// на серию, флаг под основным lock.
    /// `generation` — поколение ядра, о котором отчёт: отчёт предшественника,
    /// приехавший с опозданием (после нового запуска), игнорируется. nil —
    /// чужое ядро, чьим поколением демон не владеет: пачкаем стор.
    private func noteBoxStop(_ kind: BoxExit.Kind, generation: Int? = nil) {
        guard FakeIPCacheReset.mustResetStore(kind) else { return }
        lock.lock()
        if let generation, generation != boxGen {
            lock.unlock()
            return   // отчёт предшественника — не наш
        }
        let already = storeDirty != nil
        storeDirty = kind
        lock.unlock()
        if !already {
            NSLog("awgapprouterd: P-14: %@ — стор fake-IP будет сброшен перед следующим стартом ядра",
                  FakeIPCacheReset.storeResetNote(kind))
        }
    }

    /// P-14: отчёт о снятии ядер: кому ушёл SIGTERM, кого пришлось добить.
    private struct BoxKillReport {
        var termed: [Int32] = []
        var killed: [Int32] = []
    }

    /// убить все awgapprouter-box (осиротевших от прежних демонов тоже).
    /// `excluding` — pid нашего ядра: оно уже получило SIGTERM в terminateBox,
    /// второй раз не шлём.
    /// R2-13 (прогон №2) честно: путь синхронный и живёт до resume() XPC-ворот.
    /// Худший случай (ядро зависло в pf): до 8 с ожидания + спавны pgrep ≈ 9 с,
    /// GUI в это время offline. Полный перенос в фон меняет порядок boot (сироты
    /// должны быть сняты ДО первого применения) — в 1.2.0 не трогаем.
    private func killOrphans(excluding ownPid: Int32 = 0) -> BoxKillReport {
        var report = BoxKillReport()
        report.termed = Self.pgrepBox().filter { $0 != ownPid }
        for pid in report.termed { markPlannedKill(Int(pid)); kill(pid, SIGTERM) }
        // P-14: ждём ЧИСТОГО выхода до 8 с (было 2 с): в Close() ядро
        // дописывает указатель fakeip-пула в файл кэша, а 10.12 дважды
        // сняли ядро по SIGKILL — стор после этого откатывался. Обычный
        // выход занимает доли секунды; длинный хвост ждём только у
        // зависшего ядра. Дедлайн — по часам, а не по числу итераций:
        // зависший pgrep (3 с на вызов) не должен растянуть путь до минут.
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if Self.pgrepBox().isEmpty { return report }
            usleep(200_000)
        }
        report.killed = Self.pgrepBox()
        for pid in report.killed { markPlannedKill(Int(pid)); kill(pid, SIGKILL) }
        if !report.killed.isEmpty {
            NSLog("awgapprouterd: !! ядро не вышло по SIGTERM за 8 с — снято по SIGKILL (%@)",
                  report.killed.map(String.init).joined(separator: ","))
        }
        return report
    }

    /// Убить box-и, порождённые не нами (после смены конфига).
    /// LR-41: pkill → pgrep+kill — ровно тот же SIGTERM по имени, но каждый
    /// pid помечен плановым: осиротевший Process с пристёгнутым хендлером
    /// отчитается «снят при рестарте», а не «упал» (история rc=9 02.12;
    /// боевой лог 18:26 подтвердил: такие хендлеры приезжают с задержкой).
    /// G-3 (ревью партии 1, принято): при зависании pgrep ([] по 3-с дедлайну)
    /// повторного SIGTERM нет — честная деградация: прежний pkill ждал
    /// waitUntilExit БЕЗ дедлайна (класс hang'а 28.11), а живой stale-box
    /// всё равно утопит новый box на bind (EADDRINUSE) и governor закрутит
    /// backoff — тот же killOrphans ниже на том же pgrep.
    /// P-14: true — кого-то сняли. Код выхода чужого ядра демону неизвестен,
    /// поэтому вызывающий помечает стор нечистым (консервативно).
    @discardableResult
    private func killStaleBoxes() -> Bool {
        let pids = Self.pgrepBox()
        guard !pids.isEmpty else { return false }
        for pid in pids { markPlannedKill(Int(pid)); kill(pid, SIGTERM) }
        usleep(500_000)
        return true
    }

    /// LR-41: отметка «этого box-а мы снимаем сами». TTL 5 мин (не 30 с):
    /// хендлер застрявшего в pf box приезжает ЗАДЕРЖКАМИ (боевой лог 03.12
    /// 18:26: abandoned-Process с пристёгнутым хендлером отозвался через
    /// ~21 мс после нового запуска; D-state — минутами). От pid-reuse
    /// защищает не TTL, а чистка отметки на КАЖДОМ новом запуске (см.
    /// launchBoxLocked): новый box с унаследованным pid стартует без
    /// чужой отметки.
    /// G-1 (ревью партии 1): снимок box = смерть его гейта — инвалидируем
    /// кэш LR-49 здесь же, в одном месте всех плановых снятий.
    private func markPlannedKill(_ pid: Int, at now: Date = Date()) {
        guard pid > 0 else { return }
        pidLock.lock()
        plannedKills = plannedKills.filter { now.timeIntervalSince($0.value) < Self.plannedKillTTL }
        plannedKills[pid] = now
        pidLock.unlock()
        clashGateLock.lock()
        if clashGateCache.pid == pid { clashGateCache = (0, 0, .distantPast) }
        clashGateLock.unlock()
    }

    private func consumePlannedKill(_ pid: Int, at now: Date = Date()) -> Bool {
        pidLock.lock(); defer { pidLock.unlock() }
        guard let when = plannedKills.removeValue(forKey: pid) else { return false }
        return now.timeIntervalSince(when) < Self.plannedKillTTL
    }

    private static func pgrepBox() -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", "awgapprouter-box"]
        let out = Pipe()
        p.standardOutput = out
        do { try p.run() } catch { return [] }
        // Чтение ДО wait (pipe-дедлок — уже кусали) + watchdog: pgrep умеет
        // встать в ядре намертво, пока другой процесс виснет в pf; без
        // дедлайна он вешал целый тик супервизора (28.11 00:29).
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if p.isRunning {
                NSLog("awgapprouterd: !! pgrep завис (3 с) — принудительно убиваю")
                kill(p.processIdentifier, SIGKILL)
            }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try? out.fileHandleForReading.close()
        try? out.fileHandleForWriting.close()
        let txt = String(data: data, encoding: .utf8) ?? ""
        return txt.split(separator: "\n").compactMap { Int32($0) }
    }

    /// жив ли ядро — без спавна детей (см. trackedBoxPid)
    private func runningBoxPid() -> Int {
        pidLock.lock(); let pid = trackedBoxPid; pidLock.unlock()
        guard pid > 0 else { return 0 }
        if kill(pid_t(pid), 0) == 0 { return pid }
        pidLock.lock()
        if trackedBoxPid == pid { trackedBoxPid = 0 }
        pidLock.unlock()
        return 0
    }

    // MARK: - tun

    private func tunUp() -> Bool {
        guard let want = expectedAddr else { return false }
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0 else { return false }
        defer { freeifaddrs(ifaddrsPtr) }
        var p = ifaddrsPtr
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ok = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                inet_ntop(AF_INET, &sin.pointee.sin_addr, &host, socklen_t(INET_ADDRSTRLEN)) != nil
            }
            if ok && String(cString: host) == want { return true }
        }
        return false
    }

    /// P-0: имя интерфейса нашего tun (тот же обход ifaddrs, что tunUp, но
    /// возвращает ifa_name): host-route резолверов вешаются на него.
    private func tunName() -> String? {
        guard let want = expectedAddr else { return nil }
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0 else { return nil }
        defer { freeifaddrs(ifaddrsPtr) }
        var p = ifaddrsPtr
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET),
                  let name = cur.pointee.ifa_name else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ok = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                inet_ntop(AF_INET, &sin.pointee.sin_addr, &host, socklen_t(INET_ADDRSTRLEN)) != nil
            }
            if ok, String(cString: host) == want { return String(cString: name) }
        }
        return nil
    }

    /// P-12: адрес нашего tun без префикса — шлюз для pf route-to.
    /// Тот же expectedAddr, по которому tunUp()/tunName() опознают интерфейс.
    private func tunAddressIP() -> String? {
        guard let want = expectedAddr else { return nil }
        let ip = want.split(separator: "/").first.map(String.init) ?? ""
        return ip.isEmpty ? nil : ip
    }

    // MARK: - P-14: основная сеть машины и связность ядра

    /// Интерфейс основного маршрута (route -n get default); спавн — как у
    /// остальных утилит, с вотчдогом внутри capture.
    private func defaultRouteInterface() -> String? {
        defaultRoute().interface
    }

    /// Один спавн route -n get default — шлюз и интерфейс сразу.
    private func defaultRoute() -> (gateway: String?, interface: String?) {
        DefaultRoute.parse(capture("/sbin/route", ["-n", "get", "default"]))
    }

    /// IPv4-адреса интерфейса без префикса, отсортированные — вторая половина
    /// отпечатка сети. Берём ВСЕ, а не первый: на интерфейсе может висеть
    /// несколько адресов, и смена второго для ядра так же важна.
    private func ipv4Addresses(of interface: String) -> [String] {
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0 else { return [] }
        defer { freeifaddrs(ifaddrsPtr) }
        var out: [String] = []
        var p = ifaddrsPtr
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  let name = cur.pointee.ifa_name, String(cString: name) == interface
            else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ok = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                inet_ntop(AF_INET, &sin.pointee.sin_addr, &host,
                          socklen_t(INET_ADDRSTRLEN)) != nil
            }
            if ok { out.append(String(cString: host)) }
        }
        return out.sorted()
    }

    /// Отпечаток основной сети: интерфейс + его IPv4-адреса + шлюз. Шлюз тоже
    /// часть отпечатка: та же подсеть на том же интерфейсе через другой роутер
    /// для ядра — тоже новая сеть. nil — маршрута нет или на интерфейсе нет
    /// IPv4 (сеть в переходе): решение откладываем до следующего тика.
    private func currentNetworkFingerprint() -> String? {
        let route = defaultRoute()
        guard let iface = route.interface else { return nil }
        let addrs = ipv4Addresses(of: iface)
        guard !addrs.isEmpty else { return nil }
        return "\(iface)/\(addrs.joined(separator: ","))/\(route.gateway ?? "-")"
    }

    private func sampleNetworkBaseline() {
        if let fp = currentNetworkFingerprint() { networkFP = fp }
    }

    /// P-14: ядро держит сокеты на сети, в которой стартовало. 10.12 после
    /// перехода с кабеля на Wi-Fi (en8 → en0, 192.168.1.46 → .52) адрес tun
    /// остался на месте, а весь прямой трафик ядра падал с network is
    /// unreachable — до перезапуска ядра. Смена отпечатка → рестарт.
    /// Общая точка и для тика (троттл 2 с), и для чужого адресного события
    /// PF_ROUTE (полный тик на нём не поднимаем).
    private func checkNetworkChange() {
        let now = Date()
        guard now.timeIntervalSince(lastNetworkCheck) >= 2 else { return }
        lastNetworkCheck = now
        evaluateNetworkFingerprint()
    }

    private func evaluateNetworkFingerprint() {
        let now = Date()
        let fp = currentNetworkFingerprint()
        // P-17: сеть могла пропасть и вернуться ТОЙ ЖЕ — сравнение отпечатков
        // такого не видит, а сокеты ядра остаются на мёртвой сети
        let decision = netReturn.observe(fingerprint: fp, now: now)
        if decision == .lost {
            Self.noteOnce("net-route-lost",
                          "P-17: маршрут по умолчанию пропал — сеть машины лежит, "
                          + "рестарт ядра не поможет")
            return
        }
        guard let fp else { return }
        // F-9 (ревью 23.12): сеть снова видна — сбрасваем пожизненный noteOnce,
        // иначе на ноутбуке с частыми провалами в логе видна была бы ПЕРВАЯ
        // потеря за аптайм демона, а последующие — молча
        Self.noteReset("net-route-lost")
        if networkFP.isEmpty { networkFP = fp; return }
        if decision == .unchanged, fp == networkFP {
            // сеть не менялась дольше потолка backoff-а — вернуть его к базе
            governor.networkStable(at: now)
            return
        }
        guard governor.tryFireNetworkRestart(at: now) else {
            Self.noteOnce("net-change-backoff",
                          "P-14: основная сеть сменилась, но рестарт ядра на паузе backoff")
            return
        }
        if fp != networkFP {
            NSLog("awgapprouterd: P-14: основная сеть сменилась (%@ → %@) — перезапускаю ядро",
                  networkFP, fp)
        } else {
            NSLog("awgapprouterd: P-17: сеть вернулась после провала (%@) — перезапускаю ядро", fp)
        }
        networkFP = fp
        // после возврата сети — проба сразу, не ждать слот
        nextConnProbe = .distantPast
        applyQ.async { [weak self] in
            _ = self?.applyIntentLocked("смена основной сети", forceRestart: true)
        }
    }

    /// P-14: tun может стоять при мёртвом прямом трафике ядра (см.
    /// checkNetworkChange). Зонд связности через direct — страховка на случай,
    /// когда отпечаток сети не менялся. Сам зонд едет на probeQ: сетевые
    /// таймауты не должны задерживать тик.
    private func checkCoreConnectivity() {
        let now = Date()
        guard now >= nextConnProbe else { return }
        if probeInFlight {
            // P-15 (21.12): зависшая проба глушила бы восстановление навсегда и
            // выглядела как «демон вообще не пробовал» — сторож + сброс
            if now.timeIntervalSince(probeStartedAt) > SupervisorSchedule.probeStuckTimeout {
                logProbeDiag("P-15: проба связности не вернулась за "
                             + "\(Int(SupervisorSchedule.probeStuckTimeout)) с — сбрасываю, "
                             + "следующий тик пробует заново")
                probeInFlight = false
                nextConnProbe = now   // P-17: и сразу пробуем, не ждём слот
            } else {
                // F-1 (ревью 23.12): слот оставался в прошлом, probeLaneDelay
                // давал 1 с — лёгкий тик крутился ГЦ на всё время долгой пробы
                // (форс-refresh clash + publish с lsof на eventQ), глуша её
                // ровно при висящем API. Retry — по расписанию Kit.
                nextConnProbe = now.addingTimeInterval(
                    SupervisorSchedule.probeRetryDelay(started: probeStartedAt, now: now))
                return
            }
        }
        // ядро только поднимается — зонд не показатель
        guard runningBoxPid() != 0, now.timeIntervalSince(lastStart) >= 15 else {
            nextConnProbe = now.addingTimeInterval(15)
            // P-15 (21.12): без ядра проб нет — значит, и восстановления туннеля
            // не будет; раньше это выглядело в логе тишиной
            if runningBoxPid() == 0 {
                logProbeDiag("P-15: зонд связности не выполняется — ядро не запущено, " +
                             "восстановление туннеля не запустится")
            }
            return
        }
        probeInFlight = true
        probeStartedAt = now
        probeDispatchSeq += 1
        let seq = probeDispatchSeq
        // P-17: сразу бронируем следующий слот — иначе лёгкий тик крутился бы
        // каждую секунду, пока проба в полёте
        nextConnProbe = now.addingTimeInterval(SupervisorSchedule.probeHealthy)
        lock.lock(); let epoch = probeEpoch; lock.unlock()   // R-2
        let iface = defaultRouteInterface()
        let tunIP = tunAddressIP()   // P-17: проба не должна уйти в наш tun
        // P-15: кого пробовать — эндпоинты, которые реально выбраны селекторами
        // (снимок clash и список серверов читаем на eventQ)
        let inUse = inUseEndpoints()
        probeQ.async { [weak self] in
            guard let self else { return }
            let core = self.coreProbe()
            // P-16: эндпоинты пробуем ВСЕГДА: живой туннель — независимое
            // доказательство, что исходящий путь ядра работает (проба direct
            // бьёт в фиксированную цель и на части сетей срывается по
            // таймауту — см. ConnectivityWatch.coreSeesNetwork)
            var endpoints: [(tag: String, outcome: ProbeDiagnostics.Outcome)] = []
            if case .tags(let tags) = inUse {
                endpoints = tags.map { (tag: $0, outcome: self.endpointProbe($0)) }
            }
            let sees = ConnectivityWatch.coreSeesNetwork(
                directOK: core.isAlive, anyEndpointAlive: endpoints.contains { $0.outcome.isAlive })
            let host: ProbeDiagnostics.HostOutcome? = sees ? nil
                : self.hostProbe(via: iface, tunIP: tunIP)
            self.eventQ.async {
                // F-6 (ревью 23.12): после watchdog-сброса уже ушла новая проба —
                // опоздавший результат предыдущей не должен применяться вторично
                guard seq == self.probeDispatchSeq else {
                    NSLog("awgapprouterd: P-15: проба старше последней отправки — результат отброшен")
                    return
                }
                // R-2 (ревью PR #1): ядро сменилось, пока летела проба, — её
                // результат относится к прежнему поколению (Q-5 очищает
                // здоровье, а этот ответ вернул бы его обратно и накормил
                // сторожей рестарта). Отбрасываем; следующий тик пробует заново.
                self.lock.lock(); let sameCore = (self.probeEpoch == epoch); self.lock.unlock()
                guard sameCore else {
                    self.probeInFlight = false
                    NSLog("awgapprouterd: P-15: проба прилетела после смены ядра — результат отброшен")
                    return
                }
                self.applyConnectivity(core: core, host: host, endpoints: endpoints, inUse: inUse)
            }
        }
    }

    /// Зонд связности ядра: delay-тест через direct — тот самый прямой путь
    /// ядра, который отдавал network is unreachable. Ответ ядра с delay
    /// означает, что ядро достучалось до интернета. В этой сборке параметр
    /// url игнорируется: тест всегда ходит на www.gstatic.com:443 через DNS
    /// роутера (живая проверка 10.12: {"delay":238}) — важно лишь, что прямой
    /// исходящий путь ядра жив.
    private func coreProbe() -> ProbeDiagnostics.Outcome {
        probeOutcome(path: "/proxies/direct/delay"
            + "?url=http%3A%2F%2Fclients3.google.com%2Fgenerate_204&timeout=4000")
    }

    /// P-15 (21.12): исход delay-пробы с ТОЧНОЙ причиной отказа. 503 delay-теста
    /// («ядро ответило, но не достучалось») и «API недоступен» — разные поломки,
    /// и лечатся по-разному; раньше обе выглядели одинаково.
    private func probeOutcome(path: String) -> ProbeDiagnostics.Outcome {
        switch clashRequestDetailed("GET", path, nil, recvTimeout: 6) {
        case .ok(let body):
            if let d = DiagnosticsBundle.parseDelay(json: body) { return .alive(delay: d) }
            return .noDelay(body: body)
        case .http(let status, let body):
            return .rejected(status: status, body: body)
        case .unreachable: return .unreachable
        case .gateBlocked: return .gateBlocked
        case .timeout:     return .timeout
        case .malformed:   return .malformed
        }
    }

    /// Может ли МАШИНА (в обход нашего tun) достучаться до интернета: TCP до
    /// IP-литералов с привязкой сокета к физическому интерфейсу. DNS не
    /// используется — при активном перехвате он шёл бы через ядро.
    ///
    /// P-17 (21.12): привязки к интерфейсу (IP_BOUND_IF) НЕДОСТАТОЧНО —
    /// маршруты `auto_route` (1/8, 8/5, 16/4, 32/3, 64/2, 128.0/1) уводят
    /// публичные адреса в наш tun, и ядро выбирало адрес источника туннеля:
    /// проба измеряла наш же (мёртвый) туннель и объявляла «машину без сети»,
    /// на чём восстановление обрывалось навсегда. Теперь сокет привязан И к
    /// интерфейсу, И к его IPv4-адресу, а исход проверяется по getsockname.
    private func hostProbe(via interface: String?,
                           tunIP: String?) -> ProbeDiagnostics.HostOutcome {
        // P-15 (21.12): «машина без сети» — вердикт, на котором обрывается
        // восстановление туннеля, поэтому причину различаем точно: маршрута
        // нет / интерфейс исчез в момент переключения / цели не ответили
        guard let interface, !interface.isEmpty else { return .noDefaultRoute }
        // P-17: основной маршрут сам оказался нашим туннелем — измерять нечего
        if Self.isTunnelInterface(interface) {
            return .viaTunnel(interface: interface, local: tunIP ?? interface)
        }
        let idx = if_nametoindex(interface)
        guard idx != 0 else { return .interfaceUnknown(interface) }
        guard let source = ipv4Addresses(of: interface).first else {
            return .inconclusive("на \(interface) нет IPv4 — сеть в переходе")
        }
        for target in Self.hostProbeTargets {
            switch tcpConnect(host: target.host, port: target.port, ifIndex: idx,
                              source: source, tunIP: tunIP, timeout: 1.5) {
            case .ok:
                return .alive(target: "\(target.host):\(target.port) через \(interface) \(source)")
            case .viaTunnel(let local):
                return .viaTunnel(interface: interface, local: local)
            case .bindFailed:
                return .inconclusive("не удалось привязать сокет к \(source) — сеть в переходе")
            case .failed:
                continue
            }
        }
        return .unreachable(targets: Self.hostProbeTargets.map { "\($0.host):\($0.port)" })
    }

    /// наш tun (auto_route мог увести в него и маршрут по умолчанию)
    private static func isTunnelInterface(_ name: String) -> Bool {
        name.hasPrefix("utun") || name.hasPrefix("tun") || name.hasPrefix("ipsec")
    }

    private static let hostProbeTargets: [(host: String, port: UInt16)] = [
        ("1.1.1.1", 443), ("8.8.8.8", 443),
    ]

    /// v21 (фича 1): детектор fake-IP роутера. Запускается только при
    /// выключенном перехвате и other=direct — именно там lives кейс коллеги:
    /// приложение резолвит через роутер, роутер даёт адрес из своего fake-пула,
    /// SYN уходит «как раньше» к роутеру, а галочка перехвата это чинит.
    /// Система-ответ берём getaddrinfo (то же видят приложения), «честный» —
    /// DNS/UDP на публичные резолверы-литералы (имена резолверов не берём: их
    /// разрешил бы тот же лгун). Пробы едут на probeQ (DNS-таймауты не держат
    /// тик), результат относится к текущему ядру (probeEpoch, как R-2).
    private func checkRouterFakeIP() {
        let now = Date()
        guard !dnsInterceptOn, !routerProbeBusy, now >= nextRouterProbe else { return }
        // other=direct — условие хостки: при сервере в глобальном выборе
        // fake-IP роутера всё равно уходят в туннель по SNI (P-14)
        guard globalChoice == "direct" else { return }
        // проба осмысленна живому ядру: без туннеля советовать галочку рано
        guard runningBoxPid() != 0, tunUp(), now.timeIntervalSince(lastStart) >= 15 else { return }
        routerProbeBusy = true
        lock.lock(); let epoch = probeEpoch; lock.unlock()
        let hosts = Self.routerProbeHosts
        let resolvers = Self.routerHonestResolvers
        // V21-04 (ревью 11.12): «честный» UDP/53 привязываем к интерфейсу
        // маршрута по умолчанию (не utun): иначе при гонке (маршрут уехал в
        // tun между проверкой и пробой) запрос уйдёт через туннель — и
        // подтвердит сам себя. На utun-маршруте не привязываем: проба на
        // «direct»-сценарии всё равно идёт мимо туннеля, а связывание с tun
        // убило бы зонд вовсе
        let iface = defaultRouteInterface()
        routerProbeQ.async { [weak self] in
            guard let self else { return }
            // «честный» ответ резолвера — один на все домены (первый, что
            // ответил; оба литерала идут мимо роутерского резолвера)
            var honest: [String: [String]] = [:]
            for name in hosts {
                for r in resolvers {
                    if let ips = self.dnsQueryA(resolver: r, name: name, bindInterface: iface),
                       !ips.isEmpty {
                        honest[name] = ips
                        break
                    }
                }
            }
            var hit = false
            var detail = ""
            for name in hosts {
                let system = EndpointResolver.allIPv4(for: name)
                switch RouterFakeIPCheck.verdict(system: system, honest: honest[name]) {
                case .lying(let fake, let real):
                    hit = true
                    if detail.isEmpty { detail = RouterFakeIPCheck.detail(domain: name,
                                                                         system: fake, real: real) }
                case .honest, .noData:
                    break
                }
            }
            self.eventQ.async {
                self.routerProbeBusy = false
                // смена ядра в полёте — вердикт относился к прежней сети/ядру
                self.lock.lock(); let sameCore = (self.probeEpoch == epoch); self.lock.unlock()
                guard sameCore else {
                    // V21-06 (ревью 11.12): выброшенную пробу НЕ заносим в
                    // десяти-minute мораторий — после рестарта ядра данные
                    // протухли, повтор нужен скоро (15 с — антишторм)
                    self.nextRouterProbe = Date().addingTimeInterval(15)
                    NSLog("awgapprouterd: v21: проба роутера прилетела после смены ядра — отброшена")
                    return
                }
                self.nextRouterProbe = Date().addingTimeInterval(Self.routerProbeInterval)
                self.routerProbeLock.lock()
                let changed = self.routerFakeIPHitStorage != hit
                    || self.routerFakeIPDetailStorage != detail
                self.routerFakeIPHitStorage = hit
                self.routerFakeIPDetailStorage = detail
                self.routerProbeLock.unlock()
                if changed {
                    NSLog("awgapprouterd: v21: детектор роутера: %@",
                          hit ? "fake-IP замечен (\(detail))" : "чисто")
                    self.publishIfChanged()
                }
            }
        }
    }

    /// Сброс вердикта детектора (смена ядра: старт/снятие — как endpointHealth).
    private func routerFakeIPClear() {
        routerProbeLock.lock()
        routerFakeIPHitStorage = false
        routerFakeIPDetailStorage = ""
        routerProbeLock.unlock()
    }

    /// DNS/UDP A-запрос к резолверу-литералу с дедлайном; nil/пусто — неудача.
    /// Никакого системного резолва: адрес цели — литерал, цикл «логин через
    /// лжеца» исключён конструкцией. bindInterface — IP_BOUND_IF для обхода
    /// нашего tun (V21-04); TXID случаен и сверяется в ответе (V21-08).
    private func dnsQueryA(resolver: String, name: String,
                           bindInterface: String?) -> [String]? {
        let id = UInt16.random(in: .min ... .max)
        let payload = SimpleDNS.query(id: id, name: name)
        guard !payload.isEmpty else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        if let iface = bindInterface, !iface.hasPrefix("utun"), !iface.hasPrefix("ipsec"),
           !iface.hasPrefix("tun") {
            var idx = UInt32(if_nametoindex(iface))
            if idx > 0 {
                _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx,
                               socklen_t(MemoryLayout<UInt32>.size))
            }
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(53).bigEndian
        guard inet_pton(AF_INET, resolver, &addr.sin_addr) == 1 else { return nil }
        let sent = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                payload.withUnsafeBytes { buf in
                    sendto(fd, buf.baseAddress, buf.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == payload.count else { return nil }
        var reply = [UInt8](repeating: 0, count: 1500)
        let n = recv(fd, &reply, reply.count, 0)
        guard n > 12 else { return nil }
        return SimpleDNS.parseARecords(Array(reply[0..<n]), expectedID: id)
    }

    /// исход TCP-пробы машины (P-17)
    private enum HostConnect {
        case ok
        case failed
        /// привязка к адресу источника не прошла — сеть в переходе
        case bindFailed
        /// соединение ушло в наш tun: измерение недействительно
        case viaTunnel(String)
    }

    /// Неблокирующий connect с дедлайном; сокет привязан к интерфейсу
    /// (IP_BOUND_IF) И к его IPv4-адресу — маршруты `auto_route` уводят
    /// публичные адреса в наш tun, и одной привязки к интерфейсу мало
    /// (P-17, живой случай 21.12: src=10.8.1.13 вместо адреса en8).
    private func tcpConnect(host: String, port: UInt16, ifIndex: UInt32,
                            source: String?, tunIP: String?,
                            timeout: TimeInterval) -> HostConnect {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failed }
        defer { close(fd) }
        var ifidx = ifIndex
        _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifidx,
                       socklen_t(MemoryLayout<UInt32>.size))
        if let source, !source.isEmpty {
            var src = sockaddr_in()
            src.sin_family = sa_family_t(AF_INET)
            src.sin_port = 0
            guard inet_pton(AF_INET, source, &src.sin_addr) == 1 else { return .bindFailed }
            let bound = withUnsafePointer(to: &src) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { return .bindFailed }
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return .failed }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else { return .failed }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return .failed }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 else { return .failed }
            guard err == 0 else { return .failed }
        }
        // P-17: страховка на случай, если ядро всё же выбрало адрес нашего tun
        // (маршрут увёл пробу в туннель вопреки привязкам) — измерение
        // недействительно, «машиной без сети» его считать нельзя
        var local = sockaddr_in()
        var slen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &slen) }
        }
        guard named == 0 else { return .ok }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return .ok
        }
        let ip = String(cString: buf)
        if let tunIP, !tunIP.isEmpty, ip == tunIP { return .viaTunnel(ip) }
        return .ok
    }

    /// Решение по зонду связности (eventQ): чистая политика ConnectivityWatch
    /// плюс governor — рестарт не чаще, чем раз в 30…300 с. Исходы проб
    /// (P-15, 21.12) приезжают сюда же — из них собирается строка вердикта:
    /// раньше «почему демон не восстановил туннель» в логе не было видно.
    private func applyConnectivity(core: ProbeDiagnostics.Outcome,
                                   host: ProbeDiagnostics.HostOutcome?,
                                   endpoints: [(tag: String, outcome: ProbeDiagnostics.Outcome)],
                                   inUse: ProbeDiagnostics.InUse) {
        probeInFlight = false
        let now = Date()
        let coreOK = core.isAlive
        // P-17: «машина без сети» — вердикт, на котором обрывается
        // восстановление. Неизмеренный исход (проба ушла в наш tun, сеть в
        // переходе) блокировать восстановление НЕ должен.
        let hostOK = ProbeDiagnostics.hostReachable(host)
        // P-15: здоровье туннелей — для иконки (computeState читает под локом)
        endpointLock.lock()
        endpointHealth = Dictionary(uniqueKeysWithValues: endpoints.map { ($0.tag, $0.outcome.isAlive) })
        endpointLock.unlock()
        // P-17: снимок публикуем СРАЗУ — раньше результат пробы доходил до
        // иконки только на следующем тике («туннель умер» — за 30–40 с)
        publishIfChanged()
        // P-16: ядро «видит сеть», если отвечает direct ИЛИ живой туннель
        let sees = ConnectivityWatch.coreSeesNetwork(
            directOK: coreOK, anyEndpointAlive: endpoints.contains { $0.outcome.isAlive })
        if !coreOK, sees {
            Self.noteOnce("conn-direct-flaky",
                          "P-16: проба direct сорвалась, но туннель отвечает — ядро видит сеть, рестарт не нужен")
        }
        let verdict: String
        switch connWatch.observe(coreOK: sees, hostOK: hostOK) {
        case .healthy:
            nextConnProbe = now.addingTimeInterval(SupervisorSchedule.probeHealthy)
            governor.connectivityConfirmed(at: now)
            // P-14 (21.12): ядро снова видит сеть — «перезапускаю» уже неправда
            clearConnectivityNotice(StaleError.clearedWhenCoreSeesNetwork,
                                    "ядро видит сеть")
            verdict = applyEndpointWatch(endpoints: endpoints, inUse: inUse, now: now)
        case .networkDown:
            // P-17: сеть лежит — ждём её возврата часто, иначе восстановление
            // стартует через полминуты после того, как интернет уже есть
            nextConnProbe = now.addingTimeInterval(SupervisorSchedule.probeDegraded)
            endpointWatch.reset()   // туннель не показатель, серию не копим
            // рестарта не будет — снимаем оба сообщения связности
            clearConnectivityNotice(StaleError.clearedWhenNoRestartPending,
                                    "сеть машины лежит — рестарт не поможет")
            Self.noteOnce("conn-network-down",
                          "P-14: ядро не видит сеть, но и машина без сети — рестарт ядра не поможет")
            // P-15 (21.12): именно здесь туннель лежит, а восстановление не
            // запускается — говорим об этом прямо, с исходами проб
            verdict = "машина без сети — рестарт ядра не поможет, P-15 пропущен (туннель не восстанавливаем)"
        case .suspect:
            nextConnProbe = now.addingTimeInterval(SupervisorSchedule.probeDegraded)
            NSLog("awgapprouterd: P-14: ядро не видит сеть при живой сети машины (%d/%d) — подтверждаю",
                  connWatch.failures, connWatch.required)
            // контрольный тик через 5 с: подтверждения быстрее, чем ждать
            // healthy-heartbeat 30 с
            eventQ.asyncAfter(deadline: .now() + SupervisorSchedule.probeDegraded) {
                [weak self] in self?.tickNow()
            }
            verdict = "ядро слепо при живой машине — подтверждаю (" +
                       "\(connWatch.failures)/\(connWatch.required)), P-15 пропущен"
        case .restartCore:
            nextConnProbe = now.addingTimeInterval(SupervisorSchedule.probeHealthy)
            connWatch.reset()
            guard governor.tryFireConnectivityRestart(at: now) else {
                Self.noteOnce("conn-restart-backoff",
                              "P-14: ядро не видит сеть, но рестарт на паузе backoff")
                reportProbe(core: core, host: host, inUse: inUse, endpoints: endpoints,
                            verdict: "рестарт ядра на паузе backoff — P-15 пропущен", now: now)
                return
            }
            lastError = EventErrors.coreSeesNoNetwork
            NSLog("awgapprouterd: P-14: ядро не видит сеть при живой сети машины — перезапускаю ядро")
            applyQ.async { [weak self] in
                _ = self?.applyIntentLocked("ядро не видит сеть", forceRestart: true)
            }
            verdict = "слепота ядра подтверждена — перезапускаю ядро, P-15 пропущен"
        }
        reportProbe(core: core, host: host, inUse: inUse, endpoints: endpoints,
                    verdict: verdict, now: now)
    }

    /// P-15 (21.12): строка вердикта пробы. Всё живо — молчим; иначе печатаем
    /// причину (при смене — сразу, пока держится — раз в 5 минут).
    private func reportProbe(core: ProbeDiagnostics.Outcome,
                             host: ProbeDiagnostics.HostOutcome?,
                             inUse: ProbeDiagnostics.InUse,
                             endpoints: [(tag: String, outcome: ProbeDiagnostics.Outcome)],
                             verdict: String, now: Date) {
        guard !ProbeDiagnostics.isQuiet(core: core, host: host, inUse: inUse,
                                        endpoints: endpoints) else {
            lastProbeDiag = ""   // здоровье вернулось — следующий сбой напечатаем сразу
            // P-15 (21.12): раз в 10 минут подтверждаем, что проба ходит: иначе
            // тишина в логе неотличима от «проб нет вовсе»
            if now.timeIntervalSince(lastQuietDiagAt) >= 600 {
                lastQuietDiagAt = now
                NSLog("awgapprouterd: P-14/P-15: проба — всё живо (эндпоинтов in-use: %d)",
                      endpoints.count)
            }
            return
        }
        logProbeDiag(ProbeDiagnostics.line(core: core, host: host, inUse: inUse,
                                           endpoints: endpoints, verdict: verdict),
                     now: now)
    }

    private func logProbeDiag(_ line: String, now: Date = Date()) {
        if line == lastProbeDiag, now.timeIntervalSince(lastProbeDiagAt) < 300 { return }
        lastProbeDiag = line
        lastProbeDiagAt = now
        NSLog("awgapprouterd: %@", line)
    }
    /// P-15: эндпоинты, которые реально выбраны селекторами (app-*, list-*,
    /// sel-ai, sel-global) — только их и пробуем: мёртвый неиспользуемый
    /// сервер не повод ни для иконки, ни для рестарта ядра.
    private func inUseEndpoints() -> ProbeDiagnostics.InUse {
        let (ok, now) = clashSnapshot()
        // P-15 (21.12): пустой список раньше означал «всё здоров, рестарта не
        // будет» — и молчал. Теперь различаем: API не отвечает / селекторы
        // ничего не выбрали, и пишем это в вердикт пробы.
        guard ok else { return .clashSilent }
        let selected = Set(now.filter { tag, _ in
            tag.hasPrefix("app-") || tag.hasPrefix("list-")
                || tag == ConfigBuilder.aiSelector
                || tag == ConfigBuilder.globalSelector
        }.values)
        let enabled = loadServers().filter(\.enabled)
        let tags = enabled.filter { selected.contains($0.id) }.map(\.id)
        return tags.isEmpty ? .nothingSelected(enabledCount: enabled.count) : .tags(tags)
    }

    /// P-15: проба туннеля — delay-тест через urltest-группу сервера. Живой
    /// эндпоинт отвечает `{"delay":N}` (200), мёртвый — 503 «An error occurred
    /// in the delay test» (живая проверка 11.12 на изолированном ядре).
    private func endpointProbe(_ tag: String) -> ProbeDiagnostics.Outcome {
        probeOutcome(path: "/proxies/\(tag)/delay"
            + "?url=http%3A%2F%2Fclients3.google.com%2Fgenerate_204&timeout=4000")
    }

    private func endpointHealthRead() -> [String: Bool] {
        endpointLock.lock(); defer { endpointLock.unlock() }
        return endpointHealth
    }

    /// P-15: туннель мёртв при живом ядре (direct отвечает) — копим
    /// подтверждения и перезапускаем ядро под отдельным backoff'ом: сбросить
    /// его может только оживший эндпоинт, иначе лежащий VPN-сервер крутил бы
    /// рестарты по кругу.
    private func applyEndpointWatch(endpoints: [(tag: String, outcome: ProbeDiagnostics.Outcome)],
                                    inUse: ProbeDiagnostics.InUse, now: Date) -> String {
        let dead = endpoints.filter { !$0.outcome.isAlive }.map(\.tag)
        switch endpointWatch.observe(alive: dead.isEmpty, coreOK: true) {
        case .healthy:
            governor.endpointConfirmed(at: now)
            // P-15 (21.12): туннели ответили пробой — «не оживает — перезапускаю»
            // снимаем. Пустой список in-use (все приложения «Напрямую»/API
            // молчит) политика и так считает здоровьем — рестарта не будет.
            clearConnectivityNotice(StaleError.clearedWhenTunnelsAlive,
                                    "туннели отвечают пробе")
            if case .tags = inUse {
                return "все используемые туннели отвечают — рестарт не нужен"
            }
            return "P-15 не запускался: \(ProbeDiagnostics.describe(inUse)) — " +
                   "сторож туннеля считает это здоровьем, восстановление не запустится"
        case .networkDown:
            return "P-15 пропущен: ядро не видит сеть"
        case .suspect:
            nextConnProbe = min(nextConnProbe,
                                now.addingTimeInterval(SupervisorSchedule.probeDegraded))
            NSLog("awgapprouterd: P-15: туннель мёртв при живой сети (%@) — подтверждаю (%d/%d)",
                  dead.joined(separator: ","), endpointWatch.failures, endpointWatch.required)
            eventQ.asyncAfter(deadline: .now() + SupervisorSchedule.probeDegraded) {
                [weak self] in self?.tickNow()
            }
            return "туннель мёртв при живой сети (\(dead.joined(separator: ","))) — " +
                   "подтверждаю (\(endpointWatch.failures)/\(endpointWatch.required))"
        case .restartCore:
            endpointWatch.reset()
            guard governor.tryFireEndpointRestart(at: now) else {
                Self.noteOnce("endpoint-restart-backoff",
                              "P-15: туннель мёртв, но рестарт ядра на паузе backoff")
                return "туннель мёртв (\(dead.joined(separator: ","))), " +
                       "но рестарт ядра на паузе backoff"
            }
            lastError = EventErrors.tunnelNotReviving
            NSLog("awgapprouterd: P-15: туннель мёртв при живой сети машины (%@) — перезапускаю ядро",
                  dead.joined(separator: ","))
            applyQ.async { [weak self] in
                _ = self?.applyIntentLocked("туннель не оживает", forceRestart: true)
            }
            return "туннель мёртв (\(dead.joined(separator: ","))) — перезапускаю ядро"
        }
    }

    /// P-0: снимок IP эндпоинтов WG (host-route на эндпоинт = петля рукопожатия).
    private func endpointIPs() -> [String] {
        usedLock.withLock { Array(usedIPs.values) }
    }

    /// P-0: текст scutil --dns лениво (Keeper сам решает, читать ли сейчас).
    /// D-19: до 1.5.1 был хардкод "/usr/bin/scutil" — канон scutil это
    /// /usr/sbin (и на 26, и на 27): спавн падал в ENOENT, capture молчал,
    /// keeper (D-18) вечно «пропускал цикл» и host-route резолверов НЕ
    /// применялись ни на одной машине. Путь — по кандидатам SystemTool.
    private func scutilDNSText() -> String {
        guard let exe = SystemTool.firstExecutable(SystemTool.scutilCandidates) else {
            Self.noteOnce("scutil-missing",
                          "scutil не найден (/usr/sbin, /usr/bin) — план DNS (P-0) недоступен")
            return ""
        }
        return capture(exe, ["--dns"])
    }

    /// P-7 (прогон №11): сброс системного DNS-кэша машины. Демон root,
    /// mDNSResponder по SIGHUP перечитывает кэш; dscacheutil чистит свой
    /// слой. Без этого окна тюн-дауна (рестарты ядра, seal) оставляют
    /// приложения на закэшированных ответах, полученных мимо туннеля,
    /// на весь TTL — «перезапусти приложение» не лечило (кейш коллеги).
    private func flushSystemDNSCache() {
        // D-19: канон dscacheutil — /usr/bin; прежний /usr/sbin давал
        // мгновенный ENOENT-в-пустоту (killall ниже — единственный рабочий
        // слой флеша). Селектор — по кандидатам, не по догадке.
        if let dsc = SystemTool.firstExecutable(SystemTool.dscacheutilCandidates) {
            _ = capture(dsc, ["-flushcache"])
        } else {
            // RD15-04 (прогон №15): тихий skip — тот же класс слепоты, что
            // породил D-19: деградация честная (killall-слой жив), но невидимая
            Self.noteOnce("dscacheutil-missing",
                          "dscacheutil не найден (/usr/bin, /usr/sbin) — флеш кэша только слоем killall")
        }
        _ = capture("/usr/bin/killall", ["-HUP", "mDNSResponder"])
        NSLog("awgapprouterd: системный DNS-кэш сброшен (после окна тюн-дауна)")
    }

    private static func tunAddressFromConfig() -> String? {
        guard let text = try? String(contentsOfFile: Paths.configJSON, encoding: .utf8),
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inbounds = obj["inbounds"] as? [[String: Any]],
              let addr = inbounds.first?["address"] as? [String],
              let first = addr.first else { return nil }
        return String(first.split(separator: "/").first ?? "")
    }

    private func writeMode(_ m: TunnelMode) {
        try? m.rawValue.write(toFile: Paths.modeFile, atomically: true, encoding: .utf8)
    }

    private func readModeFile() -> TunnelMode? {
        guard let s = try? String(contentsOfFile: Paths.modeFile, encoding: .utf8) else { return nil }
        switch s.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "off": return .off
        case "running", "block", "tunnel": return .running   // легасийные значения -> running (серверы решают)
        default:    return nil   // R3-3 (прогон №3): мусор/пусто — НЕ «тихий running»:
                                 // иначе туннель молча включался бы вопреки
                                 // паролевому «Выключить», без единой строки в логе;
                                 // nil включает громкую строку в boot
        }
    }
}

/// Gateway — см. PFFirewall.swift (pf seal/unseal) — там же обёртка pfctl.
public enum Gateway {
    /// Дефолтный гейтвей: "gateway: x" из `route -n get default`.
    public static func current() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/route")
        p.arguments = ["-n", "get", "default"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice   // Pipe() тут течь: никто не читал
        do { try p.run() } catch { return nil }
        Supervisor.armSpawnWatchdog(p)   // X-4 (аудит 05.12): был без вотчдога вообще (N-5: не «единственный» — box check закрыт прогоном №14, pgrep имел свой)
        // G-6 (ревью 02.12): ЧИТАЕМ до waitUntilExit — правило проекта после
        // «уже кусали» (см. :1495): болтливый вывод, не влезший в pipe-буфер, =
        // вечное ожидание. route отвечает мало, но контракт единообразный.
        let txt = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        try? out.fileHandleForReading.close()
        try? out.fileHandleForWriting.close()
        return DefaultRoute.parse(txt).gateway
    }
}

private extension NSLock {
    /// короткий участок без I/O (leaf-дисциплина), снимает шум ручных lock/unlock
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
