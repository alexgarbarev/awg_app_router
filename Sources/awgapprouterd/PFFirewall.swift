import Foundation
import AWGAppRouterKit

/// Обёртка над pfctl. Уроки v9 зафиксированы в ConfigBuilder.pfEmergencyRules:
/// правила только quick и вставляются ПЕРЕД anchor "com.apple/*".
///
/// Состав активного ruleset'а держим в памяти и пересобираем ЦЕЛИКОМ при любом
/// изменении: сток /etc/pf.conf + аварийный блок + временный socket-reset +
/// правила перехвата DNS (P-12). Раньше unseal() грузил голый /etc/pf.conf и
/// снёс бы перехват DNS, а loadTemp() — всё остальное.
/// R-3 (ревью PR #1): чем закончилось снятие остатков перехвата DNS на буте.
/// Различать обязательно: «снимать нечего» и «снять не удалось» оба давали
/// false, и неудача оставалась без лога и без повтора.
enum StaleDrop {
    case none      // наших правил в активном ruleset нет
    case dropped   // правила были и сняты
    case failed    // правила были, снять не удалось — нужен повтор
}

enum PFFirewall {
    private struct State {
        var emergency: String?
        var temp: String?
        var dnsRedirect: String?
    }

    private static let lock = NSLock()
    private static var state = State()

    /// ВАЖНО: читать pipe ДО waitUntilExit — pfctl -k/-K печатает убитые
    /// состояния построчно, на живой машине это >64 КБ (pipe buffer): ребёнок
    /// встанет на write, родитель на wait — взаимная блокировка навсегда
    /// (именно так встал applyQ и все XPC-кнопки GUI давали «демон не
    /// отвечает», а удалённое приложение оставалось заблокированным).
    /// Watchdog 8 с — зависший pfctl не должен вешать applyQ.
    private static func pfctl(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return (-1, "\(error)") }
        Supervisor.armSpawnWatchdog(p)   // X-4 (аудит 05.12): SIGTERM->SIGKILL
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try? out.fileHandleForReading.close()
        try? out.fileHandleForWriting.close()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// pf включён? (нужен хук, иначе блок не работает)
    static func ensureEnabled() {
        let (rc, out) = pfctl(["-s", "info"])
        if rc == 0 && !out.contains("Status: Active") {
            _ = pfctl(["-E"])
        }
    }

    static func seal(emergencyRules: String) -> Bool {
        ensureEnabled()
        try? emergencyRules.write(toFile: Paths.pfEmergency, atomically: true, encoding: .utf8)
        return mutate { $0.emergency = emergencyRules; $0.temp = nil }
    }

    static func unseal() {
        _ = mutate { $0.emergency = nil; $0.temp = nil }
    }

    /// Временный ruleset поверх стокового с tuple-блоками для залипших прямых
    /// сокетов (Supervisor.killStickyDirect). Откатывает вызывающий: seal
    /// (если tun мёртв) или unseal. Аварийный блок и перехват DNS при этом
    /// СОХРАНЯЮТСЯ — раньше loadTemp грузил сток + блок и рвал защиту.
    @discardableResult
    static func loadTemp(_ block: String) -> Bool {
        ensureEnabled()
        return mutate { $0.temp = block }
    }

    /// P-12: правила перехвата DNS системного резолвера в tun.
    static func setDNSRedirect(_ rules: String) -> Bool {
        ensureEnabled()
        return mutate { $0.dnsRedirect = rules }
    }

    @discardableResult
    static func clearDNSRedirect() -> Bool {
        mutate { $0.dnsRedirect = nil }
    }

    /// Бут: убрать правила перехвата DNS, оставшиеся от прошлой жизни демона.
    /// Аварийный блок при этом снимать нельзя (tun может быть мёртв) — если он
    /// активен, пересобираем сток + блок из файла.
    /// R-3 (ревью PR #1): результат различается — «снимать нечего» и «снять не
    /// удалось» больше не сливаются в false, иначе неудачу никто не повторял.
    static func dropStaleDNSRedirect() -> StaleDrop {
        let (_, sr) = pfctl(["-sr"])
        // Q-6 (ревью PR #1): признак — форма НАШЕГО правила (см.
        // DNSRedirectPlan.hasStaleRedirect), а не голое `route-to`: на машине
        // с чужим pf-конфигом сброс ruleset к стоку снёс бы его правила.
        guard DNSRedirectPlan.hasStaleRedirect(pfctlRules: sr) else { return .none }
        let ok: Bool
        if sr.contains("block drop out quick inet"),
           let rules = try? String(contentsOfFile: Paths.pfEmergency, encoding: .utf8) {
            ok = mutate { $0.emergency = rules; $0.temp = nil; $0.dnsRedirect = nil }
        } else {
            ok = mutate { $0.emergency = nil; $0.temp = nil; $0.dnsRedirect = nil }
        }
        return ok ? .dropped : .failed
    }

