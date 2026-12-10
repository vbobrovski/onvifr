import Foundation

/// Что удалось узнать о камере через ONVIF.
public struct ONVIFDeviceInfo: Equatable {
    public var manufacturer: String
    public var model: String
    public var firmware: String
    public var serialNumber: String
    public var hardwareID: String

    public var displayName: String {
        let parts = [manufacturer, model].filter { !$0.isEmpty }
        return parts.isEmpty ? "Камера ONVIF" : parts.joined(separator: " ")
    }
}

/// Один профиль вещания (по сути — один поток: основной, субпоток и т.п.).
public struct ONVIFProfile: Equatable {
    public var token: String
    public var name: String
    /// Разрешение, если камера его сообщила.
    public var width: Int?
    public var height: Int?
    /// Кодек из `Encoding` (H264, H265, JPEG…).
    public var encoding: String?

    public var displayName: String {
        var label = name.isEmpty ? token : name
        if let width, let height { label += " — \(width)×\(height)" }
        if let encoding, !encoding.isEmpty { label += " (\(encoding))" }
        return label
    }

    /// Короткая подпись для списка камер: имя профиля, а если его нет — токен.
    public var shortName: String {
        name.isEmpty ? token : name
    }

    /// «1920×1080 · H264» — то, что отличает основной поток от субпотока
    /// в выпадающем списке. Пусто, если камера разрешение не сообщила.
    public var resolutionLabel: String {
        var parts: [String] = []
        if let width, let height { parts.append("\(width)×\(height)") }
        if let encoding, !encoding.isEmpty { parts.append(encoding) }
        return parts.joined(separator: " · ")
    }
}

/// Клиент ONVIF Device Service (SOAP поверх HTTP).
///
/// Поддерживает то, что нужно для подключения к потоку: сведения об устройстве,
/// список профилей и RTSP-адрес выбранного профиля. Всё остальное (события,
/// PTZ, запись) сознательно не реализовано — приложению это не нужно.
///
/// Это класс, а не структура, ради двух вещей, которые нельзя делать повторно:
/// адрес медиаслужбы запрашивается один раз, а способ авторизации запоминается
/// после первого успеха. Камеры считают каждый ONVIF-запрос отдельным сеансом
/// и на их избыток отвечают 503 — поэтому запросов должно быть как можно меньше.
public final class ONVIFClient {
    public let host: String
    public let port: Int
    public let username: String
    public let password: String
    public let timeout: TimeInterval
    /// `http` или `https`. Некоторые NVR отдают ONVIF только по TLS
    /// (например, Dahua NVR на 443, а на 80 — 403).
    public let scheme: String

    /// Какой способ авторизации устройство приняло. `nil` — ещё не знаем.
    private enum AuthMode {
        case digest
        case plain
    }

    private let stateLock = NSLock()
    private var cachedMediaURL: URL?
    private var preferredAuth: AuthMode?

    public init(
        host: String,
        port: Int = 80,
        username: String = "admin",
        password: String = "",
        timeout: TimeInterval = 6,
        scheme: String = "http"
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.timeout = timeout
        self.scheme = scheme
    }

    /// Порт по умолчанию для схемы.
    public static func defaultPort(for scheme: String) -> Int {
        scheme.lowercased() == "https" ? 443 : 80
    }

    public var deviceServiceURL: URL {
        URL(string: "\(scheme)://\(host):\(port)/onvif/device_service")!
    }

    // MARK: - Операции

    public func deviceInformation() throws -> ONVIFDeviceInfo {
        let root = try call(
            action: "GetDeviceInformation",
            body: "<GetDeviceInformation xmlns=\"http://www.onvif.org/ver10/device/wsdl\"/>"
        )
        let response = root.descendants(named: "GetDeviceInformationResponse").first ?? root
        return ONVIFDeviceInfo(
            manufacturer: response.value("Manufacturer") ?? "",
            model: response.value("Model") ?? "",
            firmware: response.value("FirmwareVersion") ?? "",
            serialNumber: response.value("SerialNumber") ?? "",
            hardwareID: response.value("HardwareId") ?? ""
        )
    }

