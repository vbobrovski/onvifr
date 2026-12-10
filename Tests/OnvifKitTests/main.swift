import Foundation
import CoreMedia

// Тест-раннер без XCTest: он в этой установке Command Line Tools отсутствует.
// ДахуаKit и тесты компилируются в один модуль, поэтому internal-типы доступны напрямую.

final class TestRunner {
    private var passed = 0
    private var failures: [(String, String)] = []

    func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if condition {
            passed += 1
        } else {
            failures.append((name, detail()))
        }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ name: String) {
        if actual == expected {
            passed += 1
        } else {
            failures.append((name, "получено \(actual), ожидалось \(expected)"))
        }
    }

    func fail(_ name: String, _ detail: String = "") {
        failures.append((name, detail))
    }

    func finish() -> Int32 {
        for (name, detail) in failures {
            print("✗ \(name)" + (detail.isEmpty ? "" : " — \(detail)"))
        }
        print("\nПройдено: \(passed), провалено: \(failures.count)")
        return failures.isEmpty ? 0 : 1
    }
}

let t = TestRunner()

// То же, что в приложении: SO_NOSIGPIPE не выставляется на сокете после RST,
// поэтому единственная надёжная защита — игнорировать сигнал процессом.
signal(SIGPIPE, SIG_IGN)

/// Вытаскивает значение поля из заголовка `Digest ...`.
func firstPiece(_ header: String, _ key: String) -> String? {
    guard let range = header.range(of: "\(key)=\"") else { return nil }
    let rest = header[range.upperBound...]
    guard let end = rest.firstIndex(of: "\"") else { return nil }
    return String(rest[rest.startIndex..<end])
}

// MARK: - MD5

func testMD5() {
    t.equal(MD5.hex(""), "d41d8cd98f00b204e9800998ecf8427e", "MD5 пустой строки")
    t.equal(MD5.hex("abc"), "900150983cd24fb0d6963f7d28e17f72", "MD5 «abc»")
    t.equal(
        MD5.hex("The quick brown fox jumps over the lazy dog"),
        "9e107d9d372bb6826bd81d3542a419d6",
        "MD5 панграммы"
    )
    // 56 байт — ровно граница, на которой нужно добавлять второй блок.
    t.equal(
        MD5.hex("12345678901234567890123456789012345678901234567890123456"),
        "49f193adce178490e34d1b3a4ec0064c",
        "MD5 56 байт (граница блока)"
    )
    t.equal(
        MD5.hex("123456789012345678901234567890123456789012345678901234567"),
        "23339de0ceca03763ff42d807768964d",
        "MD5 57 байт (второй блок)"
    )
    // Кириллица хэшируется по UTF-8, а не по UTF-16.
    t.equal(MD5.hex("камера"), "cedaa8812468afe4a1967ab4c1ef732e", "MD5 кириллицы (UTF-8)")
}

// MARK: - Digest-аутентификация

func testDigest() {
    // Пример из RFC 2617, 3.5. Осторожно: в самом RFC напечатана ошибочная HA1
    // (939e7578ed9e3c518a452acee763bce9), поэтому и напечатанный response неверен.
    // Правильные значения: HA1 = de05fbfe2c9efd7dc50c49d5176c6ae2,
    // HA2 = 39aff3a2bab6126f332b942af96d3366, response = 37464ac8591719e95967cefeec0084d9.
    // Сверено с системным md5 и с hashlib в Python.
    let challenge = DigestChallenge(
        realm: "testrealm@host.com",
        nonce: "dcd98b7102dd2f0e8b11d0f600bfb0c093",
        qop: ["auth", "auth-int"],
        algorithm: "MD5"
    )
    var auth = DigestAuth(
        username: "Mufasa",
        password: "Circle Of Pigs",
        challenge: challenge,
        cnonce: "0a4f113b"
    )
    let header = auth.authorizationHeader(method: "GET", uri: "/dir/index.html")
    t.check(
        header.contains("response=\"37464ac8591719e95967cefeec0084d9\""),
        "Digest MD5 по вектору RFC 2617 (с исправленной HA1)",
        header
    )
    t.check(header.contains("nc=00000001"), "Digest nc=00000001", header)
    t.check(header.contains("qop=auth"), "Digest qop=auth", header)

    let second = auth.authorizationHeader(method: "GET", uri: "/dir/index.html")
    t.check(second.contains("nc=00000002"), "Digest nc увеличивается", second)
    // Увеличившийся nonce count обязан менять и сам response.
    let firstResponse = firstPiece(header, "response")
    let secondResponse = firstPiece(second, "response")
    t.check(firstResponse != nil && secondResponse != nil && firstResponse != secondResponse,
            "Digest: новый nonce count — другой response", "\(firstResponse ?? "-") / \(secondResponse ?? "-")")

    // RFC 2069 (без qop)
    let legacy = DigestChallenge(realm: "r", nonce: "n")
    var legacyAuth = DigestAuth(username: "u", password: "p", challenge: legacy)
    let legacyHeader = legacyAuth.authorizationHeader(method: "DESCRIBE", uri: "/cam")
    t.check(!legacyHeader.contains("qop="), "Digest без qop для старого сервера", legacyHeader)

    // Разбор заголовка Dahua, включая qop со списком в кавычках и пробелы.
    let raw = "Digest realm=\"IP Camera\", nonce=\"9f8e7d6c\", qop=\"auth,auth-int\", stale=FALSE, algorithm=MD5, opaque=\"xyz\""
    guard let parsed = DigestChallenge(headerValue: raw) else {
        t.fail("Разбор WWW-Authenticate")
        return
    }
    t.equal(parsed.realm, "IP Camera", "realm разобран")
    t.equal(parsed.nonce, "9f8e7d6c", "nonce разобран")
    t.equal(parsed.qop, ["auth", "auth-int"], "qop разбит внутри кавычек")
    t.equal(parsed.opaque, "xyz", "opaque разобран")
    t.check(!parsed.stale, "stale=FALSE разобран")
    t.check(DigestChallenge(headerValue: "Basic realm=\"x\"") == nil, "Basic отвергнут")
    t.check(DigestChallenge(headerValue: "Digest realm=\"x\"") == nil, "Digest без nonce отвергнут")

    // md5-sess
    let sess = DigestChallenge(realm: "r", nonce: "n", qop: ["auth"], algorithm: "MD5-sess")
    var sessAuth = DigestAuth(username: "u", password: "p", challenge: sess, cnonce: "abc")
    let sessHeader = sessAuth.authorizationHeader(method: "DESCRIBE", uri: "/cam")
    t.check(sessHeader.contains("algorithm=MD5-sess"), "algorithm=MD5-sess передаётся", sessHeader)
}

