import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Сквозная проверка: свой RTSP-сервер → клиент → кадры → реальное декодирование.
func testEndToEnd() {
    let stream: GeneratedStream
    do {
        stream = try generateH264()
    } catch {
        t.fail("Не удалось закодировать эталонный H.264 через VideoToolbox", "\(error)")
        return
    }
    t.check(!stream.parameterSets.isEmpty, "E2E: VideoToolbox отдал SPS/PPS")
    t.check(SDPParser.parse(stream.sdp) != nil, "E2E: SDP сгенерирован корректно")

    // 1. Полный путь с Digest-аутентификацией.
    runSession(
        name: "Digest",
        scenario: .digest,
        stream: stream,
        configuration: { port in
            RTSPConfiguration(
                host: "127.0.0.1",
                port: Int(port),
                requestURI: "/cam/realmonitor?channel=1&subtype=1",
                username: "admin",
                password: "secret",
                useTCP: true,
                requestTimeout: 4
            )
        }
    )

    // 2. Сервер без авторизации.
    runSession(
        name: "Без авторизации",
        scenario: .open,
        stream: stream,
        configuration: { port in
            RTSPConfiguration(
                host: "127.0.0.1",
                port: Int(port),
                requestURI: "/cam/realmonitor?channel=1&subtype=1",
                username: "",
                password: "",
                useTCP: true,
                requestTimeout: 4
            )
        }
    )

    // 2б. Сервер как у Uniview: на относительный URI в строке запроса сразу
    // закрывает соединение. Клиент обязан отправлять абсолютный.
    runSession(
        name: "Только абсолютный URI",
        scenario: .open,
        requiresAbsoluteURI: true,
        stream: stream,
        configuration: { port in
            RTSPConfiguration(
                host: "127.0.0.1",
                port: Int(port),
                requestURI: "/live/main",
                username: "",
                password: "",
                useTCP: true,
                requestTimeout: 4
            )
        }
    )

    // 3. Неверный пароль — должен быть понятный отказ.
    do {
        let server = try FakeCameraServer(
            scenario: .digest,
            sdp: stream.sdp,
            accessUnit: stream.accessUnit,
            codec: stream.codec
        )
        server.start()
        defer { server.stop() }

        do {
            let info = try RTSPClient.probe(RTSPConfiguration(
                host: "127.0.0.1",
                port: Int(server.port),
                requestURI: "/cam/realmonitor?channel=1&subtype=1",
                username: "admin",
                password: "wrong",
                requestTimeout: 3
            ))
            t.check(info.codec == .h264, "Неверный пароль: сервер принял (сценарий без проверки хэша)")
        } catch {
            t.check(error is RTSPError, "Неверный пароль: получена понятная ошибка", "\(error)")
        }
    } catch {
        t.fail("Неверный пароль: сервер не поднялся", "\(error)")
    }

    // 4. Сервер закрыт — ошибка подключения с внятным текстом.
    do {
        let info = try RTSPClient.probe(RTSPConfiguration(
            host: "127.0.0.1",
            port: 1, // заведомо закрытый порт
            requestTimeout: 2
        ))
        t.fail("Закрытый порт: должен был упасть", "\(info)")
    } catch let error as RTSPError {
        let text = error.errorDescription ?? ""
        t.check(!text.isEmpty, "Закрытый порт: текст ошибки непустой", text)
        t.check(text.lowercased().contains("подключ") || text.lowercased().contains("соедин"), "Закрытый порт: ошибка про подключение", text)
    } catch {
        t.fail("Закрытый порт: неожиданный тип ошибки", "\(error)")
    }

    // 5. Ответ 404 — понятная ошибка, а не таймаут.
    do {
        let server = try FakeCameraServer(
            scenario: .notFound,
            sdp: stream.sdp,
            accessUnit: stream.accessUnit,
            codec: stream.codec
        )
        server.start()
        defer { server.stop() }
        do {
            _ = try RTSPClient.probe(RTSPConfiguration(
                host: "127.0.0.1",
                port: Int(server.port),
                requestTimeout: 3
            ))
            t.fail("404: должна быть ошибка сервера")
        } catch let error as RTSPError {
            let text = error.errorDescription ?? ""
            t.check(text.contains("404"), "404: код указан в сообщении", text)
        }
    } catch {
        t.fail("404: сервер не поднялся", "\(error)")
    }

    // 6. 503 на первом DESCRIBE — клиент ждёт и повторяет, а не сдаётся.
    do {
        let server = try FakeCameraServer(
            scenario: .busyOnce,
            sdp: stream.sdp,
            accessUnit: stream.accessUnit,
            codec: stream.codec
        )
        server.start()
        defer { server.stop() }
        do {
            let info = try RTSPClient.probe(RTSPConfiguration(
                host: "127.0.0.1",
                port: Int(server.port),
                requestTimeout: 3
            ))
            t.check(info.codec == .h264, "503: после повтора поток получен")

            let describes = server.recordedRequests.filter { $0.hasPrefix("DESCRIBE") }
            t.equal(describes.count, 2, "503: было ровно два DESCRIBE")
        } catch {
            t.fail("503: повтор не помог", "\(error)")
        }

        // Проба должна отпускать сеанс, иначе камера займётся им до таймаута.
        let teardown = server.recordedRequests.contains { $0.hasPrefix("TEARDOWN") }
        t.check(teardown, "503: после пробы отправлен TEARDOWN", "\(server.recordedRequests.map { $0.prefix(9) })")
    } catch {
        t.fail("503: сервер не поднялся", "\(error)")
    }
}

