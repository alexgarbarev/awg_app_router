/// Версионирование. Разделяем жизнь GUI и демона, чтобы UI-релизы не гоняли
/// переустановку демона впустую.
///
///  • appReleaseVersion — версия приложения (бандла). Растёт КАЖДЫЙ релиз;
///    release.sh пишет её же в Info.plist. Показывается в UI.
///  • daemonVersion — версия демона. Растёт только когда реально менялся
///    демон (его поведение/протокол). Демон зашивает её в себя и приносит
///    в DaemonState.daemonVersion.
///  • minDaemonVersion — минимальная версия демона, которую принимает GUI.
///    Если запущенный демон ниже — GUI предлагает «Обновить демон». UI-only
///    релиз оставляет minDaemonVersion прежним → старый рабочий демон не
///    переустанавливается.
///
/// Почему не md5 бинарей: codesign разных версий macOS переписывает ad-hoc
/// подпись иначе байт-в-байт — на чистых установках вечно горело «устарел».
/// Версия от байт не зависит.
///
/// release.sh: `release.sh X.Y.Z` — bump appReleaseVersion (UI-only);
/// `release.sh X.Y.Z --daemon` — поднимает ещё daemonVersion и
/// minDaemonVersion (изменения в демоне обязательны для этого GUI).
public let appReleaseVersion = "1.1.17"
/// 1.1.3: direct легален для приложений (пул app-<i>, selection, DNS-роль,
/// structuralHash видит outbounds селекторов). 1.1.4: chain-правило дерева для
/// CLI (per-element basename, LR-6). 1.1.5: снимок несёт proto (XPC v18).
/// 1.1.6: kit понимает enabled в apps/lists JSON (LR-25): старый демон молча
/// игнорировал бы незнакомый ключ и продолжал применять «выключенную» строку
/// — картинка GUI разошлась бы с ядром, поэтому гейт поднят вместе.
/// Ритуал: изменение демона →
/// raise daemonVersion И minDaemonVersion ВМЕСТЕ (release.sh --daemon);
/// версия приложения сюда не пишется — LR-24 (01.12) подняли minDaemonVersion
/// до app-номера 1.1.13, демон такую докладывать не может, и «Обновить демон»
/// стал неуспешен by construction (VersionGateTests стережёт).
public let daemonVersion = "1.1.6"
/// см. daemonVersion: гейт живёт в daemon-линейке, со старым демоном (1.1.2)
/// GUI молча уводил бы «Напрямую» в block — честная картинка требует
/// честного демона («Обновить демон»)
public let minDaemonVersion = "1.1.6"

/// Числовой сравнитель semver «a < b?» (неполные версии дополняются нулями).
/// Не используем стандартную строковую '<': "1.10.0" < "1.9.0" было бы неправдой.
public func daemonVersionOlderThan(_ reported: String, than minimum: String) -> Bool {
    func parts(_ s: String) -> [Int] {
        s.split(separator: ".").map { Int($0) ?? 0 }
    }
    let a = parts(reported), b = parts(minimum)
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x != y { return x < y }
    }
    return false
}