// MARK: - SDP

func testSDP() {
    let h264SDP = """
    v=0
    o=- 1463143624 1463143624 IN IP4 192.168.1.64
    s=Media Server
    c=IN IP4 192.168.1.64
    t=0 0
    a=control:*
    m=video 0 RTP/AVP 96
    a=rtpmap:96 H264/90000
    a=fmtp:96 packetization-mode=1;profile-level-id=64001F;sprop-parameter-sets=Z2QAH6zZQFAFuhAAAAMAEAAAAwPI8YMZYA==,aO48gA==
    a=control:trackID=0
    """

    guard let info = SDPParser.parse(h264SDP) else {
        t.fail("SDP H.264 разобран")
        return
    }
    t.equal(info.codec, .h264, "SDP: кодек H.264")
    t.equal(info.payloadType, 96, "SDP: payload type 96")
    t.equal(info.clockRate, 90000, "SDP: тактовая частота 90000")
    t.equal(info.parameterSets.count, 2, "SDP: два sparse-набора (SPS+PPS)")
    t.equal(info.controlURI, "trackID=0", "SDP: control видеотрека")

    // Пробелы после точек с запятой и перед sprop — так иногда отдаёт прошивка.
    let spaceySDP = """
    m=video 0 RTP/AVP 98
    a=rtpmap:98 h264/90000
    a=fmtp:98 packetization-mode=1; sprop-parameter-sets=Z2QAH6zZQFAFug==,aO48gA==
    a=control:trackID=1
    """
    let spacey = SDPParser.parse(spaceySDP)
    t.check(spacey != nil, "SDP с пробелами разобран")
    t.equal(spacey?.parameterSets.count, 2, "SDP с пробелами: два набора")

    // H.265 под разными именами.
    for name in ["H265", "HEVC", "h265"] {
        let sdp = """
        m=video 0 RTP/AVP 99
        a=rtpmap:99 \(name)/90000
        a=control:trackID=0
        """
        t.equal(SDPParser.parse(sdp)?.codec, .h265, "SDP: кодек \(name) → H.265")
    }

    // Аудио раньше видео — видеотрек всё равно находится.
    let audioFirst = """
    m=audio 0 RTP/AVP 8
    a=rtpmap:8 PCMA/8000
    a=control:trackID=1
    m=video 0 RTP/AVP 96
    a=rtpmap:96 H264/90000
    a=control:trackID=0
    """
    t.equal(SDPParser.parse(audioFirst)?.codec, .h264, "SDP: видео найдено после аудио")

    // Только аудио — видео нет.
    let audioOnly = """
    m=audio 0 RTP/AVP 8
    a=rtpmap:8 PCMA/8000
    """
    t.check(SDPParser.parse(audioOnly) == nil, "SDP без видео → nil")

    // Неизвестный кодек.
    let mjpeg = """
    m=video 0 RTP/AVP 26
    a=rtpmap:26 JPEG/90000
    """
    t.check(SDPParser.parse(mjpeg) == nil, "SDP с MJPEG → nil")

    t.check(SDPParser.parse("v=0\n") == nil, "Пустой SDP → nil")
}

// MARK: - Потоковый разбор

