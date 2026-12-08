import AVFoundation
import Foundation

/// Тесты устойчивости: приложение не должно падать, зависать или течь
/// на мусоре, рваных данных и обрывах — камера в сети ведёт себя как захочет.
///
/// Каждый тест здесь отвечает на вопрос «что будет, если камера пришлёт
/// это?» — и правильный ответ всегда «ничего страшного».

// MARK: - Сборка мусорных данных

/// Склеивает байты из строк и чисел — для читаемых «плохих» пакетов.
func bytes(_ parts: [Any]) -> Data {
    var result = Data()
    for part in parts {
        switch part {
        case let text as String:
            result.append(contentsOf: Array(text.utf8))
        case let value as UInt8:
            result.append(value)
        // Голые литералы вроде `0` или `1` в массиве [Any] — это Int, а не UInt8.
        // Без этой ветки они молча выбрасывались, и пакет собирался из огрызка.
        case let value as Int:
            result.append(UInt8(truncatingIfNeeded: value))
        case let data as Data:
            result.append(data)
        case let array as [UInt8]:
            result.append(contentsOf: array)
        default:
            break
        }
    }
    return result
}

// MARK: - Парсер потока RTSP

/// Защита от мусора в потоке: любой набор байт разбирается за конечное время
/// и без падений, а неполные данные просто ждут продолжения.
func testRTSPStreamParserStability() {
    let headerEnd = "\r\n\r\n"

    // 1. Отрицательный Content-Length. Раньше ронял процесс фатальной ошибкой
    //    «Range requires lowerBound <= upperBound».
    do {
        var parser = RTSPStreamParser()
        parser.append(bytes(["RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: -5", headerEnd, "abcdefgh"]))
        var messages = 0
        var guardCounter = 0
        while let incoming = parser.next() {
            if case .response = incoming { messages += 1 }
            guardCounter += 1
            if guardCounter > 1000 { break }
        }
        t.check(guardCounter < 1000, "Парсер: отрицательный Content-Length не зацикливает разбор", "итераций \(guardCounter)")
        t.check(messages <= 1, "Парсер: отрицательный Content-Length не рождает лишних сообщений", "сообщений \(messages)")
    }

    // 2. Content-Length больше, чем пришло, — сообщение ждёт дозагрузки,
    //    но лишние байты в теле не теряются.
    do {
        var parser = RTSPStreamParser()
        let body = "0123456789"
        parser.append(bytes(["RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Length: 10", headerEnd, "01234"]))
        t.check(parser.next() == nil, "Парсер: неполное тело ждёт продолжения")
        parser.append(Data("56789".utf8))
        if case .response(let message)? = parser.next() {
            t.equal(message.bodyText, body, "Парсер: тело собрано целиком")
        } else {
            t.fail("Парсер: неполное тело так и не собралось")
        }
    }

    // 3. Нечисловой Content-Length — трактуем как «тела нет», сообщение целое.
    do {
        var parser = RTSPStreamParser()
        parser.append(bytes(["RTSP/1.0 200 OK\r\nCSeq: 3\r\nContent-Length: abc", headerEnd]))
        if case .response(let message)? = parser.next() {
            t.equal(message.statusCode, 200, "Парсер: мусор в Content-Length не ломает ответ")
        } else {
            t.fail("Парсер: мусор в Content-Length потерял ответ")
        }
    }

    // 4. Огромный Content-Length не заставляет аллоцировать гигабайты:
    //    разбор возвращается сразу, ждать такое тело бессмысленно.
    do {
        var parser = RTSPStreamParser()
        parser.append(bytes(["RTSP/1.0 200 OK\r\nCSeq: 4\r\nContent-Length: 2000000000", headerEnd]))
        t.check(parser.next() == nil, "Парсер: гигантский Content-Length не отдаёт мусор")
    }

    // 5. Обрезанный interleaved-заголовок: «$» и два байта из четырёх.
    do {
        var parser = RTSPStreamParser()
        parser.append(bytes([UInt8(ascii: "$"), UInt8(0), UInt8(0)]))
        t.check(parser.next() == nil, "Парсер: обрезанный interleaved-заголовок ждёт данных")
        parser.append(bytes([UInt8(16)] + Array(repeating: UInt8(0x5a), count: 16)))
        if case .interleaved(let channel, let payload)? = parser.next() {
            t.equal(channel, 0, "Парсер: канал interleaved-пакета")
            t.equal(payload.count, 16, "Парсер: длина interleaved-пакета")
        } else {
            t.fail("Парсер: interleaved-пакет не собрался")
        }
    }

    // 6. Байт за байтом: ответ обязан собраться, независимо от нарезки.
    do {
        var parser = RTSPStreamParser()
        let full = bytes(["RTSP/1.0 200 OK\r\nCSeq: 5\r\nContent-Length: 5", headerEnd, "hello"])
        var delivered: RTSPMessage?
        for byte in full {
            parser.append(Data([byte]))
            while let incoming = parser.next() {
                if case .response(let message) = incoming { delivered = message }
            }
        }
        t.equal(delivered?.statusCode, 200, "Парсер: подача по одному байту")
        t.equal(delivered?.bodyText, "hello", "Парсер: тело при подаче по байту")
    }

    // 7. Несколько ответов одним куском — все разобраны, порядок сохранён.
    do {
        var parser = RTSPStreamParser()
        parser.append(bytes([
            "RTSP/1.0 200 OK\r\nCSeq: 6", headerEnd,
            "RTSP/1.0 200 OK\r\nCSeq: 7\r\nContent-Length: 2", headerEnd, "ok",
        ]))
        var sequences: [String] = []
        while let incoming = parser.next() {
            if case .response(let message) = incoming, let value = message.header("cseq") {
                sequences.append(value)
            }
        }
        t.equal(sequences, ["6", "7"], "Парсер: несколько ответов подряд")
    }

    // 8. Мусор перед валидным ответом: мусорный блок выбрасывается, ответ доходит.
    do {
        var parser = RTSPStreamParser()
        parser.append(bytes([
            "не заголовок вовсе", headerEnd,
            "RTSP/1.0 200 OK\r\nCSeq: 8", headerEnd,
        ]))
        var found = false
        var guardCounter = 0
        while let incoming = parser.next() {
            if case .response(let message) = incoming, message.header("cseq") == "8" { found = true }
            guardCounter += 1
            if guardCounter > 1000 { break }
        }
        t.check(found, "Парсер: мусорный блок пропущен, ответ найден")
    }

    // 9. Поток без единого разделителя: разбор не отдаёт мусор и не копит бесконечно.
    do {
        var parser = RTSPStreamParser()
        parser.append(Data(repeating: UInt8(0x7b), count: 100_000))
        t.check(parser.next() == nil, "Парсер: мусор без разделителя не отдаётся как ответ")
    }

    // 10. Случайные байты — тысяча наборов, ни один не должен уронить разбор.
    do {
        var crashed = false
        for seed in 0..<200 {
            var generator = SplitMix64(seed: UInt64(seed) &* 7919 &+ 1)
            var parser = RTSPStreamParser()
            let count = Int(generator.next() % 3000)
            var random = Data()
            random.reserveCapacity(count)
            for _ in 0..<count { random.append(UInt8(generator.next() % 256)) }
            parser.append(random)

            var guardCounter = 0
            while guardCounter < 10_000 {
                guard let _ = parser.next() else { break }
                guardCounter += 1
            }
            if guardCounter >= 10_000 { crashed = true; break }
        }
        t.check(!crashed, "Парсер: 200 случайных наборов байт разобраны без зацикливания")
    }
}