    public func profiles() throws -> [ONVIFProfile] {
        let root = try call(
            action: "GetProfiles",
            body: "<GetProfiles xmlns=\"http://www.onvif.org/ver10/media/wsdl\"/>",
            service: .media
        )
        return root.descendants(named: "Profiles").compactMap { node in
            guard let token = node.attribute("token") else { return nil }
            let encoder = node.first(named: "VideoEncoderConfiguration")
            let resolution = encoder?.first(named: "Resolution")
            return ONVIFProfile(
                token: token,
                name: node.value("Name") ?? token,
                width: resolution?.value("Width").flatMap(Int.init),
                height: resolution?.value("Height").flatMap(Int.init),
                encoding: encoder.flatMap(Self.encoding)
            )
        }
    }

    /// Кодек из конфигурации кодирования. Не `public`: нужен тестам.
    ///
    /// Внутри конфигурации бывают вложенные элементы с тем же именем
    /// (расширения профиля), поэтому сначала смотрим прямых детей.
    static func encoding(_ configuration: XMLNode) -> String? {
        let node = configuration.children.first { $0.name == "Encoding" }
            ?? configuration.first(named: "Encoding")
        guard let text = node?.text.nonEmpty else { return nil }
        return normalizeEncoding(text)
    }

    /// Приводит значение `Encoding` к имени кодека.
    ///
    /// Часть прошивок (Uniview) вместо имени шлёт номер значения из перечисления
    /// ONVIF `VideoEncoding`: 0 JPEG, 1 MPEG4, 2 H264, 3 H265. Без этого в списке
    /// потоков вместо «H265» видно «(3)».
    static func normalizeEncoding(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        switch value.uppercased() {
        case "0", "JPEG", "MJPEG": return "JPEG"
        case "1", "MPEG4": return "MPEG4"
        case "2", "H264", "H.264", "AVC": return "H264"
        case "3", "H265", "H.265", "HEVC": return "H265"
        default: return value
        }
    }

    /// RTSP-адрес потока для профиля.
    public func streamURI(profileToken: String) throws -> String {
        let root = try call(
            action: "GetStreamUri",
            body: """
            <GetStreamUri xmlns="http://www.onvif.org/ver10/media/wsdl">
              <StreamSetup>
                <Stream xmlns="http://www.onvif.org/ver10/schema">RTP-Unicast</Stream>
                <Transport xmlns="http://www.onvif.org/ver10/schema">
                  <Protocol>RTSP</Protocol>
                </Transport>
              </StreamSetup>
              <ProfileToken>\(escapeXML(profileToken))</ProfileToken>
            </GetStreamUri>
            """,
            service: .media
        )
        guard let uri = root.first(named: "MediaUri")?.value("Uri") else {
            throw RTSPError.badResponse("камера не вернула адрес потока")
        }
        return uri
    }

    // MARK: - Выбор службы

    private enum Service {
        case device
        case media
    }

    /// Адрес службы медиа. Часть регистраторов живёт на отдельном пути,
    /// а некоторые — на общем с устройством.
    ///
    /// Спрашиваем один раз: `GetCapabilities` — лишний запрос, а устройства
    /// с жёстким лимитом сеансов (Dahua, Uniview) на них отвечают 503.
    private func mediaServiceURL() throws -> URL {
        stateLock.lock()
        let cached = cachedMediaURL
        stateLock.unlock()
        if let cached { return cached }

        let root = try call(
            action: "GetCapabilities",
            body: """
            <GetCapabilities xmlns="http://www.onvif.org/ver10/device/wsdl">
              <Category>Media</Category>
            </GetCapabilities>
            """,
            service: .device
        )

        let url: URL
        if let address = root.descendants(named: "Media").first?.value("XAddr"),
           let parsed = URL(string: address) {
            url = parsed
        } else {
            // Запасной вариант: типичный путь Dahua/Hikvision.
            url = URL(string: "\(scheme)://\(host):\(port)/onvif/media_service")!
        }

        stateLock.lock()
        cachedMediaURL = url
        stateLock.unlock()
        return url
    }