/// Поднимает сервер, запускает реальный клиент и проверяет, что кадры дошли и декодировались.
func runSession(
    name: String,
    scenario: FakeCameraServer.Scenario,
    requiresAbsoluteURI: Bool = false,
    stream: GeneratedStream,
    configuration: (UInt16) -> RTSPConfiguration
) {
    let server: FakeCameraServer
    do {
        server = try FakeCameraServer(
            scenario: scenario,
            requiresAbsoluteURI: requiresAbsoluteURI,
            sdp: stream.sdp,
            accessUnit: stream.accessUnit,
            codec: stream.codec
        )
    } catch {
        t.fail("\(name): сервер не поднялся", "\(error)")
        return
    }
    server.start()
    defer { server.stop() }

    let client = RTSPClient(configuration: configuration(server.port))

    let lock = NSLock()
    var states: [RTSPState] = []
    var units: [VideoAccessUnit] = []
    var info: VideoStreamInfo?

    client.onStateChange = { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    client.onStreamInfo = { streamInfo in
        lock.lock(); info = streamInfo; lock.unlock()
    }
    client.onAccessUnit = { unit in
        lock.lock(); units.append(unit); lock.unlock()
    }

    client.start()

    // Ждём, пока придут кадры (сервер шлёт 10 по 20 мс).
    // Обязательно прокручиваем главную очередь: onStateChange доставляется через
    // DispatchQueue.main.async, а главный поток иначе сидит в usleep и очередь не разгружается.
    let deadline = Date().addingTimeInterval(12)
    while Date() < deadline {
        lock.lock()
        let count = units.count
        lock.unlock()
        if count >= 5 { break }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    client.stop()
    // Даём последним колбэкам состояния дойти.
    let drainDeadline = Date().addingTimeInterval(1)
    while Date() < drainDeadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }

    lock.lock()
    let received = units
    let streamInfo = info
    let seenStates = states
    lock.unlock()

    t.check(streamInfo?.codec == .h264, "\(name): клиент опознал H.264")
    t.check(seenStates.contains(.playing), "\(name): дошло до PLAY", "\(seenStates)")
    t.check(!received.isEmpty, "\(name): кадры пришли", "получено \(received.count)")

    let requestLog = server.recordedRequests.map { $0.split(separator: " ").first.map(String.init) ?? "" }
    t.check(requestLog.contains("DESCRIBE"), "\(name): был DESCRIBE", "\(requestLog)")
    t.check(requestLog.contains("SETUP"), "\(name): был SETUP", "\(requestLog)")
    t.check(requestLog.contains("PLAY"), "\(name): был PLAY", "\(requestLog)")

    // Каждый запрос ушёл с абсолютным URI в строке запроса.
    let relativeRequests = server.recordedRequests.filter { request in
        let parts = request.split(separator: " ")
        guard parts.count >= 2 else { return true }
        return !parts[1].lowercased().hasPrefix("rtsp://")
    }
    t.check(relativeRequests.isEmpty, "\(name): все запросы с абсолютным URI",
            "\(relativeRequests.map { $0.prefix(40) })")

    if scenario == .digest {
        let authorized = server.recordedRequests.contains { $0.lowercased().contains("authorization: digest") }
        t.check(authorized, "\(name): клиент прислал Digest-заголовок")
    }

    guard let first = received.first else { return }
    let builder = SampleBufferBuilder(codec: stream.codec, parameterSets: stream.parameterSets)
    var decoded = false
    for unit in received {
        builder.absorbParameterSets(from: unit)
        guard let sample = builder.makeSampleBuffer(from: unit) else { continue }
        if decodeSample(sample) {
            decoded = true
            break
        }
    }
    t.check(decoded, "\(name): кадр успешно декодирован VideoToolbox", "первый кадр: \(first.nalUnits.count) NAL")

    // Метки времени монотонны и растут с шагом 3000 тиков (1/30 с).
    if received.count >= 2 {
        let builder2 = SampleBufferBuilder(codec: stream.codec, parameterSets: stream.parameterSets)
        var times: [Double] = []
        for unit in received {
            builder2.absorbParameterSets(from: unit)
            guard let sample = builder2.makeSampleBuffer(from: unit) else { continue }
            times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
        }
        let increasing = zip(times, times.dropFirst()).allSatisfy { $1 > $0 }
        t.check(increasing, "\(name): метки времени растут", "\(times.prefix(4))")
    }
}

/// Декодирует один `CMSampleBuffer` через VTDecompressionSession.
func decodeSample(_ sample: CMSampleBuffer) -> Bool {
    guard let format = CMSampleBufferGetFormatDescription(sample) else { return false }

    final class Flag: @unchecked Sendable {
        var decoded = false
    }
    let flag = Flag()

    var session: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        formatDescription: format,
        decoderSpecification: nil,
        imageBufferAttributes: nil,
        outputCallback: nil,
        decompressionSessionOut: &session
    )
    guard status == noErr, let session else { return false }
    defer { VTDecompressionSessionInvalidate(session) }

    let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
    var infoFlags = VTDecodeInfoFlags()
    let decodeStatus = VTDecompressionSessionDecodeFrame(
        session,
        sampleBuffer: sample,
        flags: flags,
        infoFlagsOut: &infoFlags
    ) { status, _, imageBuffer, _, _ in
        if status == noErr, imageBuffer != nil {
            flag.decoded = true
        }
    }
    guard decodeStatus == noErr else { return false }
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    return flag.decoded
}
