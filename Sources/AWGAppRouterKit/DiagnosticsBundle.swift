import Foundation

/// LR-32 («Сохранить диагностику» в GUI): обезвреживание и сводки — чистая
/// логика здесь, демон оркеструет только I/O. Архив предназначен для ПЕРЕ-
/// СЫЛКИ человеку (мессенджер/почта), поэтому все правила «что входит, что
/// никогда» живут тут и покрыты тестами. Эталон — spike/diag-dump.sh
/// (работает на машинах коллег с 1.1.1): все IPv4 и IPv6-адреса → [IP]; box-лог — только
/// сетевая механика, домены из него → [хост]; серверы — имена без ключей и
/// адресов; списки — счётчики без доменов; api.secret/ключи/config.json
/// в архив не едут никогда. Единый гейт записи — sanitized() (прогон №7).
public enum DiagnosticsBundle {
    public static let ipPlaceholder = "[IP]"

    /// тот же перл-паттерн, что в скрипте (\b с обеих сторон): «1.2.3.4:53»
    /// масится целиком в «[IP]:53», «1.2.3» (версия) — нет
    private static let ipv4re = try? NSRegularExpression(
        pattern: "\\b\\d{1,3}(?:\\.\\d{1,3}){3}\\b")

    public static func maskIPv4(_ text: String) -> String {
        guard let re = ipv4re else { return text }
        return re.stringByReplacingMatches(in: text, options: [],
                                           range: NSRange(location: 0, length: text.utf16.count),
                                           withTemplate: ipPlaceholder)
    }

    /// паттерны grep из скрипта: сетевая механика box + сбои. Обычные
    /// debug-строки ядра содержат посещённые домены — в архив им нельзя
    public static let boxPatterns = ["endpoint/awg", "udp bind", "ERROR", "WARN", "FATAL", "panic"]