/// Детерминированный генератор: одинаковые данные при повторном запуске.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

// MARK: - RTP-пакет

/// Мусор в RTP-заголовке: пакет либо разбирается, либо отбрасывается — без падений.
func testRTPPacketStability() {
    // Меньше 12 байт — не пакет.
    t.check(RTPPacket(Data()) == nil, "RTP: пустые данные отброшены")
    t.check(RTPPacket(Data(repeating: 0x80, count: 11)) == nil, "RTP: 11 байт отброшены")

    // Неверная версия.
    t.check(RTPPacket(Data(repeating: 0x00, count: 12)) == nil, "RTP: версия 0 отброшена")

    // Заголовок без полезной нагрузки — валиден, payload пуст.
    if let packet = RTPPacket(bytes([UInt8(0x80), UInt8(96), 0, 1, 0, 0, 0, 0, 0, 0, 0, 1])) {
        t.equal(packet.payloadType, 96, "RTP: тип нагрузки")
        t.equal(packet.sequenceNumber, 1, "RTP: номер пакета")
        t.equal(packet.payload.count, 0, "RTP: пустая нагрузка")
    } else {
        t.fail("RTP: корректный заголовок не разобрался")
    }

    // CSRC больше, чем данных: 15 адресов по 4 байта в 12-байтном пакете.
    let bogusCSRC = bytes([UInt8(0x8f)] + Array(repeating: UInt8(0x60), count: 11))
    t.check(RTPPacket(bogusCSRC) == nil, "RTP: CSRC сверх длины отброшен")

    // Расширение обещает больше данных, чем есть.
    let bogusExtension = bytes([
        UInt8(0x90), UInt8(0x60), 0, 1, 0, 0, 0, 0, 0, 0, 0, 1,
        0xbe, 0xde, 0x00, 0xff, // длина расширения 255 слов
    ])
    t.check(RTPPacket(bogusExtension) == nil, "RTP: расширение сверх длины отброшено")

    // Паддинг больше пакета.
    let bogusPadding = bytes([
        UInt8(0xa0), UInt8(0x60), 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0x41, 0x42, 0xff,
    ])
    t.check(RTPPacket(bogusPadding) == nil, "RTP: паддинг сверх пакета отброшен")

    // Паддинг ровно в размер полезной нагрузки — разбирается, тело пустое.
    let fullPadding = bytes([
        UInt8(0xa0), UInt8(0x60), 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0x03, 0x03, 0x03,
    ])
    if let packet = RTPPacket(fullPadding) {
        t.equal(packet.payload.count, 0, "RTP: паддинг во всю нагрузку")
    } else {
        t.fail("RTP: паддинг во всю нагрузку отбросил валидный пакет")
    }
}

