import Foundation

/// Состояние одной «дороги» на иконке трея.
public enum TrayLane: Equatable {
    case direct      // нижняя: сплошная линия / верхняя: её нет (рисуем прямую)
    case vpn         // ⊖ — туннель работает
    case vpnBroken   // ✕ (сломан/темница/не применён)
}

/// Полный выбор иконки: верхняя ветка (приложения) + нижняя линия (остальное).
public struct TrayIconState: Equatable {
    public let app: TrayLane
    public let global: TrayLane

    public init(app: TrayLane, global: TrayLane) {
        self.app = app
        self.global = global
    }

    public static let off = TrayIconState(app: .direct, global: .direct)

    /// Имя PNG-ассета (base без суффикса; @2x/@3x резолвит NSImage).
    public var assetName: String {
        switch (app, global) {
        case (.direct, .direct):       return "tray-off"                 // 01
        case (.vpn, .direct):          return "tray-tun-direct"          // 02
        case (.vpnBroken, .direct):    return "tray-stop-direct"         // 03
        case (.vpnBroken, .vpn):       return "tray-stop-tun"            // 04
        case (.vpn, .vpnBroken):       return "tray-tun-tun-broken"      // 05
        case (.vpnBroken, .vpnBroken): return "tray-stop-tun-broken"     // 06
        case (.vpn, .vpn):             return "tray-tun-tun"             // 07
        case (.direct, .vpn), (.direct, .vpnBroken):
            // при работающем ядре приложения всегда в туннеле или в темнице —
            // «ветки нет + нижняя VPN» не бывает; рисуем ближайший честный
            return "tray-stop-tun"
        }
    }
}

/// Таблица «снимок демона → иконка». Чистая, тестируется без ядра.
public enum TrayIcon {
    public static func pick(_ state: DaemonState?) -> TrayIconState {
        guard let state, state.mode != .off else { return .off }
        let tunAlive = state.tunUp && !state.sealed
        let enabled = state.servers.filter { $0.enabled }
        // при живом ядре верхняя ветка есть ВСЕГДА: ⊖ туннель или ✕ (темница,
        // мёртвый туннель, tun лёг). «Прямая верхняя дорога» = только выключенное ядро.
        let app: TrayLane
        if enabled.isEmpty || !tunAlive || enabled.contains(where: { $0.phase == .down }) {
            app = .vpnBroken
        } else {
            app = .vpn
        }
        let global: TrayLane
        if state.globalChoice == "direct" {
            // K-8 (аудит 05.12): при мёртвом tun демон печатает WAN безусловно
            // — «напрямую» физически невозможно, здоровая прямая линия врёт
            // (тот класс честности, что LR-33 закрыл для статусной строки)
            global = state.sealed ? .vpnBroken : .direct
        } else {
            let target = state.servers.first { $0.id == state.globalChoice }
            let applied = state.globalActual.isEmpty || state.globalActual == state.globalChoice
            let dead = target.map { !$0.enabled || $0.phase == .down } ?? true
            if !tunAlive || dead || !applied {
                global = .vpnBroken
            } else {
                global = .vpn
            }
        }
        return TrayIconState(app: app, global: global)
    }
}
