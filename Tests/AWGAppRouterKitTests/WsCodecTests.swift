import XCTest
@testable import AWGAppRouterKit

/// LR-27 шаг4: кодек WS-кадров подписки clash_api /proxies. Векторы — ручная
/// сборка по RFC 6455 (сервер→клиент без маски; клиент masked). Поток: разбор
/// накопительный,Partial-байты ждут следующий read.
final class WsCodecTests: XCTestCase {
    private func frame(_ opByte: UInt8, _ lenByte: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [opByte, lenByte] + payload
    }

    func testSingleTextFrame() {
        var c = WsCodec()
        let p = Array(#"{"type":"ProxyChanged"}"#.utf8)
        let msgs = c.feed(Data(frame(0x81, UInt8(p.count), p)))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].text, #"{"type":"ProxyChanged"}"#)
    }

    func testPartialFrameWaitsForRest() {
        var c = WsCodec()
        let p: [UInt8] = [0x7b, 0x7d] // "{}"
        let full = frame(0x81, 2, p)
        XCTAssertTrue(c.feed(Data(full.prefix(3))).isEmpty, "неполный кадр не отдаём")
        let msgs = c.feed(Data(full.dropFirst(3)))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].text, "{}")
    }

    func testExtendedLength16Bit() {
        var c = WsCodec()
        let p = [UInt8](repeating: 0x41, count: 300)
        let head: [UInt8] = [0x81, 126, 0x01, 0x2c] // 300 = 0x012c
        let msgs = c.feed(Data(head + p))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].payload.count, 300)
    }

    func testFragmentedMessageIsGlued() {
        var c = WsCodec()
        var msgs = c.feed(Data(frame(0x01, 1, [0x7b])))       // text, fin=0: "{"
        XCTAssertTrue(msgs.isEmpty)
        msgs = c.feed(Data(frame(0x00, 2, [0x22, 0x61])))     // cont: "\"a"
        XCTAssertTrue(msgs.isEmpty)
        msgs = c.feed(Data(frame(0x80, 1, [0x7d])))           // cont fin: "}"
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].text, "{\"a}")
    }

    func testPingExposedForPong() {
        var c = WsCodec()
        let msgs = c.feed(Data(frame(0x89, 1, [0x33])))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertTrue(msgs[0].isPing)
        XCTAssertEqual(msgs[0].payload, Data([0x33]))
    }

    func testCloseDetected() {
        var c = WsCodec()
        let msgs = c.feed(Data(frame(0x88, 0, [])))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertTrue(msgs[0].isClose)
    }

    func testMaskedServerFrameIsUnmaskedDefensively() {
        // спека запрещает серверу маскировать, но встречная защита: замаскированный
        // кадр должен распаковаться, а не просочиться мусором
        var c = WsCodec()
        let mask: [UInt8] = [0xaa, 0xbb, 0xcc, 0xdd]
        let clear: [UInt8] = [0x41, 0x42, 0x43, 0x44] // "ABCD"
        let masked = clear.enumerated().map { $1 ^ mask[$0 & 3] }
        let msgs = c.feed(Data([0x81, 0x80 | 4] + mask + masked))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].payload, Data(clear))
    }

    func testClientFrameIsMaskedAndDecodesBack() {
        let payload = Data("{}".utf8)
        let mask = Data([1, 2, 3, 4])
        let wire = WsCodec.clientFrame(opcode: 10, payload: payload, mask: mask)
        XCTAssertEqual(wire[0], 0x8A)                    // fin + pong
        XCTAssertEqual(wire[1] & 0x80, 0x80)             //_mask обязателен
        XCTAssertEqual(wire[1] & 0x7F, 2)
        XCTAssertEqual(Array(wire[2..<6]), [1, 2, 3, 4])
        XCTAssertEqual(Array(wire[6...]), [0x7b ^ 1, 0x7d ^ 2])
    }

    func testClientFrameLongPayload16Bit() {
        let payload = Data(repeating: 0x5a, count: 300)
        let wire = WsCodec.clientFrame(opcode: 1, payload: payload, mask: Data([9, 9, 9, 9]))
        XCTAssertEqual(wire[1] & 0x7F, 126)
        XCTAssertEqual([wire[2], wire[3]], [0x01, 0x2c])
    }

    func testCodecRoundTripClientToCodec() {
        // собранный клиентом кадр должен читаться самим же кодеком (маска+длина)
        var c = WsCodec()
        let wire = WsCodec.clientFrame(opcode: 1, payload: Data("hi".utf8), mask: Data([5, 6, 7, 8]))
        // feed ожидает поток сервера; подсовываем masked —Defense-ветка раскроет
        let msgs = c.feed(wire)
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].text, "hi")
    }

    // MARK: - G-5 (ревью LR-27): длины, которые убивают root-демон

    func test64BitLengthOverflowFailsClosed() {
        // 0x82 0x7f + восемь 0xff: «длина» 0x7FFF… — (v<<8) на Int либо
        // ловушка арифметики (fatal!), либо переполненный range в subdata.
        // Десять байт с локального порта роняли root-демон. Теперь: без
        // краша, сессия рвётся (malformed), кадров нет.
        var c = WsCodec()
        var f = Data([0x82, 0x7F])
        f.append(Data(repeating: 0xFF, count: 8))
        XCTAssertTrue(c.feed(f).isEmpty)
        XCTAssertTrue(c.malformed, "переполненная длина — разрыв сессии, не краш")
    }

    func testHugeLengthCappedNotBufferedForever() {
        // валидная, но гигантская длина (2^40): накопитель ждал бы её вечность,
        // buf рос бы на каждый feed — DoS памятью. Потолок 1 МиБ — malformed.
        var c = WsCodec()
        let f = Data([0x81, 0x7F, 0, 0, 0x10, 0, 0, 0, 0, 0])   // len = 1<<40
        XCTAssertTrue(c.feed(f).isEmpty)
        XCTAssertTrue(c.malformed)
        // последующие байты не накапливаются: буфер выплюнут, кормёжка пуста
        XCTAssertTrue(c.feed(Data(repeating: 0x41, count: 4096)).isEmpty)
    }

    func testControlFrameOverSpecLengthRejected() {
        // RFC 6455 §5.5: control-кадр ≤125 байт. 16-битная длина у ping —
        // либо злой сервер, либо рассинхрон потока: молча есть нельзя.
        var c = WsCodec()
        XCTAssertTrue(c.feed(Data([0x89, 126, 0x01, 0x00])).isEmpty)  // ping len=256
        XCTAssertTrue(c.malformed)
    }

    func testNormalLengthsUnaffectedByCap() {
        // потолок не должен ломать обычную дорогу: 126-байтовая длина живёт
        var c = WsCodec()
        var f = Data([0x81, 126, 0x01, 0x2C])               // text len=300
        f.append(Data(repeating: 0x61, count: 300))
        XCTAssertEqual(c.feed(f).count, 1)
        XCTAssertFalse(c.malformed)
    }

    func testFragmentSumCappedLikeSingleFrame() {
        // N-1 (контрольный ревью LR-27): потолок одиночного кадра обходился
        // волной continuation-рамок (каждая ≤ потолка, сумма не ограничена) —
        // frag рос бы бесконечно. Сумма фрагментов ограничена тем же 1 МиБ.
        var c = WsCodec()
        var first = Data([0x01, 126, 0x10, 0x00])           // fin=0 text 4096
        first.append(Data(repeating: 0x61, count: 4096))
        XCTAssertTrue(c.feed(first).isEmpty)
        var wave = Data()
        for _ in 0..<257 {                                  // 257×4096 > 1 МиБ
            wave.append(Data([0x00, 126, 0x10, 0x00]))      // op=0 continuation
            wave.append(Data(repeating: 0x62, count: 4096))
        }
        XCTAssertTrue(c.feed(wave).isEmpty)                 // сообщение не выдаётся
        XCTAssertTrue(c.malformed, "сумма фрагментов ограничена, как кадр")
    }
}