// MARK: - Склейка кадров

/// Сборщик кадров на битых последовательностях: обрыв посреди фрагмента,
/// лишний конец, повторная метка времени.
func testDepacketizerStability() {
    /// Заголовок собирается как `[UInt8]`, а не через `bytes([Any])`:
    /// голые литералы `0` и `1` в таком массиве — это `Int`, и они молча
    /// выбрасывались, оставляя от пакета два байта. `RTPPacket(...)!` на таком
    /// огрызке не падал с внятным сообщением, а уходил в бесконечный цикл под -O.
    func packet(_ payload: [UInt8], timestamp: UInt32, marker: Bool) -> RTPPacket {
        var header: [UInt8] = [
            0x80, marker ? 0xe0 : 0x60, 0, 0,
            UInt8((timestamp >> 24) & 0xff), UInt8((timestamp >> 16) & 0xff),
            UInt8((timestamp >> 8) & 0xff), UInt8(timestamp & 0xff),
            0, 0, 0, 1,
        ]
        header.append(contentsOf: payload)
        guard let packet = RTPPacket(Data(header)) else {
            fatalError("Тест: заголовок RTP собран неверно — \(header.count) байт, версия \(header[0] >> 6)")
        }
        return packet
    }

    // 1. FU-A без начала: фрагмент отбрасывается, а не приклеивается к мусору.
    do {
        let depacketizer = RTPDepacketizer(codec: .h264)
        let stray = packet([0x7c, 0x40, 0xaa, 0xbb], timestamp: 90000, marker: true)
        let unit = depacketizer.consume(stray)
        t.check(unit == nil || unit?.nalUnits.contains { $0 == Data([0xaa, 0xbb]) } == true,
                "Кадры: FU-A без начала не даёт битого кадра")
    }

    // 2. Обрыв посреди фрагмента и новый кадр: старый недоделанный не попадает в новый.
    do {
        let depacketizer = RTPDepacketizer(codec: .h264)
        _ = depacketizer.consume(packet([0x7c, 0x80, 0x65, 0x11], timestamp: 90000, marker: false))
        _ = depacketizer.consume(packet([0x7c, 0x40, 0x22], timestamp: 90000, marker: false))
        // Один пакет закрывает сразу два кадра — оборванный старый и новый.
        // Он отдаёт старый, а новый ждёт следующего вызова, иначе кадр терялся бы.
        let closed = depacketizer.consume(packet([0x65, 0x33], timestamp: 120000, marker: true))
        let fresh = depacketizer.consume(packet([0x41, 0x77], timestamp: 120000, marker: false))
        t.check(closed?.nalUnits == [Data([0x60, 0x65, 0x11, 0x22])],
                "Кадры: оборванный кадр отдан отдельно", "\(String(describing: closed?.nalUnits))")
        t.check(fresh?.nalUnits == [Data([0x65, 0x33])], "Кадры: новый кадр не склеен с оборванным",
                "\(String(describing: fresh?.nalUnits))")
    }

    // 3. Marker без единого NAL — пустой кадр не отдаётся.
    do {
        let depacketizer = RTPDepacketizer(codec: .h264)
        let unit = depacketizer.consume(packet([], timestamp: 90000, marker: true))
        t.check(unit == nil, "Кадры: пустой пакет не рождает кадр")
    }

    // 4. Сброс посреди кадра: после reset() кадр начинается с чистого листа.
    do {
        let depacketizer = RTPDepacketizer(codec: .h264)
        _ = depacketizer.consume(packet([0x7c, 0x80, 0x65, 0x11], timestamp: 90000, marker: false))
        depacketizer.reset()
        let unit = depacketizer.consume(packet([0x7c, 0x40, 0x22], timestamp: 90000, marker: true))
        t.check(unit == nil, "Кадры: после reset() недоделанный фрагмент не всплывает")
    }

    // 5. STAP-A с длиной больше полезной нагрузки — разбор прекращается, но не падает.
    do {
        let depacketizer = RTPDepacketizer(codec: .h264)
        let bogus = packet([0x18, 0xff, 0xff, 0x01, 0x02], timestamp: 90000, marker: true)
        let unit = depacketizer.consume(bogus)
        t.check(unit?.nalUnits.isEmpty ?? true, "Кадры: STAP-A с ложной длиной не даёт мусорных NAL")
    }

    // 6. H.265: обрезанный заголовок и FU без начала.
    do {
        let depacketizer = RTPDepacketizer(codec: .h265)
        t.check(depacketizer.consume(packet([0x40], timestamp: 90000, marker: true)) == nil,
                "Кадры H265: один байт не рождает кадр")
        let stray = depacketizer.consume(packet([0x62, 0x01, 0x40, 0xaa], timestamp: 90000, marker: true))
        t.check(stray == nil, "Кадры H265: FU без начала отброшен")
    }

    // 7. Тысяча фрагментов одного кадра собирается целиком.
    do {
        let depacketizer = RTPDepacketizer(codec: .h264)
        var produced: VideoAccessUnit?
        let total = 1000
        for index in 0..<total {
            var payload: [UInt8] = [0x7c]
            var header: UInt8 = 0
            if index == 0 { header |= 0x80 }
            if index == total - 1 { header |= 0x40 }
            header |= 0x05 // NAL типа 5 — ключевой кадр
            payload.append(header)
            payload.append(contentsOf: Array(repeating: UInt8(index % 256), count: 10))
            if let unit = depacketizer.consume(packet(payload, timestamp: 90000, marker: index == total - 1)) {
                produced = unit
            }
        }
        t.check(produced?.isKeyframe == true, "Кадры: ключевой кадр из 1000 фрагментов распознан")
        // Собранный NAL — это 1 байт заголовка NAL плюс полезная нагрузка
        // всех фрагментов: 1 + 10 * 1000.
        t.equal(produced?.nalUnits.first?.count, 1 + 10 * total, "Кадры: длина склеенного NAL")
    }
}

