import Foundation
import AWGAppRouterKit

/// LR-27 шаг4: подписка на события контроллера clash_api (WS /proxies) —
/// переключения селекторов/смерть прокси будят снимок сразу вместо ожидания
///周期性 refreshClashCache в тике. Философия как у PF_ROUTE-монитора: событие
/// только УСКОРЯЕТ, источник истины остаётся GET /proxies в refreshClashCache
/// (формат payload форка нас не интересует — содержательные поля не читаем).
///
/// Поток-владелец: блокирующий сокет (стиль clashRequest/pollThread); сокет
/// закрывает сам поток, stop() делает только shutdown (без fd-reuse гонки).
/// Подключаемся лишь когда ядро может жить (shouldRun — tun up), иначе спим
/// редким проверочным циклом — не долбим мёртвый порт.
final class ClashEventsClient {
    private let secret: () -> String
    private let shouldRun: () -> Bool
    /// прилетело осмысленное сообщение — супервизор обновит снимок (eventQ)
    private let onEvent: () -> Void
    private let debugLog: (String) -> Void

    private var thread: Thread?
    private let fdLock = NSLock()
    private var fd: Int32 = -1
    private var stopped = false
    /// debug-гейт формы payload (файл etcDir/route-debug — тот же): первые
    /// сообщения в лог, снять живой формат форка при первом user-bounce
    private var debugLeft = 8

    init(secret: @escaping () -> String,
         shouldRun: @escaping () -> Bool,
         onEvent: @escaping () -> Void,
         debugLog: @escaping (String) -> Void) {
        self.secret = secret
        self.shouldRun = shouldRun
        self.onEvent = onEvent
        self.debugLog = debugLog
    }

    func start() {
        let t = Thread { [weak self] in self?.run() }
        t.name = "clash-events"
        thread = t
        t.start()
    }

    func stop() {
        fdLock.lock()
        stopped = true
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        fdLock.unlock()
    }

    private func setFd(_ v: Int32) { fdLock.lock(); fd = v; fdLock.unlock() }

    private func run() {
        var backoff: TimeInterval = 2
        while !isStopped {
            // ядро может лежать долго (off) — редкий проверочный цикл,
            // без connect'ов и без аллокаций содержательного
            guard shouldRun() else {
                Thread.sleep(forTimeInterval: 5)
                backoff = 2
                continue
            }
            autoreleasepool {
                if connectAndServe() { backoff = 2 }   // жил — начинаем дешево
            }
            guard !stopped else { break }
            Thread.sleep(forTimeInterval: backoff)
            backoff = min(backoff * 2, 30)              // упорный backoff
        }
    }

    /// true — сессия была установленна и отработала (честно сбросить backoff)
    private func connectAndServe() -> Bool {
        let parts = ConfigBuilder.clashAPI.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else { return false }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { close(s); setFd(-1) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let conn = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard conn == 0 else { return false }
        var tv = timeval(tv_sec: 10, tv_usec: 0)        // connect/recv — упереться
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        fdLock.lock(); if stopped { fdLock.unlock(); return false }; fd = s; fdLock.unlock()

        // рукопожатие: Authorization как в clashRequest (там работает уже
        // сейчас) + token-параметр на всякий случай: на старых meta-ядрах
        // WS-middleware читал только query. Тот же localhost-сокет — второй
        // копии секрета в wire-виде не появляется, в логи URL не пишется.
        var keyBytes = Data(count: 16)
        for i in 0..<16 { keyBytes[i] = UInt8.random(in: 0...255) }
        let req = "GET /proxies?token=\(secret()) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
            + "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(keyBytes.base64EncodedString())\r\n"
            + "Sec-WebSocket-Version: 13\r\n"
            + "Authorization: Bearer \(secret())\r\n\r\n"
        guard sendAll(s, req) else { return false }
        // ждём заголовок ответа 101; заодно — первые байты кадров за ним
        var head = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        while !head.contains(Data("\r\n\r\n".utf8)) {
            let n = recv(s, &buf, buf.count, 0)
            if n <= 0 { return false }
            head.append(contentsOf: buf[..<n])
            if head.count > 65_536 { return false }    // заголовка нет — мусор
        }
        guard String(data: head[..<min(head.count, 32)], encoding: .utf8)?.contains(" 101") == true
        else { return false }
        var codec = WsCodec()
        let headTail = head.range(of: Data("\r\n\r\n".utf8)).map {
            head.subdata(in: $0.upperBound..<head.count)
        } ?? Data()
        process(&codec, codec.feed(headTail), s)
        // читаем, пока соединение живо и ядро живо
        while !isStopped {
            let n = recv(s, &buf, buf.count, 0)
            if n > 0 {
                process(&codec, codec.feed(Data(bytes: buf, count: n)), s)
            } else if n == 0 {
                return true                             // сервер закрыл
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    // тишина > таймаута: пинг-проба (send падает на мёртвом)
                    if !sendAllData(s, WsCodec.clientFrame(opcode: 9,
                                                           payload: Data("p".utf8),
                                                           mask: WsCodec.randomMask())) {
                        return true
                    }
                    continue
                }
                return true                             // ошибка сокета
            }
        }
        return true                                     // stop() в процессе
    }

    private var isStopped: Bool {
        fdLock.lock(); defer { fdLock.unlock() }; return stopped
    }

    private func process(_ codec: inout WsCodec, _ frames: [WsCodec.Frame], _ s: Int32) {
        for f in frames {
            if f.isPing {
                _ = sendAllData(s, WsCodec.clientFrame(opcode: 10, payload: f.payload,
                                                       mask: WsCodec.randomMask()))
                continue
            }
            if f.isClose { return }
            if debugLeft > 0,
               FileManager.default.fileExists(atPath: Paths.etcDir + "/route-debug") {
                debugLeft -= 1
                debugLog("ws: " + String(f.text?.prefix(300) ?? "<bin \(f.payload.count)>"))
            }
            if f.text != nil || f.opcode == 2 { onEvent() }   // прикладное сообщение
        }
    }

    private func sendAll(_ s: Int32, _ str: String) -> Bool { sendAllData(s, Data(str.utf8)) }

    private func sendAllData(_ s: Int32, _ d: Data) -> Bool {
        var done = 0
        return d.withUnsafeBytes { raw -> Bool in
            while done < d.count {
                let n = send(s, raw.baseAddress!.advanced(by: done), d.count - done, 0)
                if n <= 0 { return false }
                done += n
            }
            return true
        }
    }
}