func testStreamParser() throws {
    func response(_ body: String) -> Data {
        let header = "RTSP/1.0 200 OK\r\nCSeq: 101\r\nContent-Type: application/sdp\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
        return Data((header + body).utf8)
    }

    // Один ответ, пришедший двумя кусками.
    let whole = response("m=video 0 RTP/AVP 96\r\n")
    var parser = RTSPStreamParser()
    let splitAt = 20
    parser.append(whole.prefix(splitAt))
    t.check(parser.next() == nil, "Ответ: кусок без завершения → nil")
    parser.append(whole.suffix(from: splitAt))
    guard case .response(let message)? = parser.next() else {
        t.fail("Ответ: собран после склейки")
        return
    }
    t.equal(message.statusCode, 200, "Ответ: код 200")
    t.equal(message.bodyText, "m=video 0 RTP/AVP 96\r\n", "Ответ: тело целиком")

    // Ответ без тела + interleaved кадр в том же куске.
    var mixed = Data("RTSP/1.0 200 OK\r\nCSeq: 102\r\n\r\n".utf8)
    mixed.append(Data([0x24, 0x00, 0x00, 0x04, 0x80, 0x60, 0x00, 0x01]))
    var parser2 = RTSPStreamParser()
    parser2.append(mixed)

    guard case .response(let second)? = parser2.next() else {
        t.fail("Смешанный поток: первый ответ")
        return
    }
    t.equal(second.statusCode, 200, "Смешанный поток: ответ 200")
    guard case .interleaved(let channel, let payload)? = parser2.next() else {
        t.fail("Смешанный поток: interleaved кадр")
        return
    }
    t.equal(channel, 0, "Interleaved: канал 0")
    t.equal(Array(payload), [0x80, 0x60, 0x00, 0x01], "Interleaved: RTP-пакет целиком")
    t.check(parser2.next() == nil, "Поток исчерпан")

    // Несколько interleaved кадров подряд с разными каналами.
    var many = Data()
    for index in 0..<3 {
        many.append(Data([0x24, UInt8(index), 0x00, 0x01, UInt8(index)]))
    }
    var parser3 = RTSPStreamParser()
    parser3.append(many)
    for index in 0..<3 {
        guard case .interleaved(let channel, let payload)? = parser3.next() else {
            t.fail("Несколько кадров: кадр \(index)")
            return
        }
        t.equal(Int(channel), index, "Несколько кадров: канал \(index)")
        t.equal(payload, Data([UInt8(index)]), "Несколько кадров: данные \(index)")
    }

    // Кусок interleaved-пакета — ждём остаток. Длина объявлена 0x10 = 16 байт,
    // значит в пакете 4 байта заголовка (0x24, канал, длина) + 16 байт данных.
    var partial = RTSPStreamParser()
    partial.append(Data([0x24, 0x00, 0x00, 0x10, 0x80]))
    t.check(partial.next() == nil, "Неполный interleaved → nil")
    partial.append(Data(repeating: 0xaa, count: 15))
    guard case .interleaved(_, let full)? = partial.next() else {
        t.fail("Неполный interleaved: собран после остатка")
        return
    }
    t.equal(full.count, 16, "Неполный interleaved: длина 16")
    t.equal(full.first, 0x80, "Неполный interleaved: первый байт данных на месте")
}

// MARK: - RTP

func makeRTP(payload: [UInt8], marker: Bool, timestamp: UInt32, sequence: UInt16 = 1, payloadType: UInt8 = 96) -> Data {
    // Байт 1: marker в старшем бите, дальше payload type.
    var bytes: [UInt8] = [0x80, (marker ? 0x80 : 0x00) | (payloadType & 0x7f)]
    bytes.append(UInt8(sequence >> 8)); bytes.append(UInt8(sequence & 0xff))
    bytes.append(UInt8((timestamp >> 24) & 0xff)); bytes.append(UInt8((timestamp >> 16) & 0xff))
    bytes.append(UInt8((timestamp >> 8) & 0xff)); bytes.append(UInt8(timestamp & 0xff))
    bytes.append(contentsOf: [0, 0, 0, 1])
    bytes.append(contentsOf: payload)
    return Data(bytes)
}