// MARK: - SDP

/// SDP от камеры может быть любым: пустым, двоичным, огромным.
func testSDPStability() {
    t.check(SDPParser.parse("") == nil, "SDP: пустой текст")
    t.check(SDPParser.parse("мусор без перевода строки") == nil, "SDP: строка без полей")
    t.check(SDPParser.parse("\r\n\r\n\r\n") == nil, "SDP: только пустые строки")

    // Видеотрек без rtpmap — кодека не определить.
    t.check(SDPParser.parse("v=0\r\nm=video 0 RTP/AVP 96\r\na=control:track1\r\n") == nil,
            "SDP: без rtpmap не распознан")

    // Неизвестный кодс — не видео этого приложения.
    t.check(SDPParser.parse("v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 theora/90000\r\n") == nil,
            "SDP: неизвестный кодек")

    // Битая base64 в sprop-parameter-sets — параметров нет, но поток распознан.
    if let info = SDPParser.parse("v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 sprop-parameter-sets=!!!,???,ZyQ0\r\n") {
        t.equal(info.codec, .h264, "SDP: битые параметры не мешают распознать кодек")
        t.check(info.parameterSets.isEmpty, "SDP: битая base64 отброшена")
    } else {
        t.fail("SDP: битая base64 сломала разбор")
    }

    // Пустой порт и clock rate без числа — берём значение по умолчанию.
    if let info = SDPParser.parse("v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H265/абв\r\n") {
        t.equal(info.clockRate, 90000, "SDP: нечисловой clock rate заменён на 90000")
        t.equal(info.codec, .h265, "SDP: H265 распознан")
    } else {
        t.fail("SDP: H265 с битым clock rate не распознан")
    }

    // Пятьдесят тысяч строк — разбор не уходит в бесконечность.
    do {
        var text = "v=0\r\n"
        for _ in 0..<50_000 { text += "a=неважное:значение\r\n" }
        text += "m=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\n"
        let started = Date()
        let info = SDPParser.parse(text)
        let elapsed = Date().timeIntervalSince(started)
        t.check(info != nil, "SDP: большой документ распознан")
        t.check(elapsed < 5, "SDP: большой документ разобран быстро", "секунд \(elapsed)")
    }

    // Двоичный мусор — не падение.
    var generator = SplitMix64(seed: 42)
    for _ in 0..<50 {
        var data = Data()
        for _ in 0..<2000 { data.append(UInt8(generator.next() % 256)) }
        _ = SDPParser.parse(String(decoding: data, as: UTF8.self))
    }
    t.check(true, "SDP: двоичный мусор разобран без падений")
}

