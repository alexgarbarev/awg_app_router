import Foundation

/// Писатель debug-дампов живых wire-байтов (гейт etcDir/route-debug).
///
/// Почему не лог: NSLog-интерполяция Swift вырезается unified log как
/// <private>, а на Tahoe режим private_data удалён из `log config` вовсе
/// (живая сессия 02.12 — гейт включён, дампов не видно). Файл 0600 рядом
/// с гейтом читает только root — wire-дампы secrets-не-содержат, но
/// лишние глаза им не нужны.
///
/// Бюджет на источник (PF_ROUTE 24, WS 8 — как в эпоху NSLog): дампим
/// первые, лимит намеренный. Записи из двух потоков демона (PF_ROUTE и
/// WS) в один файл: O_APPEND + один write() на строку — позиционирование
/// атомарно в ядре, строки не затирают друг друга; lock держит бюджет.
public final class DebugDump {
    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// epoch-мс в дампах: единая шкала с независимыми наблюдателями (pf-watch)
    public static func stamp(_ date: Date = Date()) -> String {
        String(format: "%.3f", date.timeIntervalSince1970)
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
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        return true
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }
}