func testRTP() {
    // Заголовок разобран верно.
    let packet = RTPPacket(makeRTP(payload: [0x65, 0x88], marker: true, timestamp: 1000, sequence: 7))
    t.check(packet != nil, "RTP: пакет разобран")
    t.equal(packet?.payloadType, 96, "RTP: payload type 96")
    t.equal(packet?.marker, true, "RTP: marker")
    t.equal(packet?.sequenceNumber, 7, "RTP: sequence")
    t.equal(packet?.timestamp, 1000, "RTP: timestamp")
    t.equal(packet?.payload, Data([0x65, 0x88]), "RTP: payload")

    t.check(RTPPacket(Data()) == nil, "RTP: пустой пакет → nil")
    t.check(RTPPacket(Data(repeating: 0, count: 11)) == nil, "RTP: 11 байт → nil")
    // Версия 1 (0x40…) вместо 2 — такой пакет принимать нельзя.
    t.check(RTPPacket(Data(repeating: 0x40, count: 20)) == nil, "RTP: неверная версия → nil")

    // CSRC + extension + padding: данные должны быть вырезаны верно.
    // padding = 4 означает, что последние 4 байта — счётчик, и 3 байта данных
    // перед ними и есть payload (последний байт padding — 0x04, то есть 4 байта).
    var complex: [UInt8] = [0xB1, 0xE0, 0x00, 0x02, 0, 0, 0x03, 0xE8, 0, 0, 0, 9]
    complex.append(contentsOf: [1, 2, 3, 4]) // один CSRC
    complex.append(contentsOf: [0xBE, 0xDE, 0x00, 0x01]) // extension, 1 слово
    complex.append(contentsOf: [0xAA, 0xBB, 0xCC, 0xDD])
    complex.append(contentsOf: [0x65, 0x01, 0x02]) // payload
    complex.append(contentsOf: [0, 0, 0, 4]) // padding 4
    let complexPacket = RTPPacket(Data(complex))
    t.equal(complexPacket?.payloadType, 96, "RTP: payload type при padding + extension")
    t.equal(complexPacket?.payload, Data([0x65, 0x01, 0x02]), "RTP: CSRC + extension + padding")

    // Одиночный NAL H.264 с marker → кадр сразу.
    let depacketizer = RTPDepacketizer(codec: .h264)
    let single = RTPPacket(makeRTP(payload: [0x65, 0x88, 0x84], marker: true, timestamp: 9000))!
    let unit = depacketizer.consume(single)
    t.equal(unit?.nalUnits.count, 1, "H.264: одиночный NAL")
    t.equal(unit?.isKeyframe, true, "H.264: IDR определён как ключевой кадр")
    t.equal(unit?.nalUnits.first, Data([0x65, 0x88, 0x84]), "H.264: NAL сохранён как есть")

    // FU-A: три фрагмента одного NAL.
    let fu = RTPDepacketizer(codec: .h264)
    let first = RTPPacket(makeRTP(payload: [0x7C, 0x85, 0x11, 0x22], marker: false, timestamp: 100))!
    let middle = RTPPacket(makeRTP(payload: [0x7C, 0x05, 0x33], marker: false, timestamp: 100))!
    let last = RTPPacket(makeRTP(payload: [0x7C, 0x45, 0x44], marker: true, timestamp: 100))!
    t.check(fu.consume(first) == nil, "H.264 FU-A: после первого фрагмента кадра нет")
    t.check(fu.consume(middle) == nil, "H.264 FU-A: после второго фрагмента кадра нет")
    let assembled = fu.consume(last)
    t.equal(assembled?.nalUnits, [Data([0x65, 0x11, 0x22, 0x33, 0x44])], "H.264 FU-A: NAL собран")
    t.equal(assembled?.isKeyframe, true, "H.264 FU-A: тип NAL восстановлен (IDR)")

    // STAP-A: два NAL в одном пакете.
    let stap = RTPDepacketizer(codec: .h264)
    let stapPayload: [UInt8] = [0x18, 0x00, 0x02, 0x67, 0x42, 0x00, 0x02, 0x68, 0xCE]
    let stapUnit = stap.consume(RTPPacket(makeRTP(payload: stapPayload, marker: true, timestamp: 5))!)
    t.equal(stapUnit?.nalUnits.count, 2, "H.264 STAP-A: два NAL")
    t.equal(stapUnit?.nalUnits.first, Data([0x67, 0x42]), "H.264 STAP-A: первый NAL")
    t.equal(stapUnit?.nalUnits.last, Data([0x68, 0xCE]), "H.264 STAP-A: второй NAL")

    // Смена метки времени без marker закрывает предыдущий кадр.
    let flush = RTPDepacketizer(codec: .h264)
    _ = flush.consume(RTPPacket(makeRTP(payload: [0x41, 0x01], marker: false, timestamp: 200))!)
    let flushed = flush.consume(RTPPacket(makeRTP(payload: [0x41, 0x02], marker: false, timestamp: 300))!)
    t.equal(flushed?.nalUnits, [Data([0x41, 0x01])], "H.264: кадр закрыт по смене timestamp")

    // H.265 одиночный NAL (IDR_W_RADL, тип 19 → первый байт 0x26).
    let h265 = RTPDepacketizer(codec: .h265)
    let h265Unit = h265.consume(RTPPacket(makeRTP(payload: [0x26, 0x01, 0xAA], marker: true, timestamp: 1))!)
    t.equal(h265Unit?.nalUnits.count, 1, "H.265: одиночный NAL")
    t.equal(h265Unit?.isKeyframe, true, "H.265: IRAP определён как ключевой")

    // H.265 FU (тип 49): два фрагмента.
    let h265fu = RTPDepacketizer(codec: .h265)
    let fuNalType: UInt8 = 19
    _ = h265fu.consume(RTPPacket(makeRTP(payload: [0x62, 0x01, 0x80 | fuNalType, 0xBE, 0xEF], marker: false, timestamp: 10))!)
    let h265assembled = h265fu.consume(RTPPacket(makeRTP(payload: [0x62, 0x01, 0x40 | fuNalType, 0x01], marker: true, timestamp: 10))!)
    t.equal(h265assembled?.nalUnits.count, 1, "H.265 FU: один NAL")
    t.equal(h265assembled?.nalUnits.first?.count, 5, "H.265 FU: длина 2+3")
    t.equal(h265assembled?.nalUnits.first?.first, 0x26, "H.265 FU: заголовок восстановлен")

    // reset() выбрасывает недоделанный кадр.
    let lost = RTPDepacketizer(codec: .h264)
    _ = lost.consume(RTPPacket(makeRTP(payload: [0x7C, 0x85, 0x11], marker: false, timestamp: 400))!)
    lost.reset()
    let afterReset = lost.consume(RTPPacket(makeRTP(payload: [0x41, 0x01], marker: true, timestamp: 500))!)
    t.equal(afterReset?.nalUnits, [Data([0x41, 0x01])], "reset(): мусор отброшен")
}