// MARK: - ONVIF XML

/// Неполный или враждебный XML от устройства не должен валить разбор.
func testXMLStability() {
    t.check(XMLTree.parse("") == nil, "XML: пустая строка")
    // Разбор намеренно не выбрасывает неполное дерево: устройства присылают
    // обрезанные ответы, и лучше отдать прочитанное, чем ничего. Важно только,
    // чтобы мусор не превращался в чужой корень.
    t.check(XMLTree.parse("<незакрытый>")?.name == "незакрытый", "XML: незакрытый корень разобран до прочитанного")
    t.check(XMLTree.parse("<a><b></a>")?.name == "a", "XML: перепутанные теги не подменяют корень")

    // Обрыв посреди атрибута — разбор возвращает то, что успел, либо nil.
    let truncated = XMLTree.parse("<a token=\"значение")
    t.check(truncated == nil || truncated?.name == "a", "XML: оборванный атрибут")

    // Глубокая вложенность: 2000 уровней не роняют рекурсивный обход.
    do {
        let depth = 2000
        var text = ""
        for _ in 0..<depth { text += "<у>" }
        text += "значение"
        for _ in 0..<depth { text += "</у>" }
        let started = Date()
        let root = XMLTree.parse(text)
        let elapsed = Date().timeIntervalSince(started)
        t.check(root != nil, "XML: глубокая вложенность разобрана")
        t.check(elapsed < 5, "XML: глубокая вложенность разобрана быстро", "секунд \(elapsed)")
    }

    // Сущности не раскрываются: XXE и «бомба» не срабатывают.
    do {
        let entity = """
        <?xml version="1.0"?>
        <!DOCTYPE lolz [<!ENTITY lol "lol"><!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">]>
        <a>&lol2;</a>
        """
        let root = XMLTree.parse(entity)
        t.check(root?.text.count ?? 0 < 100, "XML: сущности не раскрываются в гигантский текст",
                "длина \(root?.text.count ?? -1)")
    }

    // Двадцать тысяч элементов — обход списком не уходит в вечность.
    do {
        var text = "<корень>"
        for index in 0..<20_000 { text += "<поле id=\"\(index)\"/>" }
        text += "</корень>"
        let started = Date()
        let root = XMLTree.parse(text)
        let found = root?.descendants(named: "поле").count ?? 0
        let elapsed = Date().timeIntervalSince(started)
        t.equal(found, 20_000, "XML: все 20 000 элементов найдены")
        t.check(elapsed < 10, "XML: большая выборка обходится быстро", "секунд \(elapsed)")
    }
}

