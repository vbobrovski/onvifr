import Foundation

public enum RTSPState: Equatable {
    case idle
    case connecting
    case playing
    case failed(String)
}

public struct RTSPConfiguration {
    public var host: String
    public var port: Int
    public var requestURI: String
    public var username: String
    public var password: String
    public var useTCP: Bool
    /// Сколько ждать установления соединения и каждого ответа на запрос.
    public var requestTimeout: TimeInterval

    public init(
        host: String,
        port: Int = 554,
        requestURI: String = "/cam/realmonitor?channel=1&subtype=1",
        username: String = "admin",
        password: String = "",
        useTCP: Bool = true,
        requestTimeout: TimeInterval = 10
    ) {
        self.host = host
        self.port = port
        self.requestURI = requestURI
        self.username = username
        self.password = password
        self.useTCP = useTCP
        self.requestTimeout = requestTimeout
    }

    /// URI запроса в том виде, в каком его ждёт камера: `rtsp://хост:порт/путь`.
    ///
    /// RFC 2326 требует абсолютный URI в строке запроса, и часть камер (Uniview)
    /// на относительный просто рвёт соединение, не отвечая. Dahua принимает оба
    /// вида, поэтому шлём абсолютный всегда.
    public var absoluteRequestURI: String {
        if requestURI.lowercased().hasPrefix("rtsp://") {
            return requestURI
        }
        let path = requestURI.hasPrefix("/") ? requestURI : "/" + requestURI
        return "rtsp://\(host):\(port)\(path)"
    }
}

/// RTSP-клиент для Dahua: DESCRIBE → SETUP → PLAY, RTP по TCP (interleaved).
///
/// Вся работа идёт на одной последовательной очереди: рукопожатие проходит целиком
/// до начала чтения потока, поэтому ответы всегда приходят по порядку, а RTP-пакеты
/// разбираются в том же порядке, в котором пришли.
///
/// Каждый запуск получает свой токен. `stop()` аннулирует токен, и цикл чтения
/// завершается сам — даже если сразу же вызван новый `start()`.
public final class RTSPClient {
    public var onStateChange: ((RTSPState) -> Void)?
    public var onStreamInfo: ((VideoStreamInfo) -> Void)?
    public var onAccessUnit: ((VideoAccessUnit) -> Void)?
    public var onTransportChange: ((Bool) -> Void)?
    public var onLog: ((String) -> Void)?

    private let configuration: RTSPConfiguration
    private let queue = DispatchQueue(label: "ru.dahuaviewer.rtsp", qos: .userInitiated)

    private var socket = SocketConnection()
    private var parser = RTSPStreamParser()
    private var depacketizer: RTPDepacketizer?

    private var cseq = 100
    private var sessionID: String?
    private var auth: DigestAuth?
    private var challenge: DigestChallenge?

    private let stateLock = NSLock()
    private var activeToken: UUID?

    private let keepAliveInterval: TimeInterval = 15

    public init(configuration: RTSPConfiguration) {
        self.configuration = configuration
    }

    deinit {
        stateLock.lock()
        activeToken = nil
        stateLock.unlock()
        socket.close()
    }

    // MARK: - Управление

    public func start() {
        stateLock.lock()
        guard activeToken == nil else {
            stateLock.unlock()
            return
        }
        let token = UUID()
        activeToken = token
        stateLock.unlock()

        queue.async { [weak self] in
            self?.run(token)
        }
    }

    public func stop() {
        stateLock.lock()
        activeToken = nil
        stateLock.unlock()

        // close() идёт через ту же очередь: он не может обогнать текущий readLoop,
        // и цикл заметит закрытый сокет не позже чем через секунду.
        queue.async { [weak self] in
            self?.socket.close()
            self?.depacketizer?.reset()
        }
    }

    /// Пробное подключение без запуска воспроизведения: только рукопожатие.
    public static func probe(_ configuration: RTSPConfiguration) throws -> VideoStreamInfo {
        let client = RTSPClient(configuration: configuration)
        var outcome: Result<VideoStreamInfo, Error>?
        let semaphore = DispatchSemaphore(value: 0)

        client.queue.async {
            do {
                try client.openConnection()
                outcome = .success(try client.handshake())
            } catch {
                outcome = .failure(error)
            }
            // Сеанс нужно отпустить явно: если просто закрыть сокет, камера
            // держит его до таймаута, и на следующее подключение отвечает 503.
            client.sendTeardownBestEffort()
            client.socket.close()
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + configuration.requestTimeout * 4 + 8)
        guard let outcome else {
            throw RTSPError.timeout("камера не ответила")
        }
        return try outcome.get()
    }

    private func isActive(_ token: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeToken == token
    }

    // MARK: - Основной цикл

