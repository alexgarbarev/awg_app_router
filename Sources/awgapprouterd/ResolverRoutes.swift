import Foundation
import AWGAppRouterKit

/// P-0 (прогон №11): host-route системных резолверов в tun. Без них DNS к
/// LAN-резолверу уходит connected-маршрутом мимо tun, hijack-dns и dns-роли
/// его не видят, и контракт «DNS приложения через туннель» не выполняется
/// молча (на чистой сети незаметно, на fakeip-сети роутера = чёрная дыра для
/// туннельных приложений). Держим маршрут, пока tun жив; tun мёртв / демон
/// умер — маршрутов быть НЕ должно, иначе резолв машины ляжет целиком.
///
/// Живучесть: применённый список персистится в etcDir/dns-routes.json —
/// crash/SIGTERM/«launchctl stop» не дают шанса убрать маршруты из самого
/// процесса, поэтому следующий старт демона сначала усыновляет и снимает
/// персист (adoptAndClear), и только потом watchdog что-то вешает.
enum ResolverRouteKeeper {
    private static let lock = NSLock()
    private static var applied: [ResolverRoute] = []
    private static var lastSync = Date.distantPast

    /// Бут: снять маршруты, оставшиеся от прошлой жизни демона (crash,
    /// SIGTERM, stop launchd). Вызывать ДО подъёма своего tun.
    static func adoptAndClear() {
        let url = URL(fileURLWithPath: Paths.dnsRoutesState)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([ResolverRoute].self, from: data)
        else {
            // Г-6 (гейт 1.5.0): битый персист молчать не должен: applied был
            // бы пуст навсегда, и removeAll/tun-down/SIGTERM ничего не сняли
            // бы, а add() плевался бы EEXIST каждый троттл
            NSLog("awgapprouterd: !! dns-routes.json битый — удаляем без усыновления")
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard !list.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        lock.lock(); defer { lock.unlock() }
        for r in list { delete(r) }
        applied = []
        persistLocked()
        NSLog("awgapprouterd: dns-резолверы прошлой жизни сняты (\(list.count))")
    }

    /// Watchdog-тик: tun жив — применить/освежить план (троттл 60 с, force —
    /// сразу после подъёма tun и после смены сети); tun мёртв — снять всё.
    /// scutil-спавн — замыканием: тики 1 Гц не должны плодить процессы,
    /// текст читается только после прохождения троттла.
    static func sync(tunUp: Bool, force: Bool = false, tunName: String?,
                     endpoints: [String], scutil: () -> String) {
        lock.lock(); defer { lock.unlock() }
        guard tunUp, let tun = tunName, !tun.isEmpty else {
            removeAllLocked()
            return
        }
        if !force, Date().timeIntervalSince(lastSync) < 60 { return }
        // D-18 (аудит 05.12): пустой текст = сбой спавна scutil (capture даёт
        // ""), а НЕ «нет резолверов» (те — непустой текст без nameserver-строк).
        // Иначе единственный транзитный отказ process-стора снимал все
        // host-route P-0, а троттл растягивал дыру на 60 с. Как неизвестность —
        // пропускаем цикл (lastSync не трогаем: следующий тик повторит сам)
        let text = scutil()
        if text.isEmpty {
            NSLog("awgapprouterd: !! scutil --dns пуст (сбой спавна?) — план DNS не пересматриваем")
            return
        }
        lastSync = Date()
        let plan = DNSRoutePlan.plan(
            resolvers: DNSRoutePlan.resolvers(scutilText: text),
            endpoints: endpoints, tun: tun)
        // force (up-ребро, смена tun): полное переприменение — kernel сам
        // снимает маршруты при уничтжении интерфейса, и applied-срез после
        // этого врёт «маршрут есть»; diff по (ip, tun) ловит переименование
        // tun (Г-2), force ловит смерть интерфейса с тем же именем
        let d = force
            ? (remove: applied, add: plan)
            : DNSRoutePlan.diff(applied: applied, plan: plan)
        for r in d.remove { delete(r) }
        applied = applied.filter { r in
            !d.remove.contains(where: { $0.ip == r.ip && $0.tun == r.tun })
        }
        for r in d.add where add(r) { applied.append(r) }
        persistLocked()
        if !applied.isEmpty {
            NSLog("awgapprouterd: dns-резолверы в tun: %@",
                  applied.map(\.ip).joined(separator: ", "))
        }
    }

    /// Чистый выход демона (signal-hook в main): снять всё и погасить персист.
    static func removeAll() {
        lock.lock(); defer { lock.unlock() }
        removeAllLocked()
    }

    private static func removeAllLocked() {
        guard !applied.isEmpty else { return }
        let n = applied.count
        for r in applied { delete(r) }
        applied = []
        persistLocked()
        NSLog("awgapprouterd: dns-резолверы сняты с tun (\(n))")
    }

    // MARK: route(8)

    private static func add(_ r: ResolverRoute) -> Bool {
        let args = ["-n", "add"] + family(r.ip) + ["-host", r.ip,
                                                   "-interface", r.tun]
        let ok = run("/sbin/route", args) == 0
        if !ok {
            NSLog("awgapprouterd: !! host-route %@ -> %@ не встала", r.ip, r.tun)
        }
        return ok
    }

    private static func delete(_ r: ResolverRoute) {
        _ = run("/sbin/route", ["-n", "delete"] + family(r.ip) + ["-host", r.ip])
    }

    private static func family(_ ip: String) -> [String] {
        ip.contains(":") ? ["-inet6"] : []
    }

    /// pipe читаем ДО wait (урок PFFirewall: route на живой машине печатает
    /// таблицу и может упереться в буфер), watchdog 8 с.
    private static func run(_ exe: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return -1 }
        Supervisor.armSpawnWatchdog(p)   // X-4 (аудит 05.12): SIGTERM->SIGKILL
        _ = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try? out.fileHandleForReading.close()
        try? out.fileHandleForWriting.close()
        return p.terminationStatus
    }

    // MARK: персист

    private static func persistLocked() {
        let url = URL(fileURLWithPath: Paths.dnsRoutesState)
        if applied.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(applied) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}
