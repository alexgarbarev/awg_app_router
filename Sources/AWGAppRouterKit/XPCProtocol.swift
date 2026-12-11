import Foundation

public enum TunnelMode: String, Codable {
    case off        // ядро остановлено (только через admin-подтверждение)
    case running    // ядро живёт; какие серверы подключать — решает servers.json
}

/// Версия контракта/демона.
/// v18: снимок несёт proto (номер протокола из первых рук, LR-1 ветка A) —
///      GUI сверяет протокол, а не только строку версии (предрелизные сборки
///      с равными версиями!). Списки-сущности: sync(+listsJSON), снимок listRoutes. Оба селектора
///      sync живут в протоколе: v16 GUI → новый демон через шим (списки
///      сохраняются); новый GUI → старый демон не шлёт sync вовсе, пока по
///      снимку видит демон ниже minDaemonVersion (гейт blocksV17Sync) —
///      иначе unrecognized selector роняет процесс демона (ревью L-1).
/// v16: глобальный туннель — setGlobalTunnel(choice) + поля globalChoice/
///      globalActual в снимке (GUI стареет: minDaemonVersion).
/// v15: handshake(ctl.key) + гейт методов (MAJ-1: доступ только авторизованного GUI);
///      sync(running→off) требует off-ack токен.
/// v14: снимок + autostartConnect, метод setAutoConnect (Настройки).
/// v19: LR-32 — setVerboseLogging (гейт подробных логов на диске демона) +
///      exportDiagnostics (обезвреженный архив на Рабочий стол). Снимок +
///      поле verboseLogging. Новые селекторы: GUI обязан НЕ слать их демону
///      с чужим/неизвестным proto (unrecognized selector роняет демона —
///      урок L-1), гейт supportsV19 на стороне GUI.
/// v20: P-13 — resetFakeIPCache (кнопка «Сбросить fake-IP DNS-кэш» в
///      «Диагностике»: файл кэша ядра + живой стор + системный DNS-кэш).
///      Селектор новый, гейт supportsV20 на стороне GUI; селекторы v19 у
///      демона с proto ≥ 19 остаются доступными (эволюция аддитивная).
/// v21: галочка 1.6.0 — setDNSIntercept (перехват системного DNS, P-12
///      опционально: гейт-файл + структурный рестарт ядра) и детектор
///      fake-IP роутера (снимок: dnsIntercept/routerFakeIP/routerFakeIPDetail).
///      Селектор новый, гейт supportsV21 на стороне GUI.
public let appRouterProtocolVersion = "21"

/// Пуш-канал демон → GUI. Клиент экспортирует этот интерфейс при подключении;
/// демон дергает stateChanged при каждом изменении снимка (generation растёт).
/// XPC здесь — mach-сервис (двусторонние асинхронные вызовы через ядро),
/// не pipe и не общая память: событие = «у демона новый снимок», GUI берёт
/// его из тела вызова (push) либо дёргает status() сам (pull-fallback).
@objc public protocol AWGAppRouterObserver: NSObjectProtocol {
    func stateChanged(_ stateJSON: String)
}

/// Прокладка пуш-канала на стороне ДЕМОНА (LR-35).
public enum PushChannel {
    /// Подготовить соединение демона к отправке stateChanged: выставить
    /// remoteObjectInterface ДО первого broadcast. Без него каст
    /// `remoteObjectProxy as? AWGAppRouterObserver` даёт nil, и
    /// `observer?.stateChanged(...)` молча не выполняется — ни доставки,
    /// ни errorHandler (живой замер 02.12: «⇒ push клиентам=1», а GUI не
    /// видел ни одного снимка; GUI свою сторону выставлял — отсюда асимметрия
    /// «команды ходят, пуш мёртв»). Порядок критичен: на уже созданный прокси
    /// задний число не действует (XPCPushDeliveryTests).
    public static func enableObserver(_ conn: NSXPCConnection) {
        conn.remoteObjectInterface = NSXPCInterface(with: AWGAppRouterObserver.self)
    }
}