// MARK: - Сборка CMSampleBuffer

func testSampleBuffer() {
    let builder = SampleBufferBuilder(codec: .h264, parameterSets: [])
    t.check(builder.formatDescription == nil, "Без SPS/PPS описание формата не строится")
    t.check(builder.makeSampleBuffer(from: VideoAccessUnit(nalUnits: [Data([0x41, 0x01])], isKeyframe: false, timestamp: 0)) == nil,
            "Без SPS/PPS кадр не собирается")

    // Порядок и дедупликация параметров.
    let sps = Data([0x67, 0x42, 0x00, 0x1f])
    let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    let normalized = SampleBufferBuilder.normalizedParameterSets(codec: .h264, parameterSets: [pps, sps, pps])
    t.equal(normalized, [sps, pps], "SPS/PPS отсортированы и без дублей")

    let vps = Data([0x40, 0x01, 0x0C])
    let hevcSPS = Data([0x42, 0x01, 0x01])
    let hevcPPS = Data([0x44, 0x01, 0xC0])
    let hevc = SampleBufferBuilder.normalizedParameterSets(codec: .h265, parameterSets: [hevcPPS, hevcSPS, vps])
    t.equal(hevc, [vps, hevcSPS, hevcPPS], "H.265: VPS/SPS/PPS по порядку")

    // Параметры из кадра подхватываются.
    let absorbing = SampleBufferBuilder(codec: .h264, parameterSets: [])
    let changed = absorbing.absorbParameterSets(from: VideoAccessUnit(nalUnits: [sps, pps, Data([0x41])], isKeyframe: true, timestamp: 0))
    t.check(changed, "Параметры из кадра подхвачены")
    t.equal(absorbing.parameterSets, [sps, pps], "Параметры из кадра сохранены")
    t.check(!absorbing.absorbParameterSets(from: VideoAccessUnit(nalUnits: [sps, pps], isKeyframe: true, timestamp: 0)),
            "Повторные те же параметры не считаются изменением")

    // Метки времени: монотонно и без скачков на переполнении.
    let timing = SampleBufferBuilder(codec: .h264, parameterSets: [])
    t.equal(timing.nextPresentationTime(rtpTimestamp: 90_000).seconds, 0, "Время: первый кадр — 0")
    t.equal(timing.nextPresentationTime(rtpTimestamp: 93_000).seconds, 1.0 / 30, "Время: шаг 3000 тиков = 1/30 с")
    // Метка около максимума и сразу после обёртывания.
    timing.resetTiming()
    _ = timing.nextPresentationTime(rtpTimestamp: UInt32.max - 1500)
    let wrapped = timing.nextPresentationTime(rtpTimestamp: 1499)
    t.check(abs(wrapped.seconds - 3000.0 / 90000.0) < 0.000001, "Время: переполнение 32 бит", "\(wrapped.seconds)")
}

// MARK: - Модель камеры

func testCamera() {
    var camera = Camera(name: "Вход", host: "192.168.1.64", channel: 3, subtype: 0)
    t.equal(camera.requestURI, "/cam/realmonitor?channel=3&subtype=0", "URI: канал и поток")
    t.equal(camera.hostHeader, "192.168.1.64", "Host: порт 554 не пишется")
    t.equal(camera.displayURL, "rtsp://admin@192.168.1.64/cam/realmonitor?channel=3&subtype=0", "displayURL")

    camera.port = 8554
    t.equal(camera.hostHeader, "192.168.1.64:8554", "Host с нестандартным портом")

    // Нормализация пользовательского ввода.
    var messy = Camera(name: "  ", host: " rtsp://admin@10.0.0.5:8554/ ", path: "", channel: 0)
    messy.sanitize()
    t.equal(messy.host, "10.0.0.5", "sanitize: схема, логин, слэш убраны")
    t.equal(messy.port, 8554, "sanitize: порт вытащен из хоста")
    t.equal(messy.path, "/cam/realmonitor", "sanitize: пустой путь заменён")
    t.equal(messy.channel, 1, "sanitize: канал не меньше 1")
    t.equal(messy.name, "10.0.0.5", "sanitize: имя подставлено из хоста")

    var plain = Camera(host: "camera.local")
    plain.sanitize()
    t.equal(plain.host, "camera.local", "sanitize: имя хоста с точками не портится")

    var ipv6 = Camera(host: "[fe80::1]:554")
    ipv6.sanitize()
    t.equal(ipv6.host, "[fe80::1]:554", "sanitize: IPv6-литерал не разрезан по двоеточию")

    t.check(Camera(host: " ").isConfigured == false, "isConfigured: пустой хост")
    t.check(Camera(host: "1.2.3.4").isConfigured, "isConfigured: хороший хост")

    // JSON-круговорот — камера сохраняется и читается без потерь.
    let coded = Camera(name: "Склад", host: "10.0.0.9", channel: 2, subtype: 1)
    if let data = try? JSONEncoder().encode(coded),
       let decoded = try? JSONDecoder().decode(Camera.self, from: data) {
        t.equal(decoded, coded, "JSON: камера переживает круговорот")
    } else {
        t.fail("JSON: сериализация камеры")
    }
}

