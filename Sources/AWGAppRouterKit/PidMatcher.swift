import Foundation

/// LR-27 шаг6: описание процесса-кандидата для PidMatcher (демон строит из
/// своих AppRule; чистый вход — чистые тесты).
public struct AppMatch {
    public let path: String          // точный путь исполняемого главного процесса
    public let bundlePath: String?   // корень .app для детей
    public let includeChildren: Bool
    /// LR-43: wildcard-маска ручной записи (AppRule.pattern). Задаёт ОДИН
    /// критерий вместо path/bundle: совпадение по ПОЛНОМУ пути процесса —
    /// тем же proc_pidpath, которым смотрит ядро (поэтому tally и правила
    /// не расходятся — LR-42 урок). nil/пустая = авто-логика ниже.
    public let pattern: String?
    public init(path: String, bundlePath: String?, includeChildren: Bool,
                pattern: String? = nil) {
        self.path = path
        self.bundlePath = bundlePath
        self.includeChildren = includeChildren
        self.pattern = pattern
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
        // маски компилируем по разу на приложение, не на пару (pid, app)
        let regexes: [NSRegularExpression?] = apps.map { app in
            guard let m = AppRule.normalizedPattern(app.pattern) else { return nil }
            // wildcardToRegex анкорен и строится из экранированных литералов —
            // невалидный ввод невыразим, но try? на всякий (silent fallback
            // в авто-условия, хуже «совпало с мусором»)
            return try? NSRegularExpression(pattern: AWGProfileTools.wildcardToRegex(m))
        }
        var map: [Int: Int] = [:]
        for p in procs {
            for (i, app) in apps.enumerated() {
                let hit: Bool
                if let re = regexes[i] {
                    hit = re.firstMatch(in: p.path, range: NSRange(p.path.startIndex..., in: p.path)) != nil
                } else {
                    hit = app.path == p.path
                        || (app.includeChildren && app.bundlePath.map { p.path.hasPrefix($0 + "/") } == true)
                }
                if hit { map[p.pid] = i }
            }
        }
        return map
    }
}
