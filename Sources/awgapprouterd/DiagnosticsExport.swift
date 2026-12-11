import Foundation
import AWGAppRouterKit
import Darwin

/// LR-32 («Сохранить диагностика» в окне «Диагностика»): обезвреженный
/// архив на Рабочем столе консольного пользователя — для пересылки
/// (мессенджер/почта) без страха светить ключи, адреса и посещённые домены.
/// Урезанный эквивалент spike/diag-dump.sh: раунд зондов вместо 10-минутного
/// мониторинга; все правила маски — DiagnosticsBundle (Kit, тесты).
///
/// Дисциплина: НИЧЕГО не меняем (только чтение), каждый subprocess через
/// capture() (pipe-чтение до wait, watchdog 8 с), I/O вне applyQ/eventQ —
/// вызывается только с XPC-очереди (userInitiated). Временная папка —
/// 0700 root в /private/tmp; на стол архив кладётся через O_EXCL|O_NOFOLLOW
/// (final-компонент защищён; подмена САМОГО каталога Desktop симлинком —
/// осознанно принятый риск того же класса, что малварь от имени юзера — G-12)
/// и передаётся владельцу через fchown с проверкой результата.
extension Supervisor {
    struct DiagResult { let ok: Bool; let msg: String }

    func exportDiagnostics() -> DiagResult {
        guard let user = Self.diagConsoleUser() else {
            return DiagResult(ok: false, msg: "не нашёл консольного пользователя (/dev/console)")
        }
        let t0 = Date()   // G-8: внутренний бюджет — до GUI-таймаута (120 с)
        let fm = FileManager.default
        let now = Date()
        let name = DiagnosticsBundle.dirName(ts: now)
        let dir = "/private/tmp/" + name
        do {
            // имя предсказуемо (секунды) — если что-то уже заняло его,
            // НЕ преследуем и НЕ перезаписываем: fail-closed, повтор позже
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            return DiagResult(ok: false, msg: "рабочая папка уже занята — подожди секунду и повтори")
        }
        // G-15: архив пишется НЕ внутрь архивируемого дерева (поведение bsdtar
        // при self-inclusion не верифицировано) — соседняя 0700 папка
        let pack = dir + "-pack"
        do {
            try fm.createDirectory(atPath: pack, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            try? fm.removeItem(atPath: dir)
            return DiagResult(ok: false, msg: "не удалось создать staging — повтори")
        }
        defer { try? fm.removeItem(atPath: dir); try? fm.removeItem(atPath: pack) }
        var contents: [(file: String, text: String)] = [
            ("meta.txt", metaSection(now: now, t0: t0)),
            ("config-safe.txt", configSafeSection(now: now)),
            ("probes.csv", probeRound(now: now, t0: t0)),
            ("snapshots.txt", snapshotsSection()),
            // hostname-гейт для исторических строк демона (прогон №8 + живой
            // архив 04.12): лог не ротируется апгрейдом, до G-2 хост писался
            // в NSLog — вырезаем точные эндпоинт-хосты текущего конфига
            ("daemon-log.tail", Self.maskedTail(path: Paths.daemonLog, maxBytes: 2_000_000,
                                                boxFilter: false, hosts: diagKnownHosts())),
            ("box-log.tail", Self.maskedTail(path: Paths.boxLog, maxBytes: 4_000_000,
                                             boxFilter: true)),
        ]
        // D-5 (прогон №8): поиск по имени, а не позиции в литерал-массиве
        let probesCSV = contents.first { $0.file == "probes.csv" }?.text ?? ""
        let summary = "сводка зондов:\n"
            + DiagnosticsBundle.probesSummary(csv: probesCSV)
            + "трактовка: tun:* падают при живом direct-gstatic = мёртвый туннель\n"
            + "(если всё живо — симптома сейчас нет; укажи, когда он был)\n"
        contents.append(("summary.txt", summary))
        // G-3/G-17: единый гейт — в запись идут только файлы манифеста, и
        // КАЖДЫЙ текст повторно проходит maskIPv4 (идемпотентно для уже
        // маскированных секций; config-safe/probes/summary были голыми)
        contents = DiagnosticsBundle.sanitized(contents)
        for item in contents {
            let p = dir + "/" + item.file
            do {   // G-5: тихая try? рождала «успешный» неполный архив
                try Data(item.text.utf8).write(to: URL(fileURLWithPath: p), options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
            } catch {
                return DiagResult(ok: false, msg: "не удалось записать секцию \(item.file) — повтори")
            }
        }

        // tar пишёт в НАШУ 0700 папку (чужие пути не трогаем вовсе)
        let archTmp = pack + "/out.tar.gz"
        // G-5/G-15: exit-код tar обязан быть проверен (capture() его глотает);
        // выходной файл — вне архивируемого дерева (pack, не dir)
        guard Self.runChecked("/usr/bin/tar", ["-C", "/private/tmp", "-czf", archTmp, name]),
              let sz = (try? fm.attributesOfItem(atPath: archTmp))?[.size] as? Int, sz > 0
        else {
            return DiagResult(ok: false, msg: "tar не выдал архив (диск? перегрузка) — повтори")
        }
        guard let src = FileHandle(forReadingAtPath: archTmp) else {
            return DiagResult(ok: false, msg: "архив пропал сразу после сборки — повтори")
        }
        defer { try? src.close() }
        let base = fm.fileExists(atPath: user.home + "/Desktop")
            ? user.home + "/Desktop" : user.home
        // коллизия имени (повтор в ту же секунду) — суффикс, не перезапись
        for n in 0..<5 {
            let dest = n == 0 ? "\(base)/\(name).tar.gz" : "\(base)/\(name)-\(n + 1).tar.gz"
            let fd = dest.withCString {
                Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            }
            guard fd >= 0 else {
                if errno == EEXIST { continue }
                return DiagResult(ok: false, msg: "не удалось создать файл на Рабочем столе (errno \(errno))")
            }
            var ok = true
            var why = "запись архива оборвалась (диск?)"
            while ok {
                // G-5: раньше ошибка чтения = тихий EOF (try? → nil → break
                // → ok=true → «сохранено» на обрезанный архив)
                let chunk: Data?
                do { chunk = try src.read(upToCount: 131_072) }
                catch { ok = false; why = "чтение архива дало ошибку (errno \(errno))"; break }
                guard let c = chunk, !c.isEmpty else { break }   // настоящий EOF
                let written = c.withUnsafeBytes { b in
                    Darwin.write(fd, b.baseAddress, b.count)
                }
                if written != c.count { ok = false; why = "диск на Рабочем столе не принял данные" }
            }
            // G-6: root-файл 0600 без смены владельца = «сохранено», которое
            // нельзя открыть; честный отказ вместо тихого мусора на столе
            if ok && fchown(fd, user.uid, user.gid) != 0 {
                ok = false
                why = "не удалось передать архив владельцу (errno \(errno))"
            }
            Darwin.close(fd)
            guard ok else {
                try? fm.removeItem(atPath: dest)
                return DiagResult(ok: false, msg: why + " — повтори")
            }
            NSLog("awgapprouterd: диагностика: архив сохранён (%@, %d с)", name + ".tar.gz",
                  Int(Date().timeIntervalSince(t0)))
            return DiagResult(ok: true, msg: dest)
        }
        return DiagResult(ok: false, msg: "на Рабочем столе уже лежит 5 архивов этого имени — разберись и повтори")
    }

    /// subprocess с проверкой exit-кода (tar; stdout/stderr в nullDevice —
    /// пайпов нет, дисциплина capture() про чтение до wait не применима)
    private static func runChecked(_ exe: String, _ args: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return false }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
            guard proc.isRunning else { return }
            proc.terminate()   // SIGTERM
            // D-3 (прогон №8): неубиваемый/D-state tar ровно тот случай,
            // ради которого ветка («диск?») — через 3 с SIGKILL, иначе
            // waitUntilExit вешает поток экспорта навсегда
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            }
        }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    /// G-8: мягкий внутренний бюджет экспорта — GUI ждёт 120 с; дольше 100 с
    /// тянуть смысла нет, остатки зондов помечаются, а не молчат
    private static func overBudget(_ t0: Date) -> Bool {
        Date().timeIntervalSince(t0) > 100
    }