    // MARK: - SOAP

    /// Способы авторизации, которые имеет смысл перебрать для этого запроса.
    /// После первого успеха пробуем только сработавший: лишний запрос — лишний
    /// сеанс, а камера на перебор отвечает отказом.
    private func authModes() -> [AuthMode] {
        guard !username.isEmpty else { return [.digest] }

        stateLock.lock()
        let preferred = preferredAuth
        stateLock.unlock()

        switch preferred {
        case .plain:
            return [.plain]
        case .digest:
            // Если пароль поменяли, дайджест перестанет подходить — открытый
            // пароль остаётся последним шансом.
            return [.digest, .plain]
        case nil:
            return [.digest, .plain]
        }
    }

    private func remember(_ mode: AuthMode) {
        stateLock.lock()
        preferredAuth = mode
        stateLock.unlock()
    }

    /// Отправляет одну операцию и возвращает корень ответа.
    /// Перебирает способы авторизации из `authModes()`, пока не получит 200.
    private func call(action: String, body: String, service: Service = .device) throws -> XMLNode {
        let response = try performCall(action: action, body: body, service: service)
        return try root(from: response, action: action)
    }

    /// Отправляет операцию и возвращает сырой ответ, без разбора XML.
    /// Нужно для диагностики: показать, что именно прислала камера.
    private func performCall(
        action: String,
        body: String,
        service: Service = .device
    ) throws -> HTTPResponse {
        let url = service == .device ? deviceServiceURL : try mediaServiceURL()

        for mode in authModes() {
            let response = try postRetryingBusy(
                to: url,
                action: action,
                body: body,
                digestPassword: mode == .digest
            )

            // 200 — запоминаем, чем именно получилось.
            if response.statusCode == 200 {
                remember(mode)
                return response
            }

            // Камера (Hikvision и родственные) при включённом «только HTTPS»
            // отвечает 403 и текстом «The ONVIF client may not support HTTPS
            // mode» — это не отказ в доступе, а требование перейти на TLS.
            if scheme.lowercased() != "https", isHttpsOnly(response) {
                throw RTSPError.httpsRequired
            }

            let rejected = response.statusCode == 401 || isNotAuthorized(response)
            guard rejected else {
                // Любой другой код (5xx после повтора, 404 и т.п.) — наверх
                // с понятным текстом, перебирать авторизацию тут незачем.
                return response
            }
        }

        // Все способы отвергнуты — это неверный логин или пароль.
        throw RTSPError.authenticationFailed
    }

    /// Повторяет запрос один раз, если устройство ответило 5xx.
    /// 503 у Dahua/Uniview — «все сеансы заняты»: обычно освобождается
    /// за доли секунды, поэтому короткая пауза и повтор решают проблему.
    private func postRetryingBusy(
        to url: URL,
        action: String,
        body: String,
        digestPassword: Bool
    ) throws -> HTTPResponse {
        var response = try post(to: url, action: action, body: body, digestPassword: digestPassword)
        if response.statusCode >= 500 {
            Thread.sleep(forTimeInterval: 0.6)
            response = try post(to: url, action: action, body: body, digestPassword: digestPassword)
        }
        return response
    }

    /// Камера требует HTTPS: 403 (или 400) с упоминанием HTTPS-режима в теле.
    /// Встречалось у Hikvision в виде «The ONVIF client may not support HTTPS mode.
    /// Please check the client settings or disable HTTPS in the Device configuration».
    private func isHttpsOnly(_ response: HTTPResponse) -> Bool {
        guard response.statusCode == 403 || response.statusCode == 400 else { return false }
        let text = response.bodyText.lowercased()
        return text.contains("https mode")
            || (text.contains("https") && text.contains("disable"))
            || (text.contains("https") && text.contains("only"))
            || (text.contains("https") && text.contains("not support"))
    }

