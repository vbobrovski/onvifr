import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

// Сквозной тест против локального RTSP-сервера, который ведёт себя как Dahua:
// требует Digest, отдаёт SDP, принимает SETUP/PLAY и шлёт RTP с настоящим H.264,
// закодированным VideoToolbox. Проверяет весь путь: рукопожатие → метки времени →
// depacketization → CMSampleBuffer → декодирование VTDecompressionSession.

// MARK: - Мини-сервер

final class FakeCameraServer {
    enum Scenario {
        /// Требует Digest-аутентификацию.
        case digest
        /// Отвечает 401 без заголовка WWW-Authenticate.
        case unauthorizedWithoutChallenge
        /// Отвечает 404 на DESCRIBE.
        case notFound
        /// Аутентификация не требуется.
        case open
        /// Первый DESCRIBE получает 503 «все сеансы заняты», дальше всё как в `.open`.
        case busyOnce
        /// Камера пропадает сразу после PLAY: ответ на PLAY уходит, и сокет закрывается.
        case dropsAfterPlay
    }

    let port: UInt16
    let scenario: Scenario
    /// Ведёт себя как камера Uniview: принимает только абсолютный URI в строке
    /// запроса, а на относительный молча закрывает соединение.
    let requiresAbsoluteURI: Bool
    let sdp: String
    let accessUnit: VideoAccessUnit
    let codec: VideoCodec

    private let listenFD: Int32
    private let queue = DispatchQueue(label: "fake-rtsp")
    private let stopped = NSLock()
    private var isStopped = false
    private var hasStarted = false
    /// Сигнал о том, что поток приёма завершился.
    private let loopDone = DispatchSemaphore(value: 0)
    /// Сколько ещё DESCRIBE отбить кодом 503 (сценарий `.busyOnce`).
    private var busyRepliesLeft = 1

    /// Записанные запросы — для проверки, что клиент их действительно сделал.
    private(set) var requests: [String] = []
    private let requestLock = NSLock()