    public static func boxLogExcerpt(_ raw: String) -> String {
        raw.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in boxPatterns.contains { line.contains($0) } }
            .joined(separator: "\n")
    }

    /// последние maxBytes байт (tail -c), отбрасывая ОБРУБАННУЮ первую
    /// строку: если отсёк ровно по началу строки — она цела и остаётся.
    /// Маска/чтение работают на целых строках
    public static func tail(_ text: String, maxBytes: Int) -> String {
        let data = Data(text.utf8)
        guard data.count > maxBytes, maxBytes > 0 else { return text }
        let cut = data.index(data.endIndex, offsetBy: -maxBytes)
        if cut == data.startIndex || data[data.index(before: cut)] == 0x0a {
            return String(decoding: data[cut...], as: UTF8.self)
        }
        let s = String(decoding: data[cut...], as: UTF8.self)
        guard let nl = s.firstIndex(of: "\n") else { return s }   // одна гигантская строка — как есть
        return String(s[s.index(after: nl)...])
    }

    /// серверы: только имя/включён. confText (ключи, endpoint, port) — никогда
    public static func serversSummary(_ servers: [ServerSpec]) -> String {
        servers.map { "name=\($0.name) enabled=\($0.enabled)" }.joined(separator: "\n")
    }

    /// списки: имя/включён/счётчики. Сами домены и cidr'ы — никогда
    public static func listsSummary(_ lists: [AddressRule]) -> String {
        lists.map {
            "\($0.name): enabled=\($0.enabled) domains=\($0.domains.count)"
                + " cidrs=\($0.cidrs.count) server=\($0.serverID)"
        }.joined(separator: "\n")
    }

    /// зондовый CSV (тот же формат, что у скрипта — его ждёт сводка и руки)
    public static let probeCSVHeader = "epoch,probe,curl_exit,lat_ms,http"

    public static func probeRow(_ ts: Date, name: String, exit: Int,
                                latMs: String, http: String) -> String {
        // G-11: имя сервера/списка — пользовательское; запятая или перевод
        // строки внутри разрушали бы CSV (его читают awk и руки)
        let safe = name.replacingOccurrences(of: ",", with: ";")
                       .replacingOccurrences(of: "\n", with: " ")
                       .replacingOccurrences(of: "\r", with: " ")
        return "\(Int(ts.timeIntervalSince1970)),\(safe),\(exit),\(latMs),\(http)"
    }

    /// {"delay":42} — вердикт туннельного зонда; timeout-ответ ядра
    /// («{"message":"timeout"}») — nil
    public static func parseDelay(json: String?) -> Int? {
        guard let json, let d = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d),
              let dict = o as? [String: Any],
              let v = dict["delay"] as? NSNumber else { return nil }
        return v.intValue
    }

    /// «  name: ok/total успешных» — awk-эквивалент сводки скрипта,
    /// поимённо (детерминированный порядок — тесты)
    public static func probesSummary(csv: String) -> String {
        var total = [String: Int]()
        var ok = [String: Int]()
        for line in csv.split(separator: "\n").dropFirst() {
            let c = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard c.count >= 5 else { continue }
            total[c[1], default: 0] += 1
            if c[4] == "OK" || c[2] == "0" { ok[c[1], default: 0] += 1 }
        }
        return total.keys.sorted()
            .map { "  \($0): \(ok[$0] ?? 0)/\(total[$0]!) успешных\n" }
            .joined()
    }

    /// имя папки/архива: diag-<дата-время>.tar.gz (тот же, что у скрипта)
    public static func dirName(ts: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "diag-" + f.string(from: ts)
    }

    /// манифест разрешённого: белый список файлов архива. Нужен и как
    /// документ, и для теста «секретов здесь нет»; демон пишет ровно это
    public static let includedFiles = ["meta.txt", "config-safe.txt", "probes.csv",
                                       "snapshots.txt", "daemon-log.tail",
                                       "box-log.tail", "summary.txt"]

    // MARK: - LR-32 триаж (прогон №7): единые гейты обезвреживания

    /// Точка отказа №2 (после генераторов секций): в запись идут ТОЛЬКО
    /// файлы из манифеста, и КАЖДЫЙ текст проходит маскирование заново
    /// (идемпотентно для уже маскированных). Тест на ней и доказывает,
    /// что ни одна секция не уезжает в архив голой (G-3/G-17/D-1)
    public static func sanitized(_ sections: [(file: String, text: String)]) -> [(file: String, text: String)] {
        sections.filter { includedFiles.contains($0.file) }
                .map { ($0.file, maskIPv4(maskIPv6($0.text))) }
    }

    /// G-4: домены вexcerpt box-лога (ERROR «no such host» и т.п.) — тот же
    /// закон приватности, что у IPv4: хост-подобные токены (≥1 буквенная
    /// метка, ≥1 точка) режутся в [хост]. Голые IPv4 сюда не попадают —
    /// их уже снял maskIPv4; версии/порты не трогает
    private static let hostre = try? NSRegularExpression(
        pattern: "\\b[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\\.[A-Za-z0-9-]*[A-Za-z][A-Za-z0-9-]*)+\\b")

    /// D-1 (прогон №8): IPv6-эндпоинты проходят maskIPv4/maskHosts насквозь
    /// (нет точек) — а sing-box печатает peer v6 в endpoint/awg и lsof-снимке.
    /// Консервативно: токен из 3+ hex-групп (сжатые «::» — тоже); маскируем
    /// только тот, что содержит буквы ИЛИ «::» — время «18:26:13» и порты
    /// проходят. Одна альтернатива на весь адрес: раздельные ветки масили
    /// «2001:db8:85a3::x» с середины, оставляя префикс наружу
    private static let v6re = try? NSRegularExpression(
        pattern: "\\b[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{0,4}){2,7}\\b")

    public static func maskIPv6(_ text: String) -> String {
        guard let re = v6re else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        re.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            let token = ns.substring(with: m.range)
            // без букв И без «::» — это не адрес (gg:gg:gg — время/порт)
            let hasLetter = token.rangeOfCharacter(from: .letters) != nil
            let compressed = token.contains("::")
            if !hasLetter && !compressed { return }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += ipPlaceholder
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// точечная замена известных хостов (эндпоинты серверов из конфига) →
    /// [хост]. Нужна для daemon-log: исторические строки ДО фикса G-2 (лог
    /// не ротируется апгрейдом) печатали hostname эндпоинта — regex-маска
    /// box-лога их не касалась, а «пришли без страха» обещано для ВСЕГО
    /// архива (прогон №8 + живой архив 04.12)
    public static func maskKnownHosts(_ text: String, hosts: [String]) -> String {
        var out = text
        for h in hosts where h.count >= 4 && h.contains(".")
                            && h.rangeOfCharacter(from: .letters) != nil {
            // IPv4-литералы — работа maskIPv4, не отсюда (защита от
            // неаккуратного вызывающего). Границы (прогон №9 G-3): без них
            // host «a.ru» съедал бы «ms.ru»/«xa.ruc»; хост матчится только
            // целиком, как доменная метка (дефис внутрь, буквы/цифры снаружи)
            let pattern = "(?<![A-Za-z0-9-])"
                + NSRegularExpression.escapedPattern(for: h)
                + "(?![A-Za-z0-9-])"
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            else { continue }
            let full = NSRange(out.startIndex..., in: out)
            out = rx.stringByReplacingMatches(in: out, range: full, withTemplate: ipPlaceholderHost)
        }
        return out
    }
    public static let ipPlaceholderHost = "[хост]"

    public static func maskHosts(_ text: String) -> String {
        guard let re = hostre else { return text }
        return re.stringByReplacingMatches(in: text, options: [],
                                           range: NSRange(location: 0, length: text.utf16.count),
                                           withTemplate: ipPlaceholderHost)
    }

    /// G-1: фильтр pmset -g log — альтернатива, а не литерал (в скрипте
    /// grep -Ei 'sleep|wake|darkwake'; darkwake покрается «wake»).
    /// D-2 (прогон №8): процессные Assertion-строки («PID 512(SomeApp) …
    /// PreventUserIdleDisplaySleep») несут ИМЕНА УСТАНОВЛЕННЫХ ПРИЛОЖЕНИЙ
    /// и pid — для вердикта «спал ли вообще» они не нужны, режем;
    /// Kernel Assertions (имена драйверов) остаются
    public static func pmsetSleepFilter(_ lines: [String]) -> [String] {
        lines.filter { line in
            let l = line.lowercased()
            guard l.contains("sleep") || l.contains("wake") else { return false }
            return !line.contains("Assertions PID")
                && !(l.contains("pid ") && l.contains("assertion"))
        }
    }
}
