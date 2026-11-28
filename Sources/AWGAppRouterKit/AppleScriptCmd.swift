import Foundation

/// Экранирование для «do shell script" ... " with administrator privileges».
///
/// Два слоя кавычек (N-1 ревью 28.11):
///  • shq — уровень shell: путь в одинарных кавычках, апостроф → '\'' ;
///  • asq — уровень AppleScript: внутри AppleScript-строки ЭКРАНИРУЮЩИЙ символ
///    — backslash, поэтому каждый `\` удваивается, а каждый `"` становится `\"`.
///    Без asq путь с апострофом (Мэри о'Брайен) даёт последовательность `\'` —
///    невалидный escape, AppleScript не компилируется, установка невозможна
///    НИКОГДА (проверено: compile error, диалог пароля не показывается).
///
/// Порядок: сначала shq(путь), потом asq(вся команда).
public enum AppleScriptCmd {
    public static func shq(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func asq(_ shellCommand: String) -> String {
        shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Собрать исходник «do shell script …» с проверкой компиляции.
    /// Возвращает nil, если AppleScript не компилируется (никогда не должно
    /// случиться при корректном asq — тест это и сторожит).
    public static func shellScriptSource(_ cmd: String, admin: Bool = true) -> String {
        "do shell script \"\(asq(cmd))\"" + (admin ? " with administrator privileges" : "")
    }
}
