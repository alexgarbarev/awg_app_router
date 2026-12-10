import Foundation
import AWGAppRouterKit

// awgapprouterd — root-демон (запускается LaunchDaemon com.awgapprouter.daemon).
// Слушает XPC mach-сервис, супервизорит ядро, сторожит tun, при смерти tun
// печатает pf-пломбу и снимает её при восстановлении.
// Состояние (apps/profile/mode) живёт в /etc/awgapprouter — GUI лишь пульт.

setvbuf(stdout, nil, _IONBF, 0)

// --version: CLI-флаг для пост-проверок установщика (без XPC, без файлов,
// без listener — напечатать и выйти)
if CommandLine.arguments.contains("--version") {
    print("app=\(appReleaseVersion) daemon=\(daemonVersion) proto=\(appRouterProtocolVersion)")
    exit(0)
}

// Доступ: mach-сервис принимает любое локальное соединение (NSXPC публичного
// «uid пира» не отдаёт), но с v15 все методы, кроме version/handshake,
// заперты до handshake контрольного ключа (ctl.key из 0700-каталога GUI).
let listener = NSXPCListener(machServiceName: Paths.machService)
listener.delegate = DaemonXPC.shared
// boot ДО resume: XPC-команды GUI не должны прилететь в неполностью
// поднятый демон (иначе две перегенерации конфига дерутся за один .tmp)
Supervisor.shared.boot()
listener.resume()
NSLog("awgapprouterd: запущен (pid %d)", ProcessInfo.processInfo.processIdentifier)

// P-0 (прогон №11): чистый выход — снять host-route резолверов с tun, иначе
// после stop launchd резолв машины останется смотреть в исчезнувший utun.
// Best-effort: crash всё равно покроет adoptAndClear на следующем буте
// (персист в etcDir/dns-routes.json). No-op C-хендлер обязателен: с дефолтным
// disposition процесс умер бы до доставки сигнала в dispatch-source.
// Г-1 (гейт 1.5.0): источники ОБЯЗАНЫ жить в top-level хранилище — локаль в
// теле цикла умирает в deinit вместе с последним strong-ref, источник
// отменяется, и no-op C-хендлер глотал SIGTERM навсегда (launchctl stop
// деградировал до SIGKILL). Конвенция кодобазы: Supervisor.routeSource.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, { _ in })
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        ResolverRouteKeeper.removeAll()
        DNSRedirectKeeper.removeAll()
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

RunLoop.main.run()
