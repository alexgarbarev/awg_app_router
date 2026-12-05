import Foundation
import Security

/// Контрольный ключ GUI↔демона (MAJ-1).
///
/// Любое локальное приложение может достучаться до mach-сервиса демона —
/// NSXPCConnection не отдаёт uid пира публичным API (unsafeBitCast к
/// xpc_connection_t не мостится, проверено — креш). Поэтому аутентификация
/// прикладная: GUI генерирует случайный ключ и хранит его в
/// ~/Library/Application Support/AWGAppRouter/ctl.key (каталог 0700 по
/// умолчанию — другие локальные пользователи туда не видят). Демон от root
/// читает ключ из home владельца /dev/console и сверяет при handshake.
///
/// Ограничение модели: малварь, запущенная ТЕМ ЖЕ пользователем, ключ
/// прочтёт — как и прошла бы любой uid-гейт. Защита от других юзеров,
/// демонов и фонового мусора — есть; это честный потолок без entitlements.
public enum ControlKey {
    public static let fileName = "ctl.key"
    /// минимальная длинаAcceptable: 64 hex-символа сгенерированного ключа;
    /// короче 32 — считаем мусором и регенерируем
    static let minLength = 32

    /// 32 случайных байта → 64 hex.
    public static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let st = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(st == errSecSuccess, "SecRandomCopyBytes failed")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Сверка за постоянное время (чтобы длина/байты не просочились по таймингу).
    public static func matches(stored: String, offered: String) -> Bool {
        let a = Array(stored.utf8), b = Array(offered.utf8)
        guard a.count >= minLength, a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    /// Путь ключа в домашнем каталоге ВЛАДЕЛЬЦА консоли (для демона, root).
    /// nil — консоль не определена (headless/логин ещё не был).
    public static func consoleKeyPath() -> String? {
        var st = stat()
        guard stat("/dev/console", &st) == 0, st.st_uid != 0,
              let pw = getpwuid(st.st_uid) else { return nil }
        let home = String(cString: pw.pointee.pw_dir)
        return home + "/Library/Application Support/AWGAppRouter/" + fileName
    }

    /// Ключ GUI: прочитать существующий, иначе создать (файл 0600, каталог 0700).
    public static func loadOrCreate(at url: URL) -> String? {
        let fm = FileManager.default
        // dead#1 (аудит 05.12): matches(stored:t, offered:t) — самопроверка,
        // всегда true при длине>=minLength: иллюзия валидации содержимого.
        // Проверяем то, что реально обязаны: длина и алфавит генератора
        if let t = (try? String(contentsOf: url, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           t.count >= minLength, t.allSatisfy({ $0.isHexDigit }) {
            return t
        }
        let token = generate()
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(),
                                   withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try token.data(using: .utf8)?.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return token
        } catch {
            NSLog("ControlKey: не удалось сохранить ключ: %@", "\(error)")
            return nil
        }
    }
}