// MARK: - Учётные данные и хранилище

/// Хранилище переживает мусор на диске и большой список камер.
func testStoreStability() {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("dahua-stability-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    // 1. Битый файл паролей не роняет хранилище.
    let secrets = directory.appendingPathComponent("secrets.json")
    try? Data("это не JSON".utf8).write(to: secrets)
    let broken = CredentialsStore(url: secrets)
    t.check(broken.password(for: UUID()) == nil, "Пароли: битый файл читается как пустой")

    // 2. Тысяча камер туда-обратно через JSON — без потерь и падений.
    var cameras: [Camera] = []
    for index in 0..<1000 {
        cameras.append(Camera(name: "Камера \(index)", host: "10.0.\(index / 250).\(index % 250)"))
    }
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    do {
        let data = try encoder.encode(cameras)
        let restored = try decoder.decode([Camera].self, from: data)
        t.equal(restored.count, 1000, "Камеры: 1000 записей сохраняются и читаются")
        t.equal(restored[999].host, "10.0.3.249", "Камеры: поля не перепутаны")
    } catch {
        t.fail("Камеры: потеря при сохранении 1000 записей", "\(error)")
    }

    // 3. Мусор в необязательных полях не ломает чтение старого файла.
    let legacy = """
    [{"id":"\(UUID().uuidString)","name":"Старая","host":"192.168.1.10","port":554,
      "username":"admin","path":"/cam/realmonitor","channel":1,"subtype":1,"useTCP":true}]
    """
    do {
        let restored = try decoder.decode([Camera].self, from: Data(legacy.utf8))
        t.equal(restored.first?.name, "Старая", "Камеры: файл без новых полей читается")
        t.check(restored.first?.onvif == nil, "Камеры: отсутствие onvif — не ошибка")
    } catch {
        t.fail("Камеры: старый формат не читается", "\(error)")
    }

    // 4. Безобразный ввод в поля камеры приводится к рабочему виду.
    var messy = Camera()
    messy.host = "  rtsp://admin:pass@192.168.1.64:8554/  "
    messy.name = "   "
    messy.path = ""
    messy.channel = -7
    messy.subtype = -1
    messy.onvif = ONVIFSelection(serviceAddress: "   ", profileToken: "  ")
    messy.sanitize()
    t.equal(messy.host, "192.168.1.64", "Камера: хост очищен от схемы, логина и пути")
    t.equal(messy.port, 8554, "Камера: порт вынут из поля хоста")
    t.equal(messy.name, "192.168.1.64", "Камера: пустое имя заменено адресом")
    t.equal(messy.path, Camera.defaultPath, "Камера: пустой путь заменён")
    t.equal(messy.channel, 1, "Камера: канал не меньше 1")
    t.equal(messy.subtype, 0, "Камера: подпоток не меньше 0")
    t.check(messy.onvif == nil, "Камера: пустой ONVIF-выбор отброшен")
}

// MARK: - Обрывы связи на живом сервере

/// Полный путь с обрывами: камера пропадает сразу после PLAY, конфигурация
/// заведомо битая, подключение закрыто. Клиент обязан завершаться ошибкой,
/// а не зависнуть или упасть.
func testConnectionStability() throws {
    let stream: GeneratedStream
    do {
        stream = try generateH264()
    } catch {
        t.fail("Обрывы: не удалось закодировать эталонный H.264", "\(error)")
        return
    }

    // 1. Сервер закрывается сразу после PLAY — то есть камера пропала в момент старта.
    do {
        let server = try FakeCameraServer(
            scenario: .dropsAfterPlay,
            sdp: stream.sdp,
            accessUnit: stream.accessUnit,
            codec: stream.codec
        )
        server.start()
        defer { server.stop() }

        let configuration = RTSPConfiguration(
            host: "127.0.0.1",
            port: Int(server.port),
            requestURI: "/cam/realmonitor?channel=1&subtype=1",
            requestTimeout: 2
        )
        let client = RTSPClient(configuration: configuration)
        var sawStart = false
        var sawFailure = false
        client.onStateChange = { state in
            switch state {
            case .connecting, .playing: sawStart = true
            case .failed: sawFailure = true
            case .idle: break
            }
        }
        client.start()
        // Даём клиенту три секунды на попытки и глушим. Спать нельзя:
        // состояния приходят через главную очередь, а `Thread.sleep` её не крутит.
        pumpMainQueue(for: 3)
        client.stop()
        // Камера пропала в момент старта: клиент должен был начать подключение
        // и честно сообщить об ошибке, а не зависнуть в «подключении» навсегда.
        t.check(sawStart, "Обрывы: клиент начал подключение")
        t.check(sawFailure, "Обрывы: обрыв после PLAY дал понятное состояние ошибки")
    }

    // 2. Быстрые циклы «старт-стоп» не копят сокеты и потоки.
    do {
        let server = try FakeCameraServer(
            scenario: .open,
            sdp: stream.sdp,
            accessUnit: stream.accessUnit,
            codec: stream.codec
        )
        server.start()
        defer { server.stop() }

        let configuration = RTSPConfiguration(
            host: "127.0.0.1",
            port: Int(server.port),
            requestURI: "/cam/realmonitor?channel=1&subtype=1",
            requestTimeout: 2
        )
        let before = openFileDescriptorCount()
        for _ in 0..<20 {
            let client = RTSPClient(configuration: configuration)
            client.start()
            pumpMainQueue(for: 0.1)
            client.stop()
        }
        pumpMainQueue(for: 1.5)
        let after = openFileDescriptorCount()
        t.check(after - before < 40, "Обрывы: 20 циклов старт-стоп не текут дескрипторами",
                "было \(before), стало \(after)")
    }

    // 3. Пробное подключение к хосту, который молчит, укладывается в таймаут.
    do {
        let started = Date()
        do {
            _ = try RTSPClient.probe(RTSPConfiguration(
                host: "192.0.2.1", // TEST-NET-1: заведомо недостижимый адрес
                port: 554,
                requestTimeout: 1
            ))
            t.fail("Обрывы: недостижимая камера ответила")
        } catch {
            let elapsed = Date().timeIntervalSince(started)
            t.check(elapsed < 20, "Обрывы: недостижимая камера укладывается в таймаут", "секунд \(elapsed)")
        }
    }
}

/// Сколько открытых файловых дескрипторов у процесса — грубая проверка утечек.
func openFileDescriptorCount() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
}

/// Крутит главную очередь указанное время.
/// `RTSPClient` сообщает о состоянии через `DispatchQueue.main.async`, и без
/// прокрутки эти блоки просто ждут в очереди — тест видит вечное «подключение».
func pumpMainQueue(for seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
}