    init(
        port: UInt16 = 0,
        scenario: Scenario,
        requiresAbsoluteURI: Bool = false,
        sdp: String,
        accessUnit: VideoAccessUnit,
        codec: VideoCodec
    ) throws {
        self.scenario = scenario
        self.requiresAbsoluteURI = requiresAbsoluteURI
        self.sdp = sdp
        self.accessUnit = accessUnit
        self.codec = codec

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "fake", code: 1) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian // 127.0.0.1
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(fd, 4)
        // Неблокирующий слушающий сокет: `accept` вызывается только когда `poll`
        // сказал, что подключение есть, и потому никогда не виснет. Иначе `close`
        // в `stop()` на macOS ждёт поток, застрявший в `accept`, и тест виснет.
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)

        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }

        self.port = UInt16(bigEndian: bound.sin_port)
        self.listenFD = fd
    }

    func start() {
        requestLock.lock()
        hasStarted = true
        requestLock.unlock()
        queue.async { [weak self] in
            self?.acceptLoop()
            self?.loopDone.signal()
        }
    }

    func stop() {
        requestLock.lock()
        isStopped = true
        let started = hasStarted
        requestLock.unlock()
        // Ждём выхода из цикла приёма ДО закрытия дескриптора: иначе его номер
        // успевает достаться новому сокету, а старый поток продолжает слать
        // в чужой дескриптор — это и есть источник SIGPIPE.
        if started {
            _ = loopDone.wait(timeout: .now() + 5)
        }
        Darwin.close(listenFD)
    }

    private var stoppedFlag: Bool {
        requestLock.lock()
        defer { requestLock.unlock() }
        return isStopped
    }

    private func record(_ request: String) {
        requestLock.lock()
        requests.append(request)
        requestLock.unlock()
    }

    var recordedRequests: [String] {
        requestLock.lock()
        defer { requestLock.unlock() }
        return requests
    }

    private func acceptLoop() {
        while !stoppedFlag {
            var descriptor = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 200)
            if ready <= 0 { continue }
            // Дескриптор закрыт извне — выходим, не трогая номер.
            if descriptor.revents & Int16(POLLNVAL) != 0 || descriptor.revents & Int16(POLLERR) != 0 { return }
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                // Неблокирующий сокет мог успеть отдать EAGAIN — просто ждём дальше.
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                if errno == EINTR { continue }
                return
            }
            // На macOS принятый сокет наследует O_NONBLOCK от слушающего:
            // чтение вернуло бы пустоту вместо ожидания запроса.
            _ = fcntl(client, F_SETFL, 0)
            // Тест закрывает соединение в самый неудобный момент. Без этого
            // флага `reply` в такой сокет поднимает SIGPIPE и валит весь прогон.
            var noSignalPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignalPipe, socklen_t(MemoryLayout<Int32>.size))
            guard handleSession(client) else {
                Darwin.close(client)
                return
            }
            Darwin.close(client)
        }
    }

    /// Возвращает `false`, если сервер остановлен.
    private func handleSession(_ client: Int32) -> Bool {
        var buffer = Data()
        var digestNonce: String?

        func readRequest() -> String? {
            while true {
                if let range = buffer.range(of: Data([0x0d, 0x0a, 0x0d, 0x0a])) {
                    let head = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                    var contentLength = 0
                    for line in head.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            contentLength = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                    let total = buffer.distance(from: buffer.startIndex, to: range.upperBound) + contentLength
                    if buffer.count >= total {
                        buffer.removeFirst(total)
                        return head
                    }
                }
                var chunk = [UInt8](repeating: 0, count: 4096)
                let received = recv(client, &chunk, chunk.count, 0)
                if received <= 0 { return nil }
                buffer.append(contentsOf: chunk[0..<received])
            }
        }

        func reply(_ text: String) {
            // Текст уже содержит завершающие CRLF (rtsp() их добавляет).
            // Дописывать ещё один нельзя: при ответе с телом лишние байты
            // остаются в буфере и приклеиваются к началу следующего ответа.
            _ = text.withCString { send(client, $0, strlen($0), 0) }
        }

        /// Склеивает заголовки RTSP с CRLF — так надёжнее, чем литерал с экранированием.
        func rtsp(_ lines: [String]) -> String {
            lines.joined(separator: "\r\n") + "\r\n\r\n"
        }

        while true {
            guard let head = readRequest() else { return true }
            record(head)

            let method = head.split(separator: " ").first.map(String.init) ?? ""
            let requestURI = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            // Uniview: не абсолютный URI — закрыть соединение без ответа.
            if requiresAbsoluteURI && !requestURI.lowercased().hasPrefix("rtsp://") {
                return true
            }
            let cseqLine = head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("cseq:") } ?? "CSeq: 0"
            let cseq = cseqLine.dropFirst(5).trimmingCharacters(in: .whitespaces)
            let hasAuth = head.lowercased().contains("authorization: digest")

            switch scenario {
            case .notFound:
                reply("RTSP/1.0 404 Not Found\r\nCSeq: \(cseq)\r\n\r\n")
                continue

            case .busyOnce:
                if busyRepliesLeft > 0 {
                    busyRepliesLeft -= 1
                    reply(rtsp([
                        "RTSP/1.0 503 Service Unavailable",
                        "CSeq: \(cseq)",
                    ]))
                    continue
                }
                break

            case .unauthorizedWithoutChallenge:
                reply("RTSP/1.0 401 Unauthorized\r\nCSeq: \(cseq)\r\n\r\n")
                continue

            case .open:
                break

            case .dropsAfterPlay:
                break

            case .digest:
                if digestNonce == nil {
                    digestNonce = "abc123nonce"
                }
                if !hasAuth {
                    reply(rtsp([
                        "RTSP/1.0 401 Unauthorized",
                        "CSeq: \(cseq)",
                        "WWW-Authenticate: Digest realm=\"IP Camera\", nonce=\"\(digestNonce!)\", qop=\"auth\"",
                    ]))
                    continue
                }
            }

            switch method {
            case "DESCRIBE":
                let body = sdp
                reply(rtsp([
                    "RTSP/1.0 200 OK",
                    "CSeq: \(cseq)",
                    "Content-Type: application/sdp",
                    "Content-Base: rtsp://127.0.0.1:\(port)/cam/realmonitor?channel=1&subtype=1/",
                    "Content-Length: \(body.utf8.count)",
                ]) + body)

            case "SETUP":
                reply(rtsp([
                    "RTSP/1.0 200 OK",
                    "CSeq: \(cseq)",
                    "Session: 12345678;timeout=60",
                    "Transport: RTP/AVP/TCP;unicast;interleaved=0-1",
                ]))

            case "PLAY":
                reply(rtsp([
                    "RTSP/1.0 200 OK",
                    "CSeq: \(cseq)",
                    "Session: 12345678",
                ]))
                if scenario == .dropsAfterPlay {
                    // Камера пропала сразу после старта: ответ ушёл, соединение закрыто.
                    return true
                }
                sendAccessUnits(client)
                // Сеанс остаётся открытым до TEARDOWN или закрытия сокета клиентом —
                // так же ведёт себя настоящая камера.

            case "TEARDOWN", "OPTIONS":
                reply(rtsp([
                    "RTSP/1.0 200 OK",
                    "CSeq: \(cseq)",
                    "Session: 12345678",
                ]))

            default:
                reply(rtsp(["RTSP/1.0 200 OK", "CSeq: \(cseq)"]))
            }
        }
    }

    /// Отправляет кадр: каждый NAL — отдельный RTP-пакет с общим таймстампом,
    /// маркер стоит только на последнем. Так же ведёт себя Dahua.
    private func sendAccessUnits(_ client: Int32) {
        var sequence: UInt16 = 0
        for index in 0..<10 {
            let timestamp = UInt32(90000 + index * 3000)
            for (position, nal) in accessUnit.nalUnits.enumerated() {
                let isLast = position == accessUnit.nalUnits.count - 1
                // version 2, marker + PT 96 на последнем NAL
                var packet = Data([
                    0x80, isLast ? 0xE0 : 0x60,
                    UInt8((sequence >> 8) & 0xff), UInt8(sequence & 0xff),
                ])
                sequence &+= 1
                packet.append(contentsOf: [
                    UInt8((timestamp >> 24) & 0xff), UInt8((timestamp >> 16) & 0xff),
                    UInt8((timestamp >> 8) & 0xff), UInt8(timestamp & 0xff),
                    0, 0, 0, 1,
                ])
                packet.append(nal)

                var frame = Data([0x24, 0x00, UInt8((packet.count >> 8) & 0xff), UInt8(packet.count & 0xff)])
                frame.append(packet)
                _ = frame.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
            }
            usleep(20_000)
        }
    }
}

