import AppKit
import Foundation

/// Файловый journal GUI (LR-14, живой ревью 1.1.5: «в диагностике нет ничего
/// про клики»).
///
/// Почему файл, а не NSLog/unified log: контрольный эксперимент на машине
/// ревьюера (MARKER-бинарь: NSLog виден в stderr, но `log show` не находит
/// строку вообще) — на macOS 26 NSLog наших процессов в unified log не
/// попадает. Значит секция «gui (unified)» в Диагностике была фантомом с
/// самого рождения — логи first-mouse/stateProbe физически некуда было
/// писать (NSLog в stderr дожил: виден только при запуске из терминала).
/// Единственный проверяемый канал — обычный файл, который пишем сами:
/// `~/Library/Logs/AWGAppRouter/gui.log`.
///
/// Формат строки: «yyyy-MM-dd HH:mm:ss текст» — ровно то, что понимает
/// DiagnosticsWindow.timestampFilter (общий формат с логом демона).
public enum GuiLog {
    private static let q = DispatchQueue(label: "awgapprouter.guilog")
    private static let maxBytes = 512 * 1024
    private static let keepBytes = 256 * 1024

    /// для тестов: перенаправить журнал во временный файл (production — nil)
    public static var pathOverride: String?

    public static var path: String {
        if let p = pathOverride { return p }
        let dir = ("~/Library/Logs/AWGAppRouter" as NSString).expandingTildeInPath
        return (dir as NSString).appendingPathComponent("gui.log")
    }

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// LR-34: XPC-трассировка — тот же префикс + миллисекунды (порядок
    /// событий внутри секунды; первые 19 символов timestampFilter читает)
    private static let fmtMs: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// LR-40 (запрос пользователя 02.12: «не хочу заполнять чужой диск,
    /// изнашивать SSD и тратить CPU»): journal и XPC-трасса пишутся только
    /// с флагом диагностики — по умолчанию тишина. Включение:
    /// `defaults write com.awgapprouter.app diag.trace -bool true` (перезапуск
    /// GUI; позже прирастёт галочкой LR-32). Сбойные строки — always() —
    /// пишутся всегда: gui.log единственный канал пользователя сообщить
    /// о «немом» XPC.
    public static let diagKey = "diag.trace"
    public static var diagnosticsEnabled: Bool {
        UserDefaults.standard.bool(forKey: diagKey)
    }

    /// journal обязан переживать молчание unified log — пишем в файл и дублим
    /// в NSLog (stderr-канала достаточно при запуске из терминала).
    /// LR-40: молчит без флага диагностики
    public static func line(_ s: String) {
        guard diagnosticsEnabled else { return }
        q.async { write(s, fmt: fmt) }
    }

    /// строки, пишутся безусловно: сбои, отказы handshake, потеря снимков —
    /// то, что пользователь пришлёт в поддержке
    public static func always(_ s: String) {
        q.async { write(s, fmt: fmt) }
    }

    /// трассировка XPC-потока (LR-34): события с точностью до мс.
    /// LR-40: молчит без флага диагностики
    public static func trace(_ s: String) {
        guard diagnosticsEnabled else { return }
        q.async { write(s, fmt: fmtMs) }
    }

    /// дождаться всех отложенных записей (тесты; в UI не нужен)
    public static func flush() { q.sync {} }

    private static func write(_ s: String, fmt: DateFormatter) {
        let p = path
        let entry = "\(fmt.string(from: Date())) \(s)\n"
        NSLog("AWGAppRouter: %@", s)
        let url = URL(fileURLWithPath: p)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // forUpdating (не forWriting): ротации нужно перечитывать файл этим же
        // хендлом — write-only хендл на readToEnd бросает EBADF, и журнал
        // никогда бы не сжимался (поймано тестом ротации)
        if let h = FileHandle(forUpdatingAtPath: p) {
            defer { try? h.close() }
            let end = (try? h.seekToEnd()) ?? 0
            try? h.write(contentsOf: Data(entry.utf8))
            if end + UInt64(entry.utf8.count) > UInt64(maxBytes) { rotate(h) }
        } else {
            try? Data(entry.utf8).write(to: url)
        }
    }

    /// удержание границ: оставляем хвост ~keepBytes с начала полной строки
    /// (API — тот же набор, что в DiagnosticsWindow.readTail: он тут проверен)
    private static func rotate(_ h: FileHandle) {
        h.seek(toFileOffset: 0)
        let all = (try? h.readToEnd()) ?? Data()
        guard all.count > keepBytes else { return }
        var start = all.count - keepBytes
        while start < all.count, all[start] != UInt8(ascii: "\n") { start += 1 }
        if start < all.count { start += 1 }
        let tail = all.subdata(in: start..<all.count)
        h.seek(toFileOffset: 0)
        h.truncateFile(atOffset: 0)
        h.write(tail)
    }

    /// формат клик-строки для монитора мыши (AppDelegate). Тестируется
    /// отдельно от монитора: локальный монитор живёт только в ранлупе
    public static func clickLine(_ ev: NSEvent, kind: String, win: NSWindow?) -> String {
        // String(describing:) даёт короткое имя без модуля — лог читаем
        let hit = win?.contentView?.hitTest(ev.locationInWindow)
            .map { String(describing: type(of: $0)) } ?? "nil"
        let resp = win?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let pt = ev.locationInWindow
        let title = win.map { w in w.title.isEmpty ? "№\(w.windowNumber)" : w.title }
            ?? "№\(ev.windowNumber)"
        return "клик \(kind) win=\(title) pt=(\(Int(pt.x)),\(Int(pt.y))) hit=\(hit) "
            + "responder=\(resp) key=\(win?.isKeyWindow ?? false) active=\(NSApp.isActive)"
    }
}