    // MARK: - секции архива

    /// консольный пользователь: владелец /dev/console (мы root — stat+cт
    /// доступны), home из базы пользователей. Никаких subprocess.
    private static func diagConsoleUser() -> (uid: uid_t, gid: gid_t, home: String)? {
        var st = stat()
        // без квалификатора — как ControlKey.consoleKeyPath: с «Darwin.» Swift
        // выбирает init struct-stat (0 аргументов) вместо функции (замер here)
        guard stat("/dev/console", &st) == 0, st.st_uid != 0 else { return nil }
        guard let pw = getpwuid(st.st_uid) else { return nil }
        return (st.st_uid, pw.pointee.pw_gid, String(cString: pw.pointee.pw_dir))
    }

    /// хвост файла логов → (для box — фильтр сетевой механики + маска
    /// доменов) → маска IPv4. G-16: читаем по seek от конца, а не файл целиком
    /// (недельный verbose-лог не должен ложиться в RAM root-демона);
    /// G-7: декод lossy — битой байт не превращает секцию в ложь
    /// «(не удалось прочитать)» (скрипт-эталон терпим к байтам: tail -c/grep -a)
    private static func maskedTail(path: String, maxBytes: Int, boxFilter: Bool,
                                  hosts: [String] = []) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else {
            return "(не удалось прочитать \(path))\n"
        }
        defer { try? fh.close() }
        var text: String
        do {
            let size = try fh.seekToEnd()
            let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
            try fh.seek(toOffset: start)
            let data = fh.readDataToEndOfFile()
            text = String(decoding: data, as: UTF8.self)          // lossy
            if start > 0, let nl = text.firstIndex(of: "\n") {   // осколок строки на границе
                text = String(text[text.index(after: nl)...])
            }
        } catch {
            return "(не удалось прочитать \(path))\n"
        }
        if boxFilter {
            text = DiagnosticsBundle.boxLogExcerpt(text)
            text = DiagnosticsBundle.tail(text, maxBytes: 500_000)
            // G-4: ERROR/WARN-строки ядра содержат FQDN («no such host» и
            // пр.) — обещание «посещённые домены не едут» держится только
            // с этой маской; голые IPv4 уже сняты ниже
            text = DiagnosticsBundle.maskHosts(text)
        }
        if !boxFilter && !hosts.isEmpty {
            text = DiagnosticsBundle.maskKnownHosts(text, hosts: hosts)
        }
        return DiagnosticsBundle.maskIPv4(text) + "\n"
    }

    /// эндпоинт-хосты серверов из конфига (не IPv4-литералы — те режет
    /// маска адресов; не имена — они в архиве легальны)
    private func diagKnownHosts() -> [String] {
        loadServers().compactMap { spec in
            guard let p = try? spec.profile() else { return nil }
            let h = p.endpointHost
            return h.isEmpty || h.rangeOfCharacter(from: .letters) == nil ? nil : h
        }
    }

    private func metaSection(now: Date, t0: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        var s = "снят \(f.string(from: now))\n"
        s += "демон \(daemonVersion) proto \(appRouterProtocolVersion)\n"
        s += "mode=\(mode.rawValue) box=\(currentBoxPid()) tun=\(lastState.tunUp) sealed=\(sealed)\n"
        s += capture("/usr/bin/sw_vers", []).prefix(2000)
        s += capture("/usr/sbin/sysctl", ["hw.model", "machdep.cpu.brand_string"])
        s += capture("/usr/bin/uptime", [])
        let pkgs = capture("/usr/sbin/pkgutil", ["--pkgs"])
            .split(separator: "\n").filter { $0.lowercased().contains("awg") }
        for p in pkgs where !Self.overBudget(t0) {   // G-8: pkgutil по 8 с на пакет
            s += capture("/usr/sbin/pkgutil", ["--pkg-info", String(p)])
        }
        s += "--- pmset custom ---\n" + capture("/usr/bin/pmset", ["-g", "custom"])
        // G-1: раньше фильтр был ЛИТЕРАЛОМ «sleep |wake |darkwake» (в скрипте
        // grep -Ei, а не подстрочник) — секция сна всегда выходила пустой
        let sleepLog = DiagnosticsBundle.pmsetSleepFilter(
                capture("/usr/bin/pmset", ["-g", "log"]).split(separator: "\n").map(String.init)
            ).suffix(100)
        s += "--- сон/пробуждение (последние) ---\n" + sleepLog.joined(separator: "\n") + "\n"
        if let v = clashAPIGet("/version") { s += "clash_api=\(v.prefix(300))\n" }
        return DiagnosticsBundle.maskIPv4(s)
    }

    /// конфигурация без тайн: флаги, имена, счётчики. Ключи (confText),
    /// адреса серверов, домены списков, api.secret — никогда
    private func configSafeSection(now: Date) -> String {
        let fm = FileManager.default
        var s = "mode = \(mode.rawValue)\n"
        s += "global_choice = \(globalChoice)\n"
        s += "enabled = \(fm.fileExists(atPath: Paths.enabledFlag) ? "есть" : "нет")\n"
        s += "autoconnect = \(fm.fileExists(atPath: Paths.autoConnect) ? "есть" : "нет")\n"
        // v21: галочка «перехват системного DNS» — факт файла-гейта
        s += "dns-intercept = \(fm.fileExists(atPath: Paths.dnsIntercept) ? "есть" : "нет")\n"
        // off-ack — только факт и возраст (НЕ содержимое: токен одноразовый,
        // в архив он не едет ни в каком виде). Возраст — намеренно: для
        // поддержки «когда именно защита падала» ценнее риска подсказки;
        // кто захочет скрыть — просто не жмёт «Сохранить диагностику» (G-13)
        if let attrs = try? fm.attributesOfItem(atPath: Paths.offToken),
           let mtime = attrs[.modificationDate] as? Date {
            s += "off-ack = есть (\(Int(now.timeIntervalSince(mtime))) с назад)\n"
        } else {
            s += "off-ack = нет\n"
        }
        s += "diagnostics = \(fm.fileExists(atPath: Paths.diagnosticsGate) ? "вкл" : "выкл")\n"
        s += "--- списки (имена/вкл/кол-во записей; без содержимого) ---\n"
        s += DiagnosticsBundle.listsSummary(loadLists()) + "\n"
        s += "--- серверы (только имена/вкл; ключи и адреса НЕ выгружаем) ---\n"
        s += DiagnosticsBundle.serversSummary(loadServers()) + "\n"
        return s
    }

    /// ОДИН раунд зондов (мониторинг 10x — удел diag-dump.sh на живом
    /// симптоме). Порядок: direct → списки → туннели (ядро). Результат
    /// списочных зондов записывается ПО ИМЕНИ СПИСКА: домены из архива
    /// не светим (тот же закон, что у box-лога)
    private func probeRound(now: Date, t0: Date) -> String {
        var rows = [DiagnosticsBundle.probeCSVHeader]
        rows.append(Self.probeURL("direct-gstatic",
                                  "https://www.gstatic.com/generate_204", now: now))
        for l in loadLists().filter({ $0.enabled && !$0.domains.isEmpty }).prefix(3) {
            if Self.overBudget(t0) {   // G-8: не превращать GUI в «демон молчит 2 мин»
                rows.append(DiagnosticsBundle.probeRow(now, name: "note", exit: 0,
                                                       latMs: "-", http: "BUDGET-LISTS"))
                break
            }
            let host = l.domains[0].replacingOccurrences(of: "*.", with: "")
                          .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !host.isEmpty else { continue }
            rows.append(Self.probeURL("list:\(l.name)", "https://\(host)/", now: now))
        }
        if let body = clashAPIGet("/proxies", recvTimeout: 3),
           let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let proxies = obj["proxies"] as? [String: [String: Any]] {
            let tun = proxies.filter {
                let t = ($0.value["type"] as? String)?.lowercased() ?? ""
                return t == "awg" || t == "wireguard"
            }.sorted { $0.key < $1.key }
            for (tname, _) in tun {
                if Self.overBudget(t0) {
                    rows.append(DiagnosticsBundle.probeRow(now, name: "note", exit: 0,
                                                           latMs: "-", http: "BUDGET-TUN"))
                    break
                }
                // G-10: .urlPathAllowed оставляет «?/» — имя туннеля с ними
                // ломало query зонда; паритет со скриптом: safe = unreserved
                let enc = tname.addingPercentEncoding(
                    withAllowedCharacters: CharacterSet(charactersIn:
                        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? tname
                let t0 = Date()
                // ядро само гонит generate_204 ЧЕРЕЗ сервер — зонд не зависит
                // от списков и приложений (главный вопрос «туннель мёртв?»)
                let r = clashAPIGet("/proxies/\(enc)/delay"
                                    + "?url=http%3A%2F%2Fclients3.google.com%2Fgenerate_204&timeout=4000",
                                    recvTimeout: 6)
                if let delay = DiagnosticsBundle.parseDelay(json: r) {
                    rows.append(DiagnosticsBundle.probeRow(t0, name: "tun:\(tname)",
                                                           exit: 0, latMs: "\(delay)", http: "OK"))
                } else {
                    rows.append(DiagnosticsBundle.probeRow(t0, name: "tun:\(tname)",
                                                           exit: 90, latMs: "-", http: "FAIL"))
                }
            }
        }
        return rows.joined(separator: "\n") + "\n"
    }

    /// HTTPS-зонд с дедлайном (7 — connect/DNS, 28 — таймаут: коды curl,
    /// их читает сводка и привыкшие руки). Хост в результат НЕ попадает
    private static func probeURL(_ name: String, _ url: String, now: Date) -> String {
        let t0 = Date()
        func row(_ exit: Int, _ http: String) -> String {
            DiagnosticsBundle.probeRow(t0, name: name, exit: exit,
                                       latMs: String(Int(Date().timeIntervalSince(t0) * 1000)),
                                       http: http)
        }
        guard let u = URL(string: url) else { return row(3, "-") }
        var req = URLRequest(url: u)
        req.timeoutInterval = 6
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var code = -1
        var failed = false
        let task = URLSession.shared.dataTask(with: req) { _, resp, err in
            if err != nil { failed = true }
            code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if err == nil, code < 0 { failed = true }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 8) == .timedOut {
            task.cancel()
            return row(28, "-")
        }
        return failed ? row(7, "-") : row(0, "\(code)")
    }

    private func snapshotsSection() -> String {
        let bp = currentBoxPid()
        var s = "---- box_pid=\(bp)\n"
        let ifc = capture("/sbin/ifconfig", ["-a"])
            .split(separator: "\n")
            .filter { $0.hasPrefix("utun") || $0.contains("inet ") }
            .prefix(30)
        s += ifc.joined(separator: "\n") + "\n"
        s += capture("/sbin/route", ["-n", "get", "default"])
            .split(separator: "\n")
            .filter { $0.contains("interface:") || $0.contains("gateway:") }
            .joined(separator: "\n") + "\n"
        let routes = capture("/usr/sbin/netstat", ["-rn", "-f", "inet"])
            .split(separator: "\n").filter { $0.contains("utun") }.count
        s += "routes_via_utun=\(routes)\n"
        if bp > 0 {
            // UDP-пиры ядра (агрегат, как в скрипте): порты наружу видны,
            // адреса — нет (маска ниже снесёт IPv4)
            var counts = [String: Int]()
            for line in capture("/usr/sbin/lsof", ["-nP", "-iUDP", "-a", "-p", "\(bp)"])
                .split(separator: "\n").dropFirst() {
                let c = line.split(separator: " ", omittingEmptySubsequences: true)
                guard c.count >= 9 else { continue }
                counts["\(c[7]) \(c[8])", default: 0] += 1
            }
            for (k, n) in counts.sorted(by: { $0.value > $1.value }).prefix(8) {
                s += "  \(n) \(k)\n"
            }
        }
        s += "--- awg-строки box-лога (последние 15) ---\n"
        s += Self.maskedTail(path: Paths.boxLog, maxBytes: 4_000_000, boxFilter: true)
            .split(separator: "\n").filter { $0.contains("endpoint/awg") }
            .suffix(15).joined(separator: "\n") + "\n"
        return DiagnosticsBundle.maskIPv4(s)
    }
}