// MARK: - Генерация настоящего H.264 через VideoToolbox

struct GeneratedStream {
    let codec: VideoCodec
    let parameterSets: [Data]
    let sdp: String
    let accessUnit: VideoAccessUnit
}

func generateH264(width: Int32 = 320, height: Int32 = 240) throws -> GeneratedStream {
    final class Collect: NSObject {
        var samples: [(data: [UInt8], parameters: [Data], keyframe: Bool)] = []
    }
    let collector = Collect()
    let collectPointer = Unmanaged.passUnretained(collector).toOpaque()

    let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
        guard status == noErr, let sampleBuffer, let refcon else { return }
        let collector = Unmanaged<Collect>.fromOpaque(refcon).takeUnretainedValue()
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var parameters: [Data] = []

        // Параметры потока (SPS/PPS) у энкодера VideoToolbox не попадают в AVCC-данные
        // сэмпла — они живут в описании формата. Достаём их оттуда.
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            ) == noErr {
                for index in 0..<count {
                    var pointer: UnsafePointer<UInt8>?
                    var size = 0
                    let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    )
                    if status == noErr, let pointer, size > 0 {
                        parameters.append(Data(bytes: pointer, count: size))
                    }
                }
            }
        }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
        guard let pointer, length > 0 else { return }
        let bytes: [UInt8] = pointer.withMemoryRebound(to: UInt8.self, capacity: length) {
            [UInt8](UnsafeBufferPointer(start: $0, count: length))
        }

        // Запасной путь: если в описании формата параметров не оказалось, ищем их в AVCC-данных.
        if parameters.isEmpty {
            var offset = 0
            while offset + 4 <= bytes.count {
                let size = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
                    | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                offset += 4
                guard size > 0, offset + size <= bytes.count else { break }
                let nal = Data(bytes[offset..<(offset + size)])
                let type = (nal.first ?? 0) & 0x1f
                if type == 7 || type == 8 {
                    parameters.append(nal)
                }
                offset += size
            }
        }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        var keyframe = true
        if let attachments, CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
            keyframe = !CFDictionaryContainsKey(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
        }

        collector.samples.append((bytes, parameters, keyframe))
    }

    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: width,
        height: height,
        codecType: kCMVideoCodecType_H264,
        encoderSpecification: nil,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: callback,
        refcon: collectPointer,
        compressionSessionOut: &session
    )
    guard status == noErr, let session else {
        throw NSError(domain: "vt", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "не создалась сессия кодирования"])
    }

    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1 as CFNumber)

    for index in 0..<5 {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, Int(width), Int(height),
            kCVPixelFormatType_32BGRA, nil, &pixelBuffer
        )
        guard let pixelBuffer else { continue }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<Int(height) {
                for x in 0..<Int(width) {
                    let offset = y * bytesPerRow + x * 4
                    bytes[offset] = UInt8((x + index * 20) & 0xff)
                    bytes[offset + 1] = UInt8(y & 0xff)
                    bytes[offset + 2] = 128
                    bytes[offset + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var flags: VTEncodeInfoFlags = []
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 30),
            duration: CMTime(value: 1, timescale: 30),
            frameProperties: nil,
            sourceFrameRefcon: nil,
            infoFlagsOut: &flags
        )
    }
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    VTCompressionSessionInvalidate(session)

    guard let keyframe = collector.samples.first(where: { $0.keyframe }), !keyframe.parameters.isEmpty else {
        throw NSError(domain: "vt", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "не удалось закодировать ключевой кадр"])
    }

    // Разбираем AVCC-поток на NAL-юниты.
    var nals: [Data] = []
    var offset = 0
    while offset + 4 <= keyframe.data.count {
        let size = Int(keyframe.data[offset]) << 24 | Int(keyframe.data[offset + 1]) << 16
            | Int(keyframe.data[offset + 2]) << 8 | Int(keyframe.data[offset + 3])
        offset += 4
        guard size > 0, offset + size <= keyframe.data.count else { break }
        nals.append(Data(keyframe.data[offset..<(offset + size)]))
        offset += size
    }

    let sps = keyframe.parameters.first { ($0.first ?? 0) & 0x1f == 7 }
    let pps = keyframe.parameters.first { ($0.first ?? 0) & 0x1f == 8 }
    guard let sps, let pps else {
        throw NSError(domain: "vt", code: 2, userInfo: [NSLocalizedDescriptionKey: "нет SPS/PPS"])
    }

    let sprop = sps.base64EncodedString() + "," + pps.base64EncodedString()
    let sdp = """
    v=0
    o=- 1463143624 1463143624 IN IP4 127.0.0.1
    s=Media Server
    c=IN IP4 127.0.0.1
    t=0 0
    a=control:*
    m=video 0 RTP/AVP 96
    a=rtpmap:96 H264/90000
    a=fmtp:96 packetization-mode=1;profile-level-id=42e01f;sprop-parameter-sets=\(sprop)
    a=control:trackID=0
    """

    let unit = VideoAccessUnit(
        nalUnits: [sps, pps] + nals.filter { (($0.first ?? 0) & 0x1f) == 5 },
        isKeyframe: true,
        timestamp: 90000
    )
    return GeneratedStream(codec: .h264, parameterSets: [sps, pps], sdp: sdp, accessUnit: unit)
}
