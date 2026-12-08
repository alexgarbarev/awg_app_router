import Foundation

/// D-19 (диагностика 08.12): выбор исполняемого пути системной утилиты.
/// Демон (LaunchDaemon) не наследует PATH — вызовы идут абсолютными путями,
/// а Apple переносит утилиты между /usr/bin и /usr/sbin когда хочет
/// (macOS 27: scutil — в /usr/sbin, dscacheutil — в /usr/bin; одиночный
/// хардкод «на глаз» молча даёт ENOENT на posix_spawn, capture возвращает "",
/// и вызывающий отличит это от рабочего инструмента только здесь).
/// Порядок кандидатов = приоритет (канонический placement первым).
public enum SystemTool {
    /// scutil: канонический дом — /usr/sbin (и на ≤26, и на 27)
    public static let scutilCandidates = ["/usr/sbin/scutil", "/usr/bin/scutil"]
    /// dscacheutil: канонический дом — /usr/bin
    public static let dscacheutilCandidates = ["/usr/bin/dscacheutil", "/usr/sbin/dscacheutil"]

    /// Первый реально исполняемый путь; nil — инструмента нет ни в одной
    /// из известных локаций (вызывающий обязан деградировать ОСОЗНАННО,
    /// а не через пустой вывод спавна). Каталоги отсеиваются:
    /// isExecutableFile возвращает true для каталога с +x (особенность Darwin).
    public static func firstExecutable(_ candidates: [String],
                                       fm: FileManager = .default) -> String? {
        candidates.first { path in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            return fm.isExecutableFile(atPath: path)
        }
    }
}
