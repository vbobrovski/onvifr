import Foundation

/// Ответ на простой HTTP POST.
struct HTTPResponse {
    var statusCode: Int
    var headers: [String: String]
    var body: Data

    var bodyText: String { String(decoding: body, as: UTF8.self) }
}

/// Минимальный HTTP/1.1-клиент для ONVIF: только POST с телом.
///
/// По `http://` работает на своём сокете: ONVIF не требует keep-alive,
/// а один запрос на соединение сильно проще и надёжнее.
/// По `https://` идём через `URLSession`: это не зависимость, а Foundation,
/// зато не нужно руками собирать TLS. Сертификаты у камер самоподписанные,
/// поэтому проверку цепочки принимаем как есть — иначе часть NVR недоступна.
enum HTTPClient {
    static func post(
        url: URL,
        contentType: String,
        body: Data,
        username: String? = nil,
        password: String? = nil,
        timeout: TimeInterval = 6
    ) throws -> HTTPResponse {
        guard let host = url.host, !host.isEmpty else {
            throw RTSPError.badResponse("в адресе нет хоста")
        }
        let scheme = (url.scheme ?? "http").lowercased()
        guard scheme == "http" || scheme == "https" else {
            throw RTSPError.unsupported("поддерживаются только http:// и https://, а не \(scheme)://")
        }

        if scheme == "https" {
            return try postSecurely(url: url, contentType: contentType, body: body, timeout: timeout)
        }

        let port = url.port ?? 80
        let path = url.path.isEmpty ? "/" : url.path
        let query = url.query.map { "?" + $0 } ?? ""

        var head = [
            "POST \(path)\(query) HTTP/1.1",
            "Host: \(port == 80 ? host : "\(host):\(port)")",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Connection: close",
            "User-Agent: Onvifr/1.0",
        ]
        if let username, let password {
            head.append("Authorization: Basic \(basicAuth(username: username, password: password))")
        }
        let request = Data((head.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body

        let socket = SocketConnection()
        defer { socket.close() }
        try socket.connect(host: host, port: port, timeout: timeout)
        try socket.write(request)

        var buffer = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch socket.read() {
            case .data(let chunk):
                buffer.append(chunk)
            case .timedOut:
                // ONVIF-камеры иногда не закрывают соединение сразу — выходим по таймауту.
                if !buffer.isEmpty { return try parse(buffer) }
                continue
            case .closed:
                return try parse(buffer)
            }
        }
        if !buffer.isEmpty { return try parse(buffer) }
        throw RTSPError.timeout("камера не ответила по HTTP")
    }

    /// POST по HTTPS через `URLSession` с приёмом самоподписанных сертификатов.
    /// Синхронный: вызывается уже со фоновой очереди.
    private static func postSecurely(
        url: URL,
        contentType: String,
        body: Data,
        timeout: TimeInterval
    ) throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("Onvifr/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout

        let delegate = TrustAllDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<HTTPResponse, Error> = .failure(RTSPError.timeout("камера не ответила по HTTPS"))

        session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                outcome = .failure(RTSPError.connectFailed(error.localizedDescription))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                outcome = .failure(RTSPError.badResponse("ответ не HTTP"))
                return
            }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                headers["\(key)".lowercased()] = "\(value)"
            }
            outcome = .success(HTTPResponse(statusCode: http.statusCode, headers: headers, body: data ?? Data()))
        }.resume()

        _ = semaphore.wait(timeout: .now() + timeout + 2)
        return try outcome.get()
    }

    static func basicAuth(username: String, password: String) -> String {
        Data("\(username):\(password)".utf8).base64EncodedString()
    }

    /// Разбирает ответ: статусная строка, заголовки, тело по `Content-Length`
    /// (или всё оставшееся, если длина не указана).
    static func parse(_ data: Data) throws -> HTTPResponse {
        let separator = Data([0x0d, 0x0a, 0x0d, 0x0a])
        guard let range = data.range(of: separator) else {
            throw RTSPError.badResponse("ответ HTTP без заголовков")
        }

        let headText = String(decoding: data[data.startIndex..<range.lowerBound], as: UTF8.self)
        let lines = headText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw RTSPError.badResponse("пустой ответ HTTP")
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw RTSPError.badResponse("непонятная строка статуса: \(statusLine)")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].lowercased().trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let bodyStart = range.upperBound
        var body = data[bodyStart...]
        if let lengthText = headers["content-length"], let length = Int(lengthText), body.count > length {
            body = body.prefix(length)
        }

        return HTTPResponse(statusCode: statusCode, headers: headers, body: Data(body))
    }
}

/// Принимает любой серверный сертификат. Камеры и регистраторы поголовно
/// самоподписанные, и проверка цепочки тут только мешает: соединение в локальной
/// сети, а данные всё равно уходят в RTSP с теми же открытыми учётными данными.
private final class TrustAllDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