    private func run(_ token: UUID) {
        while isActive(token) {
            do {
                emitState(.connecting, token: token)
                try openConnection()
                _ = try handshake()
                guard isActive(token) else { break }
                emitState(.playing, token: token)
                try readLoop(token)
                throw RTSPError.connectionClosed
            } catch {
                guard isActive(token) else { break }
                emitState(.failed(describe(error)), token: token)
                // Рукопожатие могло дойти до SETUP: закрытого сокета мало,
                // сеанс на камере останется занятым до таймаута.
                sendTeardownBestEffort()
                sleepBriefly(seconds: 2, token: token)
            }
        }
        socket.close()
    }

    private func sleepBriefly(seconds: TimeInterval, token: UUID) {
        // Короткими отрезками, чтобы остановка реагировала быстро.
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline && isActive(token) {
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func openConnection() throws {
        log("Подключение к \(configuration.host):\(configuration.port)")
        try socket.connect(host: configuration.host, port: configuration.port, timeout: configuration.requestTimeout)
        parser = RTSPStreamParser()
        cseq = 100
        sessionID = nil
        auth = nil
        challenge = nil
    }

    // MARK: - Рукопожатие

    private func handshake() throws -> VideoStreamInfo {
        let info = try describe()
        try setup(info)
        try play()
        return info
    }

    private func describe() throws -> VideoStreamInfo {
        let uri = configuration.absoluteRequestURI
        let accept: [(String, String)] = [("Accept", "application/sdp")]

        var response = try send(request: "DESCRIBE", uri: uri, headers: accept)
        var attempts = 0
        while response.statusCode == 401 && attempts < 2 {
            // nonce мог протухнуть между запросами — пересчитываем.
            try handleChallenge(response)
            response = try send(request: "DESCRIBE", uri: uri, headers: accept)
            attempts += 1
        }

        // 503 — «все сеансы заняты». Камера отпускает прошлый сеанс не мгновенно:
        // например, сразу после «Проверить» в настройках. Пауза и повтор обычно решают.
        var busyAttempts = 0
        while response.statusCode == 503 && busyAttempts < 2 {
            Thread.sleep(forTimeInterval: 1)
            response = try send(request: "DESCRIBE", uri: uri, headers: accept)
            busyAttempts += 1
        }

        try ensureSuccess(response, expected: 200, action: "DESCRIBE")

        guard let info = SDPParser.parse(response.bodyText) else {
            throw RTSPError.unsupported("в SDP нет видеотрека H.264/H.265")
        }
        log("Поток: \(info.codec.rawValue), PT \(info.payloadType)")
        depacketizer = RTPDepacketizer(codec: info.codec)
        emitStreamInfo(info)
        return info
    }

    private func setup(_ info: VideoStreamInfo) throws {
        let uri = absoluteURI(for: info.controlURI ?? "trackID=0")
        let transport = configuration.useTCP
            ? "RTP/AVP/TCP;unicast;interleaved=0-1"
            : "RTP/AVP;unicast;client_port=5000-5001"
        let headers: [(String, String)] = [("Transport", transport)]

        var response = try send(request: "SETUP", uri: uri, headers: headers)
        if response.statusCode == 401 {
            try handleChallenge(response)
            response = try send(request: "SETUP", uri: uri, headers: headers)
        }
        try ensureSuccess(response, expected: 200, action: "SETUP")

        sessionID = response.header("session")?
            .split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces) }

        let negotiated = response.header("transport") ?? ""
        emitTransportChange(negotiated.lowercased().contains("tcp"))
        log("Транспорт: \(negotiated)")
    }

    private func play() throws {
        var headers: [(String, String)] = [("Range", "npt=0.000-")]
        if let sessionID {
            headers.append(("Session", sessionID))
        }

        var response = try send(request: "PLAY", uri: configuration.absoluteRequestURI, headers: headers)
        if response.statusCode == 401 {
            try handleChallenge(response)
            response = try send(request: "PLAY", uri: configuration.absoluteRequestURI, headers: headers)
        }
        try ensureSuccess(response, expected: 200, action: "PLAY")
        log("Воспроизведение запущено")
    }

    // MARK: - Чтение потока

    private func readLoop(_ token: UUID) throws {
        var lastKeepAlive = Date()

        while isActive(token) {
            switch socket.read() {
            case .data(let chunk):
                parser.append(chunk)
                drainParser()

            case .timedOut:
                if Date().timeIntervalSince(lastKeepAlive) >= keepAliveInterval {
                    try sendKeepAlive()
                    lastKeepAlive = Date()
                }

            case .closed:
                throw RTSPError.connectionClosed
            }
        }

        if let sessionID {
            _ = try? send(request: "TEARDOWN", uri: configuration.absoluteRequestURI, headers: [("Session", sessionID)])
        }
    }

    private func drainParser() {
        while let incoming = parser.next() {
            switch incoming {
            case .interleaved(_, let payload):
                guard let packet = RTPPacket(payload), let depacketizer else { continue }
                if let unit = depacketizer.consume(packet) {
                    onAccessUnit?(unit)
                }

            case .response(let message):
                // Ответы, пришедшие во время воспроизведения (keepalive и ошибки).
                if let code = message.statusCode, code >= 400 {
                    log("Камера ответила \(code) \(message.reason ?? "")")
                }
            }
        }
    }