    /// Устройство ответило «не авторизован», но кодом 400 и своим текстом.
    /// Встречались варианты «Sender not Authorized» (Dahua NVR) и
    /// «The security token could not be authenticated or authorized» (IPC).
    private func isNotAuthorized(_ response: HTTPResponse) -> Bool {
        let text = response.bodyText.lowercased()
        return text.contains("not authorized") || text.contains("unauthorized")
            || text.contains("notauthorized") || text.contains("authenticat")
    }

    private func root(from response: HTTPResponse, action: String) throws -> XMLNode {
        guard response.statusCode == 200 else {
            if response.statusCode == 503 {
                throw RTSPError.serverError(
                    "ONVIF \(action): устройство занято (503) — не осталось свободных сеансов. "
                        + "Закройте другие просмотрщики (VLC, iSpy) и повторите."
                )
            }
            let fault = XMLTree.parse(response.body)?.first(named: "Text")?.text
            throw RTSPError.serverError(
                "ONVIF \(action): \(response.statusCode) \(fault ?? response.headers["status"] ?? "")"
                    .trimmingCharacters(in: .whitespaces)
            )
        }
        guard let tree = XMLTree.parse(response.body) else {
            throw RTSPError.badResponse("ONVIF \(action): ответ не разобрался как XML")
        }
        if let fault = tree.first(named: "Fault") {
            let reason = fault.first(named: "Text")?.text ?? fault.first(named: "faultstring")?.text ?? "ошибка"
            throw RTSPError.serverError("ONVIF \(action): \(reason)")
        }
        return tree
    }

    private func post(to url: URL, action: String, body: String, digestPassword: Bool) throws -> HTTPResponse {
        let envelope = soapEnvelope(action: action, body: body, digestPassword: digestPassword)
        return try HTTPClient.post(
            url: url,
            contentType: "application/soap+xml; charset=utf-8",
            body: Data(envelope.utf8),
            username: nil,
            password: nil,
            timeout: timeout
        )
    }

    private func soapEnvelope(action: String, body: String, digestPassword: Bool) -> String {
        let security = username.isEmpty ? "" : securityHeader(digestPassword: digestPassword)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"\(security.isEmpty ? "" : " xmlns:wsse=\"http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd\"")>
          <s:Header>\(security)</s:Header>
          <s:Body>\(body)</s:Body>
        </s:Envelope>
        """
    }

    private func securityHeader(digestPassword: Bool) -> String {
        if digestPassword {
            var nonce = [UInt8](repeating: 0, count: 16)
            for index in nonce.indices {
                nonce[index] = UInt8.random(in: 0...255)
            }
            let nonceData = Data(nonce)
            let created = Self.timestamp()
            let digest = Self.passwordDigest(nonce: nonceData, created: created, password: password)

            return """
            <wsse:Security s:mustUnderstand="1">
              <wsse:UsernameToken>
                <wsse:Username>\(escapeXML(username))</wsse:Username>
                <wsse:Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">\(digest)</wsse:Password>
                <wsse:Nonce EncodingType="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary">\(nonceData.base64EncodedString())</wsse:Nonce>
                <wsu:Created xmlns:wsu="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">\(created)</wsu:Created>
              </wsse:UsernameToken>
            </wsse:Security>
            """
        }

        return """
        <wsse:Security s:mustUnderstand="1">
          <wsse:UsernameToken>
            <wsse:Username>\(escapeXML(username))</wsse:Username>
            <wsse:Password>\(escapeXML(password))</wsse:Password>
          </wsse:UsernameToken>
        </wsse:Security>
        """
    }

    /// `PasswordDigest` по WS-Security: Base64(SHA1(nonce + created + password)).
    /// Вынесено отдельно, чтобы можно было проверить на фиксированных значениях.
    static func passwordDigest(nonce: Data, created: String, password: String) -> String {
        var material = nonce
        material.append(Data(created.utf8))
        material.append(Data(password.utf8))
        return SHA1.hash(material).base64EncodedString()
    }

    static func timestamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }
}

func escapeXML(_ value: String) -> String {
    value
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}