    /// Есть ли правила перехвата DNS в активном ruleset (их мог стереть ALF,
    /// админский `pfctl -f` или чужой VPN-клиент — состояние в памяти не
    /// доказательство, тот же класс, что у аварийного блока).
    ///
    /// Признак — строка с `route-to` в наш tun и портом 53 (Q-6, см.
    /// DNSRedirectPlan.hasRedirect), а НЕ `user _mdnsresponder`: pfctl печатает
    /// клаузу пользователя числом (`user = 65`), и проверка по имени давала
    /// ложное «правила исчезли» раз в минуту — с перезагрузкой ruleset и
    /// сбросом системного DNS-кэша. Подстрока по всему выводу вдобавок ловила
    /// `utun4` в `utun40`.
    static func isDNSRedirectActive(tun: String) -> Bool {
        let (_, sr) = pfctl(["-sr"])
        return DNSRedirectPlan.hasRedirect(pfctlRules: sr, tun: tun)
    }

    /// Есть ли наш блок в активном ruleset (его мог стереть ALF/перезагрузка конфига).
    static func isSealed() -> Bool {
        let (_, out) = pfctl(["-sr"])
        return out.contains("block drop out quick inet")
    }

    /// Сбросить ВСЕ состояния pf: старые «прямые» сокеты, established ДО
    /// подъёма TUN, не попадают в ядро (clash их не видит, а pf не матчит
    /// по процессу) — дотекают мимо туннеля, пока не умрут. Убийство состояний
    /// заставляет приложения прозрачно переподключиться уже через tun.
    /// Операция редкая (только включение туннеля), обрыв на секунду.
    static func killStates() {
        ensureEnabled()
        var rc: Int32 = -1
        for (flag, net) in [("-k", "0.0.0.0/0"), ("-K", "0.0.0.0/0"),
                             ("-k", "::/0"), ("-K", "::/0")] {
            (rc, _) = pfctl([flag, net])
        }
        NSLog("awgapprouterd: pf state flush (rc=\(rc))")
    }

    // MARK: - сборка ruleset

    /// Изменить состояние и перезагрузить ruleset. Отказ загрузки откатывает
    /// состояние в памяти: иначе демон считал бы правила применёнными, а pf
    /// держал бы старый набор (худший случай — «перехват включён» в логах при
    /// мёртвом правиле).
    private static func mutate(_ change: (inout State) -> Void) -> Bool {
        lock.lock()
        let prev = state
        change(&state)
        lock.unlock()
        if apply() { return true }
        lock.lock(); state = prev; lock.unlock()
        return false
    }

    @discardableResult
    private static func apply() -> Bool {
        // D-15 (аудит 05.12): сбой чтения /etc/pf.conf (EMFILE — задокументированный
        // класс кодобазы) молча деградировал в пустую базу: грузился ruleset
        // ТОЛЬКО из нашего блока — тихое уничтожение админской конфигурации.
        // Отказ честнее.
        guard let base = try? String(contentsOfFile: "/etc/pf.conf", encoding: .utf8) else {
            NSLog("awgapprouterd: !! pf: /etc/pf.conf не читается — ruleset ОТМЕНЁН")
            return false
        }
        lock.lock()
        let blocks = [state.emergency, state.temp, state.dnsRedirect]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        lock.unlock()
        let joined = blocks.joined(separator: "\n")
        var out = ""
        var inserted = false
        for line in base.split(separator: "\n", omittingEmptySubsequences: false) {
            if !inserted && line.hasPrefix("anchor ") {
                if !joined.isEmpty { out += joined + "\n" }
                inserted = true
            }
            out += line + "\n"
        }
        if !inserted && !joined.isEmpty { out += joined + "\n" }
        // F-2 (ревью PR #1): отказ записи — тоже отказ. Молчаливый `try?`
        // оставлял на диске ПРЕЖНИЙ ruleset: `pfctl -nf/-f` на нём проходили,
        // и вызывающий верил, что правила сняты (или применены), хотя pf
        // держит старый набор.
        do {
            try out.write(toFile: Paths.pfActive, atomically: true, encoding: .utf8)
        } catch {
            NSLog("awgapprouterd: !! pf: %@ не записан (%@) — ruleset ОТМЕНЁН",
                  Paths.pfActive, String(describing: error))
            return false
        }
        let (rc, err) = pfctl(["-nf", Paths.pfActive])
        guard rc == 0 else {
            NSLog("awgapprouterd: !! pf: ruleset не прошёл проверку: %@", err)
            return false
        }
        let (rc2, err2) = pfctl(["-f", Paths.pfActive])
        if rc2 != 0 { NSLog("awgapprouterd: pfctl -f failed: %@", err2) }
        return rc2 == 0
    }
}