    private func sendKeepAlive() throws {
        var headers: [(String, String)] = []
        if let sessionID {
            headers.append(("Session", sessionID))
        }
        _ = try send(request: "OPTIONS", uri: configuration.absoluteRequestURI, headers: headers)
    }

    // MARK: - Отправка и приём запросов

    @discardableResult
    private func send(
        request method: String,
        uri: String,
        headers: [(String, String)] = []
    ) throws -> RTSPMessage {
        cseq += 1
        let sequence = cseq
        let data = RTSPWire.request(
            method: method,
            uri: uri,
            cseq: sequence,
            headers: headers,
            authorization: makeAuthorization(method: method, uri: uri)
        )
        try socket.write(data)
        return try waitForResponse(cseq: sequence)
    }

    private func waitForResponse(cseq expected: Int) throws -> RTSPMessage {
        let deadline = Date().addingTimeInterval(configuration.requestTimeout)

        while Date() < deadline {
            switch socket.read() {
            case .data(let chunk):
                parser.append(chunk)
                while let incoming = parser.next() {
                    switch incoming {
                    case .interleaved:
                        continue // во время рукопожатия медиа ещё не идёт
                    case .response(let message):
                        if let value = message.header("cseq"), Int(value) == expected {
                            return message
                        }
                        // Ответ на другой запрос (например, протухший keepalive) — пропускаем.
                    }
                }
            case .timedOut:
                continue
            case .closed:
                throw RTSPError.connectionClosed
            }
        }
        throw RTSPError.timeout("нет ответа на запрос")
    }

    private func ensureSuccess(_ message: RTSPMessage, expected: Int, action: String) throws {
        guard let code = message.statusCode else {
            throw RTSPError.badResponse("\(action): пришёл не ответ")
        }
        if code == expected { return }
        if code == 401 { throw RTSPError.authenticationFailed }
        if code == 503 {
            throw RTSPError.serverError(
                "\(action): камера занята (503) — у неё не осталось свободных сеансов. "
                    + "Закройте другие просмотрщики на этом компьютере и нажмите «Повторить»."
            )
        }
        throw RTSPError.serverError("\(action): камера ответила \(code) \(message.reason ?? "")")
    }

    /// TEARDOWN по возможности: ошибки здесь не важны, важно не занимать сеанс.
    private func sendTeardownBestEffort() {
        guard socket.isOpen, let sessionID else { return }
        _ = try? send(
            request: "TEARDOWN",
            uri: configuration.absoluteRequestURI,
            headers: [("Session", sessionID)]
        )
    }

    // MARK: - Авторизация

    private func handleChallenge(_ response: RTSPMessage) throws {
        for value in response.authenticateChallenges {
            guard let parsed = DigestChallenge(headerValue: value) else { continue }
            challenge = parsed
            auth = DigestAuth(
                username: configuration.username,
                password: configuration.password,
                challenge: parsed,
                cnonce: UUID().uuidString.replacingOccurrences(of: "-", with: "")
            )
            return
        }
        throw RTSPError.authenticationFailed
    }

    private func makeAuthorization(method: String, uri: String) -> String? {
        guard var auth else { return nil }
        let header = auth.authorizationHeader(method: method, uri: uri)
        self.auth = auth
        return header
    }

    /// Приводит `a=control` из SDP к абсолютному URI — камеры Uniview принимают
    /// в SETUP только такой.
    private func absoluteURI(for control: String) -> String {
        let base = configuration.absoluteRequestURI
        if control.lowercased().hasPrefix("rtsp://") {
            return control
        }
        if control.hasPrefix("/") {
            return "rtsp://\(configuration.host):\(configuration.port)\(control)"
        }
        // Dahua отдаёт «trackID=0», Uniview — «track1»: оба дописываются к URI запроса.
        return base + "/" + control
    }

    // MARK: - Колбэки

    private func emitState(_ state: RTSPState, token: UUID) {
        guard let onStateChange else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive(token) else { return }
            onStateChange(state)
        }
    }

    private func emitStreamInfo(_ info: VideoStreamInfo) {
        // Синхронно, на очереди клиента: плееру нужно успеть настроить сборщик кадров
        // до первого кадра, иначе придётся ждать следующего ключевого.
        onStreamInfo?(info)
    }

    private func emitTransportChange(_ tcp: Bool) {
        guard let onTransportChange else { return }
        DispatchQueue.main.async { onTransportChange(tcp) }
    }

    private func log(_ message: String) {
        guard let onLog else { return }
        DispatchQueue.main.async { onLog(message) }
    }

    private func describe(_ error: Error) -> String {
        if let rtspError = error as? RTSPError {
            return rtspError.errorDescription ?? "ошибка"
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return "Сетевая ошибка: \(nsError.localizedDescription)"
        }
        return error.localizedDescription
    }
}
