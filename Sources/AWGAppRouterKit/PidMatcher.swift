import Foundation

/// LR-27 шаг6: описание процесса-кандидата для PidMatcher (демон строит из
/// своих AppRule; чистый вход — чистые тесты).
public struct AppMatch {
    public let path: String          // точный путь исполняемого главного процесса
    public let bundlePath: String?   // корень .app для детей
    public let includeChildren: Bool
    public init(path: String, bundlePath: String?, includeChildren: Bool) {
        self.path = path
        self.bundlePath = bundlePath
        self.includeChildren = includeChildren
    }
}

/// Совпадение переписи процессов (pid → путь) с правилами приложений.
/// Точный порт цикла appPidMap поверх `ps -axo pid=,comm=`: сравнение пути
/// исполняемого один-в-один + детей — префикс bundlePath СО СЛЭШЕМ (иначе
/// /Applications/Safari сожрал бы /Applications/SafariX). При совпадении
/// нескольких правил выигрывает последнее — оригинальный кворка цикла с
/// перезаписью; менять поведение при порте нельзя.
public enum PidMatcher {
    /// возвращает pid → индекс правила
    public static func match(_ procs: [(pid: Int, path: String)],
                             apps: [AppMatch]) -> [Int: Int] {
        var map: [Int: Int] = [:]
        for p in procs {
            for (i, app) in apps.enumerated() where app.path == p.path
                || (app.includeChildren && app.bundlePath.map { p.path.hasPrefix($0 + "/") } == true) {
                map[p.pid] = i
            }
        }
        return map
    }
}
