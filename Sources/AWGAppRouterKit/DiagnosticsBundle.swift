import Foundation

/// LR-32 («Сохранить диагностику» в GUI): обезвреживание и сводки — чистая
/// логика здесь, демон оркеструет только I/O. Архив предназначен для ПЕРЕ-
/// СЫЛКИ человеку (мессенджер/почта), поэтому все правила «что входит, что
/// никогда» живут тут и покрыты тестами. Эталон — spike/diag-dump.sh
/// (работает на машинах коллег с 1.1.1): все IPv4 → [IP]; box-лог — только
/// сетевая механика; серверы — имена без ключей и адресов; списки — счётчики
/// без доменов; api.secret/ключи/config.json в архив не едут никогда.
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
        "\(Int(ts.timeIntervalSince1970)),\(name),\(exit),\(latMs),\(http)"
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
}