/// XPC-контракт. Примитивы (String/Bool) — надёжно через NSXPC.
/// Демон сам хранит состояние (apps.json + servers.json + mode в /etc/awgapprouter)
/// и перегенерирует конфиг при загрузке — GUI лишь пульт.
///
/// v13: любое переключение сервера / выбор сервера приложением применяется
/// БЕЗ рестарта ядра (clash selector), рестарт только при смене состава
/// эндпоинтов/приложений или IP. Статус — DaemonState + push.
@objc public protocol AWGAppRouterDaemon {
    /// Рукопожатие: GUI предъявляет контрольный ключ (ctl.key из своего 0700
    /// каталога). Демон сверяет сhome владельца /dev/console; без успешного
    /// handshake все остальные методы, кроме version, — deny (MAJ-1).
    func handshake(_ token: String, reply: @escaping (Bool, String) -> Void)
    /// Полная синхронизация состояния и применение.
    /// serversJSON: [ServerSpec], appsJSON: [AppRule], listsJSON: [AddressRule]
    /// (v17), mode: "running"|"off".
    func sync(_ serversJSON: String, appsJSON: String, listsJSON: String, mode: String,
              reply: @escaping (Bool, String) -> Void)
    /// v16-шим: трёхаргументный sync старого GUI. Селектор обязан совпадать
    /// с v16 («sync:appsJSON:mode:reply:», сверено компилятором) — NSXPC
    /// сверяет входящий selector с exported-интерфейсом, и без этого метода
    /// v16 GUI глушит новый демон (ревью lists L-1). Демон при таком sync
    /// списки НЕ трогает: старый GUI про них не знает, стирать их «пустым»
    /// sync — вандализм.
    func sync(_ serversJSON: String, appsJSON: String, mode: String,
              reply: @escaping (Bool, String) -> Void)
    /// Подключить/отключить один сервер (id) — применяется на лету.
    func setServer(_ id: String, enabled: Bool, reply: @escaping (Bool, String) -> Void)
    /// Рубильник «подключать нужные серверы при старте системы» (Настройки).
    /// Флаг хранится демоном на диске; применяется на его boot, не сейчас.
    func setAutoConnect(_ on: Bool, reply: @escaping (Bool, String) -> Void)
    /// «Остальной трафик»: "direct" | id сервера. Выбор хранится демоном
    /// на диске (переживает переустановку GUI). Сервер↔сервер — hot;
    /// direct↔туннель — тоже hot с шага ⑥ (PUT /dns/swap role-final +
    /// PUT sel-global), КОГДА HOT ВООБЩЕ ВОЗМОЖЕН: при мёртвом API,
    /// разошедшемся наборе ролей или не-поднятом tun — рестарт ядра
    /// (условия и полная таблица применений: docs/apply-matrix.md).
    func setGlobalTunnel(_ choice: String, reply: @escaping (Bool, String) -> Void)
    /// Полное выключение ядра. Требует osascript-admin токен.
    func powerOff(_ reply: @escaping (Bool, String) -> Void)
    /// Текущий снимок DaemonState (JSON). Пуш — через AWGAppRouterObserver.
    func status(_ reply: @escaping (String) -> Void)
    /// Версия контракта — GUI понимает, умеет ли демон пушить.
    func version(_ reply: @escaping (String) -> Void)
    /// v19 (LR-32): подробные логи демона (файл-гейт /etc/awgapprouter/
    /// diagnostics). XPC-трасса и push-строки — сразу; debug-уровень ядра —
    /// с ближайшей перегенерацией конфига (structuralHash секцию log не
    /// учитывает, рестарт не вызывает). ok = файл на диске в состоянии on.
    func setVerboseLogging(_ on: Bool, reply: @escaping (Bool, String) -> Void)
    /// v19 (LR-32): собрать обезвреженный диагностический архив (зонды/
    /// снимки/логи без ключей и адресов) на Рабочий стол консольного
    /// пользователя. reply(true, путь) | reply(false, причина). Долго (раунд
    /// зондов ~десятки секунд) — GUI ждёт удлинённым guardXPC.
    func exportDiagnostics(_ reply: @escaping (Bool, String) -> Void)
    /// v20 (P-13): сброс fake-IP DNS-кэша. Демон удаляет файл кэша ядра
    /// (стор fake-адресов + DNS-кэш), при включённой защите перезапускает
    /// ядро с пустым стором (живой стор в памяти иначе не очистить) и
    /// сбрасывает системный DNS-кэш macOS. Порядок шагов и текст итога —
    /// FakeIPCacheReset (Kit). reply(true, что сделано) | reply(false, причина).
    func resetFakeIPCache(_ reply: @escaping (Bool, String) -> Void)
    /// v21 (галочка «перехват системного DNS»): включить/выключить P-12.
    /// Демон пишет/удаляет гейт-файл /etc/awgapprouter/dns-intercept,
    /// перегенерирует конфиг (состав меняется структурно → рестарт ядра) и
    /// поднимает или снимает pf-перехват mDNSResponder. Долго (рестарт ядра
    /// ~10 с) — клиент ждёт удлинённым бюджетом. reply(true, итог) |
    /// reply(false, причина); истина флага — файл на диске (снимок).
    func setDNSIntercept(_ on: Bool, reply: @escaping (Bool, String) -> Void)
}
