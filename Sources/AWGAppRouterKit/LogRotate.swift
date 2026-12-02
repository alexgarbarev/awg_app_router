import Foundation

/// LR-40 слой 2 (ревью 02.12 G-3/G-4): логи демона и ядра растут вечным
/// append — launchd льёт stderr в daemonLog, box пишется `>> boxLog`.
/// Healthy-прогон на warning/✗ почти молчит, но crash-loop (launchd
/// KeepAlive перезапускает демона вечно) раздувает файл мгновенно. Ротацию
/// через newsyslog заказать нельзя — мы не владеем системной конфигурацией
/// и не можем требовать правку /etc от установщика без нужды. Страж — сам
/// демон: трим на старте (главный случай — crash-loop именно перезапускается)
/// и часовой guard на тике.
///
/// ЧЕСТНО про copytruncate: файл открыт чужим fd на append (launchd, `>>`).
/// O_APPEND пишет в конец — дыр нет; если бы writer был НЕ append, после
/// truncate следующий записался бы на старый offset и файл стал бы дырявым
/// (логические байты, не дисковые) — guard через колпак просто повторил бы
/// трим на следующем часе. Худшее — косметика, диск не горит. Доказательства,
/// что launchd открывает StandardErrorPath именно с O_APPEND, не читали —
/// для `sh >>` это верно по обещанию shell (R2 слепая зона №3).
///
/// Межстрочная потеря (R2-8): между чтением хвоста и truncate+write байты,
/// дописанные writer'ом, теряются; fsync нет. Допускаем сознательно: журнал,
/// не гарантийный журнал транзакций. ДВА параллельных трима одного файла —
/// уже нет (могли перетереть друг друга): все вызовы сериализованы очередью
/// awgapprouter.hygiene внутри демона — сюда из Supervisor попадает не более
/// одного трима одновременно.
public enum LogRotate {
    /// Если файл больше maxBytes — оставить только последние keepBytes,
    /// выровняв начало на ближайную строку. true — файл был изменён.
    /// Ошибки I/O глотает молча (страж не должен ронять то, что оберегает),
    /// отсутствие файла — не ошибка.
    @discardableResult
    public static func trimIfOversized(_ path: String, maxBytes: Int, keepBytes: Int) throws -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int, size > maxBytes else { return false }
        // читаем ТОЛЬКО хвост (seek), не весь файл — колпаки мебибайтные
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let tailStart = size - keepBytes
        guard tailStart >= 0, (try? fh.seek(toOffset: UInt64(tailStart))) != nil else { return false }
        guard var tail = try? fh.readToEnd(), !tail.isEmpty else { return false }
        // выравниваем на первую строку в хвосте; строк нет (монстр-паника) —
        // сохраняем огрызок как есть: лучше часть, чем ничего
        if let nl = tail.firstIndex(of: 0x0A) {
            tail = tail[tail.index(after: nl)...]
        }
        // запись: truncate в тот же inode (rename убил бы append-fd writers)
        guard let wh = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? wh.close() }
        do {
            try wh.truncate(atOffset: 0)
            try wh.write(contentsOf: tail)
            return true
        } catch {
            return false
        }
    }

    /// Полный «обнуляющий» вариант трима: вместо хвоста остаётся ТОЛЬКО
    /// маркерная строка. Для наследия прежних версий, где полные файлы —
    /// приватный мусор: R2-2 (прогон №2) замерил живьём 59 МиБ box.log эпохи
    /// log.level=debug — десятки мегабайт посещённых доменов в world-readable
    /// файле; сохранять из них «хвост» при апгрейде нельзя. Вызывается однократно
    /// на старте нового демона; под колпаком — не трогает вообще.
    @discardableResult
    public static func wipeIfOversized(_ path: String, maxBytes: Int) throws -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int, size > maxBytes else { return false }
        guard let wh = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? wh.close() }
        let marker = "(stale oversized log wiped by awgapprouterd at startup — LR-40/R2-2)\n"
        do {
            try wh.truncate(atOffset: 0)
            try wh.write(contentsOf: Data(marker.utf8))
            return true
        } catch {
            return false
        }
    }
}