// MARK: - Перестановка камер

func testReordering() {
    let list = ["A", "B", "C", "D"]

    // Вверх и вниз — то, что делает перетаскивание в списке.
    t.equal(Reordering.reorder(list, from: [0], to: 2), ["B", "A", "C", "D"],
            "Перестановка: первый на второе место")
    t.equal(Reordering.reorder(list, from: [0], to: 4), ["B", "C", "D", "A"],
            "Перестановка: первый в конец")
    t.equal(Reordering.reorder(list, from: [3], to: 0), ["D", "A", "B", "C"],
            "Перестановка: последний в начало")
    t.equal(Reordering.reorder(list, from: [1], to: 3), ["A", "C", "B", "D"],
            "Перестановка: второй на третье место")

    // Перенос группы сохраняет её внутренний порядок.
    t.equal(Reordering.reorder(list, from: [0, 1], to: 4), ["C", "D", "A", "B"],
            "Перестановка: группа в конец, порядок сохранён")
    t.equal(Reordering.reorder(list, from: [2, 3], to: 1), ["A", "C", "D", "B"],
            "Перестановка: группа в середину")

    // Края и мусор.
    t.equal(Reordering.reorder(list, from: [1], to: 1), list,
            "Перестановка: на своё место — без изменений")
    t.equal(Reordering.reorder(list, from: [1], to: 99), ["A", "C", "D", "B"],
            "Перестановка: место за краем прижимается")
    t.equal(Reordering.reorder(list, from: [1], to: -5), ["B", "A", "C", "D"],
            "Перестановка: отрицательное место прижимается")
    t.equal(Reordering.reorder(list, from: [], to: 1), list,
            "Перестановка: пустой перенос не меняет список")
    t.equal(Reordering.reorder(list, from: [9], to: 1), list,
            "Перестановка: несуществующий индекс не меняет список")
    t.equal(Reordering.reorder([Int](), from: [0], to: 0), [],
            "Перестановка: пустой список")
    t.equal(Reordering.reorder(["X"], from: [0], to: 1), ["X"],
            "Перестановка: единственный элемент")

    // Кнопки «выше»/«ниже»: место считается с учётом стороны переноса.
    t.equal(Reordering.shiftedDestination(1, by: 1, count: 4), 3, "Сдвиг: вниз — место за целью")
    t.equal(Reordering.shiftedDestination(1, by: -1, count: 4), 0, "Сдвиг: вверх — место цели")
    t.check(Reordering.shiftedDestination(0, by: -1, count: 4) == nil, "Сдвиг: выше первого нельзя")
    t.check(Reordering.shiftedDestination(3, by: 1, count: 4) == nil, "Сдвиг: ниже последнего нельзя")
    t.check(Reordering.shiftedDestination(0, by: 1, count: 1) == nil, "Сдвиг: единственный элемент")
    t.check(Reordering.shiftedDestination(5, by: 1, count: 4) == nil, "Сдвиг: индекса нет")
}

// MARK: - Абсолютный URI запроса

func testAbsoluteRequestURI() {
    // Относительный путь достраивается схемой, хостом и портом.
    let relative = RTSPConfiguration(host: "192.168.88.23", port: 554, requestURI: "/live/main")
    t.equal(relative.absoluteRequestURI, "rtsp://192.168.88.23:554/live/main",
            "Абсолютный URI: относительный путь достроен")

    // Порт нестандартный — он обязан попасть в URI.
    let customPort = RTSPConfiguration(host: "10.0.0.7", port: 8554, requestURI: "/stream1")
    t.equal(customPort.absoluteRequestURI, "rtsp://10.0.0.7:8554/stream1",
            "Абсолютный URI: нестандартный порт")

    // Путь без ведущего слэша тоже приводится к правильному виду.
    let bare = RTSPConfiguration(host: "1.2.3.4", requestURI: "live/main")
    t.equal(bare.absoluteRequestURI, "rtsp://1.2.3.4:554/live/main",
            "Абсолютный URI: слэш добавлен")

    // Query-строка Dahua остаётся нетронутой.
    let dahua = RTSPConfiguration(host: "192.168.1.64",
                                  requestURI: "/cam/realmonitor?channel=1&subtype=1")
    t.equal(dahua.absoluteRequestURI, "rtsp://192.168.1.64:554/cam/realmonitor?channel=1&subtype=1",
            "Абсолютный URI: параметры канала сохранены")

    // Уже абсолютный URI не трогаем — обратное подключение камеры сохраняется.
    let already = RTSPConfiguration(host: "10.0.0.1", port: 554,
                                    requestURI: "rtsp://10.0.0.9:8554/live/ch1")
    t.equal(already.absoluteRequestURI, "rtsp://10.0.0.9:8554/live/ch1",
            "Абсолютный URI: готовый URI не переписывается")
}

