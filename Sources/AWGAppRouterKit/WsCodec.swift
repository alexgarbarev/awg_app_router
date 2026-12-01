import Foundation

/// LR-27 шаг4: минимальный кодек WebSocket (RFC 6455) для подписки clash_api
/// /proxies. Только то, что нужно клиенту: разбор НЕзамаскированных серверных
/// кадров из потокового буфера (включая фрагментацию) и сборка masked-кадров
/// клиента (ping-reply/close). Сокет/рукопожатие — вне кодека (демон).
///
/// Разбор накопительный: feeding, возврат — список полностью прочитанных
/// прикладных сообщений (продолжения склеиваются); байты хвоста остаются
/// во «входящем» буфере вызывающего.
public struct WsCodec {
    public struct Frame {
        public let opcode: UInt8
        public let payload: Data
        /// текстовое сообщение (после склейки продолжений) — nil для прочих
        public var text: String? { opcode == 1 ? String(data: payload, encoding: .utf8) : nil }
        public var isClose: Bool { opcode == 8 }
        public var isPing: Bool { opcode == 9 }
    }

    private var buf = Data()
    private var fragOp: UInt8 = 0          // opcode первого кадра сеанса продолжения
    private var frag = Data()
    /// кадр за пределами доверия (переполненная/гигантская длина, control >125)
    /// — поток больше не разбираем, владелец обязан порвать сессию (G-5:
    /// десять байт с локального порта не имеют права ронять root-демон)
    public private(set) var malformed = false

    /// потолок полезной нагрузки кадра: /proxies шлёт килобайтные JSON;
    /// всё больше — враг или рассинхрон потока (DoS памятью/краш), рвём
    static let maxFrame = 1 << 20

    public init() {}

    /// скормить прочитанные байты; вернуть законченные сообщения
    public mutating func feed(_ data: Data) -> [Frame] {
        buf.append(data)
        var out: [Frame] = []
        guard !malformed else { buf = Data(); frag = Data(); return out }
        while true {
            guard buf.count >= 2 else { break }
            let b0 = buf[buf.startIndex]
            let b1 = buf[buf.startIndex + 1]
            let fin = b0 & 0x80 != 0
            let op = b0 & 0x0F
            let masked = b1 & 0x80 != 0
            var len = Int(b1 & 0x7F)
            var off = 2
            if len == 126 {
                guard buf.count >= 4 else { break }
                len = (Int(buf[buf.startIndex + 2]) << 8) | Int(buf[buf.startIndex + 3])
                off = 4
            } else if len == 127 {
                guard buf.count >= 10 else { break }
                // UInt64-накопитель + потолок: Int-сдвиг от 0x80.. давал
                // арифметическую ловушку/отрицательную длину — fatal crash
                var v: UInt64 = 0
                for k in 2..<10 {
                    v = (v << 8) | UInt64(buf[buf.startIndex + k])
                    if v > UInt64(Self.maxFrame) { break }   // дальше только расти
                }
                guard v <= UInt64(Self.maxFrame) else { return fail() }
                len = Int(v)
            }
            if op >= 8, len > 125 { return fail() }   // RFC 6455 §5.5
            let maskLen = masked ? 4 : 0
            guard buf.count >= off + maskLen + len else { break } // ждём остаток
            var payload = buf.subdata(in: (buf.startIndex + off + maskLen)
                                      ..< (buf.startIndex + off + maskLen + len))
            if masked {
                let m = buf.subdata(in: (buf.startIndex + off)..<(buf.startIndex + off + 4))
                for i in payload.indices {
                    payload[i] ^= m[(i - payload.startIndex) & 3]
                }
            }
            // ребазируем хвост через subdata: removeFirst на Data — печёный
            // питбол с индексами-слайсов (start сдвигается, startIndex — нет)
            buf = buf.subdata(in: (buf.startIndex + off + maskLen + len)..<buf.endIndex)
            switch op {
            case 0: // продолжение
                frag.append(payload)
                // N-1 (контрольный ревью): потолок и для СУММЫ фрагментов —
                // wave из continuation-рамок каждая ≤ потолка иначе растит
                // frag бесконечно (обход ровно того потолка, что закрыл G-5)
                if frag.count > Self.maxFrame { return fail() }
                if fin {
                    out.append(Frame(opcode: fragOp, payload: frag))
                    frag = Data(); fragOp = 0
                }
            case 1, 2: // text / binary
                if fin {
                    out.append(Frame(opcode: op, payload: payload))
                } else { // начало сеанса продолжений
                    fragOp = op
                    frag = payload
                }
            case 8, 9, 10: // close/ping/pong — отдаём сразу, фрагментации нет
                out.append(Frame(opcode: op, payload: payload))
            default:
                break // неизвестный opcode — кадр проигнорирован (спека: скип)
            }
        }
        return out
    }

    /// собрать masked-кадр клиента (обязательно по спеке); key — 4 байта
    public static func clientFrame(opcode: UInt8, payload: Data, mask: Data) -> Data {
        precondition(mask.count == 4)
        var out = Data([0x80 | opcode])
        let n = payload.count
        switch n {
        case ..<126: out.append(UInt8(0x80 | n))
        case ..<65_536: out.append(contentsOf: [0x80 | 126, UInt8(n >> 8), UInt8(n & 0xff)])
        default:
            out.append(0x80 | 127)
            for k in stride(from: 56, through: 0, by: -8) { out.append(UInt8((n >> k) & 0xff)) }
        }
        out.append(mask)
        for (i, b) in payload.enumerated() { out.append(b ^ mask[i & 3]) }
        return out
    }

    /// 4 случайных байта маски
    public static func randomMask() -> Data {
        var d = Data(count: 4)
        for i in 0..<4 { d[i] = UInt8.random(in: 0...255) }
        return d
    }

    /// поток недостоверен: буферы в мусор, дальнейший разбор до rebuild'а
    /// кодека прекращён (feed вернёт [])
    private mutating func fail() -> [Frame] {
        malformed = true
        buf = Data()
        frag = Data()
        fragOp = 0
        return []
    }
}
