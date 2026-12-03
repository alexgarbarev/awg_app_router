import XCTest
@testable import AWGAppRouterKit

/// clash_api отвечает по HTTP/1.1, и Go net/http при streaming-теле больше
/// буфера (2048 Б) отдаёт chunked БЕЗ Content-Length — живой спайк 03.12:
/// GET /connections с 30 соединениями пришёл chunked, raw-чтение демона
/// видело «2b3c\r\n{...» и JSON разваливался (LR-42: фикс в тестах зелёный,
/// в бою на 31 соединении — молчаливый fallback).
final class ClashHTTPTests: XCTestCase {

    private let chunkedHead = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
        + "Transfer-Encoding: chunked\r\nConnection: close"

    func testОдиночныйЧанк() {
        let raw = Data("12\r\n{\"connections\":[]}\r\n0\r\n\r\n".utf8)   // 18 байт = 0x12
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, raw), "{\"connections\":[]}")
    }

    func testМультиЧанкСклеивается() {
        let json = String(repeating: "{\"a\":1}", count: 500)   // >2048 в трёх чанках
        let raw = Data(json.utf8).chunkFramed(size: 900)
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, raw), json)
    }

    func testРасширениеЧанкаПослеТочкиСЗапятойИгнорируется() {
        let raw = Data("A;ext=1\r\n0123456789\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, raw), "0123456789")
    }

    func testТрейлерыПослеНулевогоЧанкаИгнорируются() {
        let raw = Data("5\r\nhello\r\n0\r\nX-Trail: zzz\r\n\r\n".utf8)
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, raw), "hello")
    }

    func testHexРазмерВВерхнемРегистре() {
        let piece = String(repeating: "x", count: 0x1F4)        // 500 = 0x1f4
        let raw = Data("1F4\r\n\(piece)\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, raw), piece)
    }

    func testНеChunkedОтветВозвращаетсяКакЕсть() {
        let head = "HTTP/1.1 200 OK\r\nContent-Length: 17"
        let raw = Data("{\"connections\":[]}".utf8)
        XCTAssertEqual(ClashHTTP.decodeBody(head: head, raw), "{\"connections\":[]}")
    }

    func testРегистрЗаголовкаНеВажен() {
        let head = "HTTP/1.1 200 OK\r\nTRANSFER-ENCODING: Chunked"
        let raw = Data("2\r\nok\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(ClashHTTP.decodeBody(head: head, raw), "ok")
    }

    func testМусорВместоФреймингаNil() {
        // ровно то, что раньше молча проваливалось в JSONSerialization
        XCTAssertNil(ClashHTTP.decodeBody(head: chunkedHead, Data("{\"connections\":[]}".utf8)))
    }

    func testОбрубанныйЧанкNil() {
        let raw = Data("64\r\nshort\r\n".utf8)                  // обещано 100, пришло 5
        XCTAssertNil(ClashHTTP.decodeBody(head: chunkedHead, raw))
    }

    // MARK: - враждебные размеры чанков (G-1 ревью 1.3.0): мусор обязан быть
    // nil, но НЕ trap root-демона. До гейта: «-2…» → b[(j+2)..<j] — invalid
    // range fatalError; «7fffffffffffffff…» → overflow на dataStart + size.

    func testОтрицательныйРазмерНеКрашит() {
        XCTAssertNil(ClashHTTP.decodeBody(head: chunkedHead, Data("-2\r\n\r\n".utf8)))
    }

    func testГигантскийРазмерНеКрашит() {
        let raw = Data("7fffffffffffffff\r\n".utf8) + Data("x".utf8)
        XCTAssertNil(ClashHTTP.decodeBody(head: chunkedHead, raw))
    }

    func testПлюсПрефиксРазмераЭтоЛегитимныйПоложительный() {
        // Int(_, radix:16) принимает «+»: валидное не выбрасывать
        let raw = Data("+4\r\nabcd\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, raw), "abcd")
    }

    func testНетФинальногоCRLFПослеЧанкаNil() {
        let raw = Data("2\r\nok\r\n".utf8)                      // чанк есть, нет CRLF/0-чанка
        XCTAssertNil(ClashHTTP.decodeBody(head: chunkedHead, raw))
    }

    func testПустойChunkedТелоПустаяСтрока() {
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, Data("0\r\n\r\n".utf8)), "")
    }

    func testUTF8НаГраницеЧанковНеЛомается() {
        let json = "{\"dst\":\"Яндекс Музыка 🎧\"}"
        let raw = Data(json.utf8).chunkFramed(size: 7)          // рвём внутри мультибайтных
        XCTAssertEqual(ClashHTTP.decodeBody(head: chunkedHead, raw), json)
    }
}

private extension Data {
    /// упаковка тела в chunked-фрейминг по size байт на чанк
    func chunkFramed(size: Int) -> Data {
        var out = Data()
        var i = startIndex
        while i < endIndex {
            let end = Swift.min(i + size, endIndex)
            let piece = self[i..<end]
            out.append(Data(String(format: "%x\r\n", piece.count).utf8))
            out.append(piece)
            out.append(Data("\r\n".utf8))
            i = end
        }
        out.append(Data("0\r\n\r\n".utf8))
        return out
    }
}