// MARK: - Выбор потока ONVIF

func testONVIFSelection() {
    let selection = ONVIFSelection(
        serviceAddress: "http://192.168.88.23/onvif/device_service",
        profileToken: "Profile_Main",
        profileName: "Main"
    )
    t.equal(selection.deviceHost, "192.168.88.23", "Выбор ONVIF: хост из адреса службы")
    t.check(!selection.isEmpty, "Выбор ONVIF: заполнен")

    let empty = ONVIFSelection(serviceAddress: "  ", profileToken: "", profileName: "")
    t.check(empty.isEmpty, "Выбор ONVIF: пустой распознаётся")

    // Камера носит выбор потока вместе с собой.
    var camera = Camera(host: "192.168.88.23",
                             streamURIOverride: "rtsp://192.168.88.23:554/live/main")
    camera.onvif = selection
    t.equal(camera.onvif?.profileToken, "Profile_Main", "Камера: профиль ONVIF записан")

    if let data = try? JSONEncoder().encode(camera),
       let decoded = try? JSONDecoder().decode(Camera.self, from: data) {
        t.equal(decoded.onvif, selection, "Камера: выбор потока переживает JSON")
    } else {
        t.fail("Камера: сериализация выбора потока")
    }

    // Файл, сохранённый до появления выбора потока, читается без ошибок.
    let legacy = Data(#"{"id":"6F0B6E64-1111-2222-3333-444455556666","name":"Старая","host":"5.6.7.8","port":554,"username":"admin","path":"/cam/realmonitor","channel":1,"subtype":1,"useTCP":true}"#.utf8)
    let oldCamera = try? JSONDecoder().decode(Camera.self, from: legacy)
    t.check(oldCamera?.onvif == nil, "Камера: старый JSON без выбора потока читается")

    // sanitize отбрасывает недозаполненный выбор и не теряет полный.
    var broken = Camera(host: "1.2.3.4")
    broken.onvif = ONVIFSelection(serviceAddress: "", profileToken: "Profile_1")
    broken.sanitize()
    t.check(broken.onvif == nil, "Камера: выбор без адреса службы отброшен")

    var incomplete = Camera(host: "1.2.3.4")
    incomplete.onvif = ONVIFSelection(serviceAddress: "http://1.2.3.4/onvif/device_service", profileToken: " ")
    incomplete.sanitize()
    t.check(incomplete.onvif == nil, "Камера: выбор без профиля отброшен")

    var good = Camera(host: "1.2.3.4")
    good.onvif = selection
    good.sanitize()
    t.equal(good.onvif, selection, "Камера: заполненный выбор ONVIF сохраняется")
}

func testONVIFProfileLabels() {
    let named = ONVIFProfile(token: "Profile_Main", name: "Main", width: 1920, height: 1080, encoding: "H264")
    t.equal(named.shortName, "Main", "Профиль: короткое имя — имя камеры")
    t.equal(named.resolutionLabel, "1920×1080 · H264", "Профиль: разрешение и кодек")

    let bare = ONVIFProfile(token: "Profile_Sub", name: "")
    t.equal(bare.shortName, "Profile_Sub", "Профиль: без имени — токен")
    t.equal(bare.resolutionLabel, "", "Профиль: без разрешения подписи нет")

    let sizeOnly = ONVIFProfile(token: "P", name: "", width: 640, height: 360)
    t.equal(sizeOnly.resolutionLabel, "640×360", "Профиль: только разрешение")
}

func testONVIFEncodingNormalization() {
    // Uniview присылает вместо имени кодека его номер в перечислении ONVIF:
    // 0 JPEG, 1 MPEG4, 2 H264, 3 H265. Иначе подпись в списке — «(3)».
    func codec(_ raw: String) -> String? {
        XMLTree.parse("<r><Encoding>\(raw)</Encoding></r>").flatMap { ONVIFClient.encoding($0) }
    }

    t.equal(codec("3"), "H265", "Кодек: 3 → H265")
    t.equal(codec(" 3 "), "H265", "Кодек: номер с пробелами")
    t.equal(codec("2"), "H264", "Кодек: 2 → H264")
    t.equal(codec("1"), "MPEG4", "Кодек: 1 → MPEG4")
    t.equal(codec("0"), "JPEG", "Кодек: 0 → JPEG")

    // Имена прошивки пишут в разном регистре и с точкой; приводим к одному виду.
    t.equal(codec("H264"), "H264", "Кодек: H264 как есть")
    t.equal(codec("h.265"), "H265", "Кодек: h.265 → H265")
    t.equal(codec("HEVC"), "H265", "Кодек: HEVC → H265")
    t.equal(codec("MJPEG"), "JPEG", "Кодек: MJPEG → JPEG")

    // Незнакомое значение не выбрасываем и не выдумываем: показываем как есть.
    t.equal(codec("AV1"), "AV1", "Кодек: незнакомое значение остаётся")
    t.check(codec("   ") == nil, "Кодек: пустое — не кодек")

    // Внутри конфигурации бывает вложенный Encoding (профиль с расширением).
    // Берём прямой ребёнок, иначе подпись подменится чужим значением.
    let nested = """
    <r><VideoEncoderConfiguration>
      <Encoding>H264</Encoding>
      <Extension><Encoding>3</Encoding></Extension>
    </VideoEncoderConfiguration></r>
    """
    guard let tree = XMLTree.parse(nested) else {
        t.fail("Кодек: разбор вложенного Encoding")
        return
    }
    t.equal(ONVIFClient.encoding(tree), "H264", "Кодек: берётся прямой ребёнок, а не вложенный")
}

// MARK: - Кэш паролей

func testCredentials() {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dahua-test-\(UUID().uuidString)")
    let file = directory.appendingPathComponent("secrets.json")
    defer { try? FileManager.default.removeItem(at: directory) }

    let id = UUID()
    let store = CredentialsStore(url: file)
    t.check(store.password(for: id) == nil, "Пароли: сначала пусто")
    store.setPassword("pa55", for: id)
    t.equal(store.password(for: id), "pa55", "Пароли: сохранён")

    let permissions = try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    t.equal(permissions, 0o600, "Пароли: права файла 0600")

    let reopened = CredentialsStore(url: file)
    t.equal(reopened.password(for: id), "pa55", "Пароли: читаются после перезапуска")

    store.removePassword(for: id)
    t.check(CredentialsStore(url: file).password(for: id) == nil, "Пароли: удалён")
}

// MARK: - Запуск

/// Отмечает тест в stderr до запуска и его время после.
/// Стандартный вывод при перенаправлении в файл копится в буфере, и по нему
/// нельзя понять, на каком тесте прогон встал. stderr пишется сразу.
func step(_ name: String, _ body: () throws -> Void) rethrows {
    FileHandle.standardError.write(Data("\u{2192} \(name)\n".utf8))
    let started = Date()
    try body()
    let elapsed = Date().timeIntervalSince(started)
    if elapsed > 0.5 {
        let line = String(format: "   %.1f c — %@\n", elapsed, name)
        FileHandle.standardError.write(Data(line.utf8))
    }
}

step("MD5") { testMD5() }
step("SHA1") { testSHA1() }
step("Digest") { testDigest() }
step("SDP") { testSDP() }
try step("Парсер потока") { try testStreamParser() }
step("RTP") { testRTP() }
step("SampleBuffer") { testSampleBuffer() }
step("Камера") { testCamera() }
step("Перестановка камер") { testReordering() }
step("Абсолютный URI в запросах") { testAbsoluteRequestURI() }
step("Выбор потока ONVIF") { testONVIFSelection() }
step("Подписи профилей") { testONVIFProfileLabels() }
step("Кодек из ONVIF") { testONVIFEncodingNormalization() }
step("Учётные данные") { testCredentials() }
step("ONVIF XML") { testONVIFXML() }
step("ONVIF опрос") { testONVIFProbe() }
try step("HTTP-клиент") { try testHTTPClientParse() }
step("ONVIF безопасность") { testONVIFSecurity() }
try step("ONVIF клиент") { try testONVIFClient() }
try step("ONVIF повтор с открытым паролем") { try testONVIFRetryWithPlainPassword() }
try step("ONVIF только HTTPS") { try testONVIFHttpsOnlyIsNotAuthFailure() }
try step("ONVIF неверный пароль") { try testONVIFWrongPassword() }
try step("ONVIF занятость") { try testONVIFBusyRetry() }
try step("ONVIF понятная ошибка занятости") { try testONVIFBusyGivesClearError() }
try step("ONVIF кеш возможностей") { try testONVIFCapabilitiesCached() }
try step("ONVIF запоминание авторизации") { try testONVIFRemembersPlainAuth() }
step("Переопределение потока камеры") { testCameraStreamOverride() }
step("Выбор потока ONVIF") { testONVIFProfileSelection() }
step("Сквозной сценарий") { testEndToEnd() }

// Устойчивость: мусор, рваные данные, обрывы, большие списки.
step("Устойчивость: парсер RTSP") { testRTSPStreamParserStability() }
step("Устойчивость: RTP-пакет") { testRTPPacketStability() }
step("Устойчивость: склейка кадров") { testDepacketizerStability() }
step("Устойчивость: SDP") { testSDPStability() }
step("Устойчивость: XML") { testXMLStability() }
step("Устойчивость: хранилище") { testStoreStability() }

// Сокеты и ожидания по 3 с — только по флагу, чтобы не тормозить основной прогон.
// Запуск: ./build/tests connection
if CommandLine.arguments.contains("connection") {
    try step("Устойчивость: обрывы связи") { try testConnectionStability() }
}

exit(t.finish())
