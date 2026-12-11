import Foundation

/// Все пути привилегированной части. Каталог /usr/local/lib/awgapprouter создаётся
/// установщиком (install-privileged.sh) и принадлежит root.
public enum Paths {
    /// Тесты/ручные прогоны обязаны задавать песочницу ЯВНО:
    /// FileManager.urls(for: .applicationSupportDirectory) игнорирует
    /// setenv("HOME") (инцидент 30.11 — тесты калечили боевой state.json).
    public static var appSupportOverride: URL?
    public static let daemonDir = "/usr/local/lib/awgapprouter"
    public static let boxBinary = "/usr/local/lib/awgapprouter/awgapprouter-box"
    public static let daemonBinary = "/usr/local/lib/awgapprouter/awgapprouterd"

    public static let etcDir = "/etc/awgapprouter"
    public static let configJSON = "/etc/awgapprouter/config.json"
    public static let pfEmergency = "/etc/awgapprouter/pf-emergency.rules"
    public static let pfActive = "/etc/awgapprouter/pf-active.rules"
    public static let enabledFlag = "/etc/awgapprouter/enabled"
    public static let appsJSON = "/etc/awgapprouter/apps.json"
    /// списки-сущности (шаг v17): [AddressRule]
    public static let listsJSON = "/etc/awgapprouter/lists.json"
    public static let serversJSON = "/etc/awgapprouter/servers.json"
    public static let profileConf = "/etc/awgapprouter/profile.conf"
    public static let modeFile = "/etc/awgapprouter/mode"
    /// одноразовый токен, создаваемый через osascript with administrator privileges
    public static let offToken = "/etc/awgapprouter/off-ack"
    /// рубильник «автоподключение при старте» (Настройки): файл есть = включено;
    /// демон на boot включает нужные серверы до подъёма ядра.
    /// Явное «Выключить» (тюрьма: 0 серверов) СТАРАЕТ этот флаг — тюрьма
    /// не должна тихо отменяться автоподключением после reboot.
    public static let autoConnect = "/etc/awgapprouter/autoconnect"
    /// галочка «перехват системного DNS» (P-12 opt-in, v21): файл есть = вкл.
    /// По умолчанию ВЫКЛ — семантика v1.5.2 (честный роутер не получает наших
    /// fake-адресов). Истина только здесь: GUI видит её через снимок.
    public static let dnsIntercept = "/etc/awgapprouter/dns-intercept"
    /// выбор «остального трафика»: "direct" или id сервера ("srv-1"). Файла нет
    /// = direct (прежнее поведение). Хранится у демона (переживает переустановку
    /// GUI); удалённый сервер СОХРАНЯЕТся как выбор — sel-global уходит в block
    /// («молчит WAN»), автоослабления нет, побег — выбор «Напрямую» в GUI.
    public static let globalChoice = "/etc/awgapprouter/global_choice"
    /// debug-гейт живых wire-дампов (файл есть = дампим); вывод — рядом:
    public static let routeDebugGate = "/etc/awgapprouter/route-debug"
    /// LR-40 (запрос пользователя 02.12): флаг «подробного» режима демона
    /// (файл есть = пишем XPC-трассу в stderr/журнал и ставим ядру log
    /// debug). По умолчанию файл отсутствует — тихий уровень error/warning.
    /// Включается `sudo touch /etc/awgapprouter/diagnostics`, проверяется на
    /// каждый лог-вызов (дешёвый stat), перезапуск демона не нужен.
    public static let diagnosticsGate = "/etc/awgapprouter/diagnostics"
    /// route-debug.log: root-only (0600), бюджет на источник (см. DebugDump).
    /// On-disk, а не лог: NSLog-дампы Tahoe режет в <private>.
    public static let routeDebugLog = "/etc/awgapprouter/route-debug.log"

    /// P-0: персист применённых host-route резолверов (см. ResolverRouteKeeper):
    /// crash/SIGTERM не дают процессу убрать маршруты, следующий старт усыновляет
    /// и снимает их сам. 0600 root, как остальные state-файлы.
    public static let dnsRoutesState = "/etc/awgapprouter/dns-routes.json"
    /// P-12: кэш ядра с персистом fakeip-стора (`experimental.cache_file`).
    /// Без него рестарт ядра стирает карту адрес→домен: соединение на уже
    /// выданный fake-адрес умирает («missing fakeip record»), а новый стор
    /// раздал бы те же адреса чужим доменам. 0600 root — это история доменов.
    public static let fakeipCache = "/etc/awgapprouter/fakeip-cache.db"
    /// секрет clash_api (MAJ-2): генерируется демоном при первом boot, 0600 root.
    /// Захардкоженный секрет позволял любому локальному процессу крутить
    /// селекторы трафика через TCP-петлю 127.0.0.1:39080.
    public static let apiSecret = "/etc/awgapprouter/api.secret"

    public static let boxLog = "/var/log/awgapprouter-box.log"
    public static let daemonLog = "/var/log/awgapprouter-daemon.log"

    public static let launchDaemonPlist = "/Library/LaunchDaemons/com.awgapprouter.daemon.plist"
    public static let machService = "com.awgapprouter.daemon"

    /// Каталог state.json приложения (non-root).
    public static var appSupport: URL {
        if let o = appSupportOverride { return o }
        if let e = ProcessInfo.processInfo.environment["AWGAPPROUTER_STORE_DIR"],
           !e.isEmpty { return URL(fileURLWithPath: e) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AWGAppRouter", isDirectory: true)
    }
}
