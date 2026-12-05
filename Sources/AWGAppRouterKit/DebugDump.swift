import Foundation

/// Писатель debug-дампов живых wire-байтов (гейт etcDir/route-debug).
///
/// Почему не лог: NSLog-интерполяция Swift вырезается unified log как
/// <private>, а на Tahoe режим private_data удалён из `log config` вовсе
/// (живая сессия 02.12 — гейт включён, дампов не видно). Файл 0600 рядом
/// с гейтом читает только root — wire-дампы secrets-не-содержат, но
/// лишние глаза им не нужны.
///
/// Бюджет на писателя — параметр (у PF_ROUTE-дампера 32): дампим первые,
/// лимит намеренный. File-handle живой очереди писателей не требует:
/// O_APPEND + один write() на строку — позиционирование атомарно в ядре,
/// строки не затирают друг друга; lock держит бюджет.
public final class DebugDump {
    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// epoch-мс в дампах: единая шкала с независимыми наблюдателями (pf-watch)
    public static func stamp(_ date: Date = Date()) -> String {
        // K-6 (аудит 05.12): String(format:) наследует локальную сессию
        // (CFFormat с NULL locale = текущая локаль): в ru-сессии GUI даёт
        // «…,250» и единая шкала с pf-watch ломается. Формируем вручную —
        // целая часть + %03d (группировки у %d без флага ' нет ни в одной
        // локали). Тест фиксирует формат ^\d{10}\.\d{3}$
        let t = max(0, date.timeIntervalSince1970)
        let sec = Int64(t)
        var ms = Int64(((t - Double(sec)) * 1000).rounded())
        var s = sec
        if ms >= 1000 { ms -= 1000; s += 1 }
        // F-06 (ревью прогон №14): %d читает 32 бита из Int64-слота — на LE
        // совпадает, формально mismatch; паддинг руками — без varargs вовсе
        let m = Int(ms)
        let pad = m < 10 ? "00\(m)" : (m < 100 ? "0\(m)" : "\(m)")
        return "\(s).\(pad)"
    }

    private let fd: Int32
    private let lock = NSLock()
    private var budget: Int

    /// Открытие не удаётся (нет каталога/прав) — писатель тихо мёртв
    /// (пишем в void), это не повод ронять то, что его использует.
    public init(path: String, budget: Int) {
        self.budget = budget
        self.fd = path.withCString { Darwin.open($0, O_WRONLY | O_APPEND | O_CREAT, 0o600) }
    }

    /// Одна строка с терминальным переводом; false — бюджет исчерпан
    /// или файл недоступен (состояние не восстанавливается намеренно).
    @discardableResult
    public func write(_ line: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0, budget > 0 else { return false }
        budget -= 1
        var bytes = Array(line.utf8)
        bytes.append(0x0a)
        // K-7 (аудит 05.12): EIO/ENOSPC/короткая запись раньше возвращали true —
        // документированный контракт лгал
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        return written == bytes.count
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }
}
