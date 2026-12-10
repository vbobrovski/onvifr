import Foundation

// Тесты слоя ONVIF: разбор XML, WS-Discovery, SOAP-клиент и логика
// подстановки найденного RTSP-адреса в модель камеры.
// Сервер здесь — минимальный HTTP/1.1 «фейк» на POSIX-сокетах: отдаёт заранее
// заготовленные SOAP-ответы и умеет один раз отвергнуть PasswordDigest,
// чтобы проверить запасной путь с паролем в открытом виде.

// MARK: - Фейковый ONVIF-сервер

final class FakeONVIFServer {
    let port: UInt16

    private let listenFD: Int32
    private let queue = DispatchQueue(label: "fake.onvif")
    private let lock = NSLock()
    private var captured: [String] = []
    private var isStopped = false
    private var hasStarted = false
    /// Сигнал о том, что поток приёма завершился.
    private let loopDone = DispatchSemaphore(value: 0)

    /// Сколько первых запросов сервер отвечает 401 независимо от содержимого.
    /// Нужно, чтобы проверить повтор с паролем в открытом виде.
    private var rejectionsLeft: Int
    /// Сколько первых запросов сервер отвечает 503 — так камеры ведут себя,
    /// когда у них закончились свободные сеансы.
    private var busyLeft: Int
    /// Отвечать на все запросы «400 Sender not Authorized» — так ведёт себя
    /// Dahua NVR при неверном пароле (а не 401).
    private var alwaysNotAuthorized: Bool
    /// Отвечать 403 «HTTPS mode» на всё — так ведёт себя Hikvision, когда в нём
    /// включён только HTTPS.
    private var httpsOnly: Bool

    init(
        rejectionsLeft: Int = 0,
        busyLeft: Int = 0,
        alwaysNotAuthorized: Bool = false,
        httpsOnly: Bool = false
    ) throws {
        self.rejectionsLeft = rejectionsLeft
        self.busyLeft = busyLeft
        self.alwaysNotAuthorized = alwaysNotAuthorized
        self.httpsOnly = httpsOnly

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "fake-onvif", code: 1) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(fd, 8)
        // См. `FakeCameraServer`: неблокирующий `accept` через `poll`, иначе
        // `close` в `stop()` может навсегда застрять за потоком в `accept`.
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
        lock.lock()
        hasStarted = true
        lock.unlock()
        queue.async { [weak self] in
            self?.acceptLoop()
            self?.loopDone.signal()
        }
    }

    func stop() {
        lock.lock()
        isStopped = true
        let started = hasStarted
        lock.unlock()
        // См. `FakeCameraServer.stop()`: дескриптор закрывается только после
        // выхода потока приёма, иначе его номер достаётся другому сокету.
        if started {
            _ = loopDone.wait(timeout: .now() + 5)
        }
        Darwin.close(listenFD)
    }

    private var stoppedFlag: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    var recordedRequests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    // MARK: - Сокет

    private func acceptLoop() {
        while !stoppedFlag {
            var descriptor = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 200)
            if ready <= 0 { continue }
            if descriptor.revents & Int16(POLLNVAL) != 0 || descriptor.revents & Int16(POLLERR) != 0 { return }
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { continue }
                if errno == EINTR { continue }
                return
            }
            // На macOS принятый сокет наследует O_NONBLOCK от слушающего.
            _ = fcntl(client, F_SETFL, 0)
            // Тест рвёт соединение когда захочет — без флага ответ в мёртвый
            // сокет валит процесс сигналом SIGPIPE.
            var noSignalPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignalPipe, socklen_t(MemoryLayout<Int32>.size))
            handle(client)
            Darwin.close(client)
        }
    }

    private func handle(_ client: Int32) {
        guard let request = readRequest(client) else { return }

        lock.lock()
        captured.append(request)
        let reject = rejectionsLeft > 0
        if reject { rejectionsLeft -= 1 }
        let busy = busyLeft > 0
        if busy { busyLeft -= 1 }
        let notAuthorized = alwaysNotAuthorized
        let https = httpsOnly
        lock.unlock()

        if https {
            respond(
                client,
                status: 403,
                body: Self.fault(
                    "The ONVIF client may not support HTTPS mode. "
                        + "Please check the client settings or disable HTTPS in the Device "
                        + "configuration settings and try again."
                )
            )
            return
        }

        if notAuthorized {
            respond(client, status: 400, body: Self.fault("Sender not Authorized"))
            return
        }

        if busy {
            respond(client, status: 503, body: Self.fault("device busy"))
            return
        }

        if reject {
            respond(client, status: 401, body: Self.fault("unauthorized"))
            return
        }

        let body = Self.httpBody(request)
        respond(client, status: 200, body: Self.soapAnswer(to: body, port: port))
    }

    private func readRequest(_ client: Int32) -> String? {
        var buffer = Data()
        var expectedLength = -1

        while true {
            if let separator = buffer.range(of: Data([0x0d, 0x0a, 0x0d, 0x0a])) {
                if expectedLength < 0 {
                    let head = String(decoding: buffer[buffer.startIndex..<separator.lowerBound], as: UTF8.self)
                    expectedLength = 0
                    for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                        let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        expectedLength = Int(value) ?? 0
                    }
                }
                let total = buffer.distance(from: buffer.startIndex, to: separator.upperBound) + expectedLength
                if buffer.count >= total {
                    return String(decoding: buffer, as: UTF8.self)
                }
            }

            var chunk = [UInt8](repeating: 0, count: 8192)
            let received = recv(client, &chunk, chunk.count, 0)
            if received <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<received])
        }
    }

    private func respond(_ client: Int32, status: Int, body: String) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 401: reason = "Unauthorized"
        case 503: reason = "Service Unavailable"
        default: reason = "Bad Request"
        }
        let head = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/soap+xml; charset=utf-8",
            "Content-Length: \(body.utf8.count)",
            "Connection: close",
        ].joined(separator: "\r\n") + "\r\n\r\n"

        let data = Data((head + body).utf8)
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let written = Darwin.send(client, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                if written <= 0 { return }
                sent += written
            }
        }
        shutdown(client, SHUT_WR)
    }

    // MARK: - Заготовки ответов

    static func httpBody(_ request: String) -> String {
        guard let separator = request.range(of: "\r\n\r\n") else { return "" }
        return String(request[separator.upperBound...])
    }

    static func soapAnswer(to body: String, port: UInt16) -> String {
        let envelope: (String) -> String = { inner in
            """
            <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
              <s:Body>\(inner)</s:Body>
            </s:Envelope>
            """
        }

        if body.contains("GetDeviceInformation") {
            return envelope("""
            <tds:GetDeviceInformationResponse xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
              <tds:Manufacturer>Dahua</tds:Manufacturer>
              <tds:Model>IPC-HDW2231T</tds:Model>
              <tds:FirmwareVersion>2.820.0000</tds:FirmwareVersion>
              <tds:SerialNumber>SN-0042</tds:SerialNumber>
              <tds:HardwareId>42</tds:HardwareId>
            </tds:GetDeviceInformationResponse>
            """)
        }

        if body.contains("GetCapabilities") {
            return envelope("""
            <tds:GetCapabilitiesResponse xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
              <tds:Capabilities>
                <tt:Media>
                  <tt:XAddr>http://127.0.0.1:\(port)/onvif/media_service</tt:XAddr>
                </tt:Media>
              </tds:Capabilities>
            </tds:GetCapabilitiesResponse>
            """)
        }

        if body.contains("GetProfiles") {
            return envelope("""
            <trt:GetProfilesResponse xmlns:trt="http://www.onvif.org/ver10/media/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
              <trt:Profiles token="Profile_Main">
                <tt:Name>Main</tt:Name>
                <tt:VideoEncoderConfiguration>
                  <tt:Resolution>
                    <tt:Width>1920</tt:Width>
                    <tt:Height>1080</tt:Height>
                  </tt:Resolution>
                  <tt:Encoding>H264</tt:Encoding>
                </tt:VideoEncoderConfiguration>
              </trt:Profiles>
              <trt:Profiles token="Profile_Sub">
                <tt:Name>Sub</tt:Name>
                <tt:VideoEncoderConfiguration>
                  <tt:Resolution>
                    <tt:Width>640</tt:Width>
                    <tt:Height>360</tt:Height>
                  </tt:Resolution>
                  <tt:Encoding>H265</tt:Encoding>
                </tt:VideoEncoderConfiguration>
              </trt:Profiles>
              <trt:Profiles token="Profile_Uniview">
                <tt:Name>Uniview</tt:Name>
                <tt:VideoEncoderConfiguration>
                  <tt:Resolution>
                    <tt:Width>2560</tt:Width>
                    <tt:Height>1440</tt:Height>
                  </tt:Resolution>
                  <tt:Encoding>3</tt:Encoding>
                </tt:VideoEncoderConfiguration>
              </trt:Profiles>
            </trt:GetProfilesResponse>
            """)
        }

        if body.contains("GetStreamUri") {
            return envelope("""
            <trt:GetStreamUriResponse xmlns:trt="http://www.onvif.org/ver10/media/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
              <trt:MediaUri>
                <tt:Uri>rtsp://127.0.0.1:554/cam/realmonitor?channel=1&amp;subtype=0</tt:Uri>
              </trt:MediaUri>
            </trt:GetStreamUriResponse>
            """)
        }

        return fault("unsupported")
    }

    static func fault(_ text: String) -> String {
        """
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
          <s:Body>
            <s:Fault>
              <s:Reason><s:Text>\(text)</s:Text></s:Reason>
            </s:Fault>
          </s:Body>
        </s:Envelope>
        """
    }
}

// MARK: - Разбор XML

func testONVIFXML() {
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
      <s:Body>
        <trt:GetProfilesResponse xmlns:trt="http://www.onvif.org/ver10/media/wsdl">
          <trt:Profiles token="Profile_1" fixed="true">
            <tt:Name>Основной</tt:Name>
            <tt:VideoEncoderConfiguration>
              <tt:Resolution><tt:Width>1920</tt:Width><tt:Height>1080</tt:Height></tt:Resolution>
              <tt:Encoding>H264</tt:Encoding>
            </tt:VideoEncoderConfiguration>
          </trt:Profiles>
        </trt:GetProfilesResponse>
      </s:Body>
    </s:Envelope>
    """

    guard let root = XMLTree.parse(xml) else {
        t.fail("XML: разбор простого документа")
        return
    }

    t.equal(root.name, "Envelope", "XML: корень без префикса")
    let profiles = root.descendants(named: "Profiles")
    t.equal(profiles.count, 1, "XML: найден один Profiles")
    t.equal(profiles.first?.attribute("token"), "Profile_1", "XML: атрибут token")
    t.equal(profiles.first?.attribute("fixed"), "true", "XML: атрибут fixed")
    t.check(profiles.first?.attribute("TOKEN") == "Profile_1", "XML: имя атрибута без учёта регистра")
    t.equal(profiles.first?.value("Name"), "Основной", "XML: текст вложенного узла")
    t.equal(profiles.first?.value("Width"), "1920", "XML: путь через два уровня")

    let resolution = profiles.first?.first(named: "Resolution")
    t.equal(resolution?.value("Height"), "1080", "XML: first + value")

    // Несуществующие имена не должны ничего находить.
    t.check(root.first(named: "Nope") == nil, "XML: отсутствующий узел → nil")
    t.check(root.value("Nope") == nil, "XML: отсутствующее значение → nil")

    // Битый XML: XMLParser возвращает false, но отдаёт то, что успел разобрать.
    let broken = XMLTree.parse("<a><b>1</b>")
    t.equal(broken?.name, "a", "XML: незакрытый документ всё же даёт корень")
}

func testONVIFProbe() {
    let message = String(decoding: WSDiscovery.probeMessage(), as: UTF8.self)
    t.check(message.contains("NetworkVideoTransmitter"), "WS-Discovery: ищем именно камеры")
    t.check(message.contains("Probe"), "WS-Discovery: тело Probe")
    t.check(message.contains("urn:schemas-xmlsoap-org:ws:2005:04:discovery"), "WS-Discovery: адресат To")
    t.check(XMLTree.parse(message) != nil, "WS-Discovery: запрос — валидный XML")
    t.check(message.contains("uuid:"), "WS-Discovery: MessageID в формате uuid")

    let reply = """
    <?xml version="1.0" encoding="UTF-8"?>
    <e:Envelope xmlns:e="http://www.w3.org/2003/05/soap-envelope">
      <e:Body>
        <d:ProbeMatches xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery">
          <d:ProbeMatch>
            <d:EndpointReference><w:Address>urn:uuid:aa-bb</w:Address></d:EndpointReference>
            <d:Types>dn:NetworkVideoTransmitter</d:Types>
            <d:Scopes>onvif://www.onvif.org/type/video_encoder onvif://www.onvif.org/name/IPC-HDW%20Front onvif://www.onvif.org/hardware/DH-IPC</d:Scopes>
            <d:XAddrs>http://192.168.1.64/onvif/device_service</d:XAddrs>
          </d:ProbeMatch>
        </d:ProbeMatches>
      </e:Body>
    </e:Envelope>
    """

    let devices = WSDiscovery.parseProbeMatches(Data(reply.utf8), senderHost: "192.168.1.99")
    t.equal(devices.count, 1, "WS-Discovery: одна камера в ответе")
    let device = devices.first
    t.equal(device?.address, "http://192.168.1.64/onvif/device_service", "WS-Discovery: XAddr")
    t.equal(device?.host, "192.168.1.64", "WS-Discovery: хост из XAddr")
    t.equal(device?.name, "IPC-HDW Front", "WS-Discovery: имя из Scopes с %20")
    t.equal(device?.hardware, "DH-IPC", "WS-Discovery: железо из Scopes")
    t.equal(device?.displayName, "IPC-HDW Front", "WS-Discovery: подпись — сначала имя")

    // Мусор вместо XML и пустые Scopes не должны ломать разбор.
    t.check(WSDiscovery.parseProbeMatches(Data("не xml".utf8), senderHost: "1.2.3.4").isEmpty,
            "WS-Discovery: мусор → пусто")

    let bare = """
    <Envelope><Body><ProbeMatches><ProbeMatch>
      <XAddrs>http://10.0.0.5/onvif/device_service</XAddrs>
    </ProbeMatch></ProbeMatches></Body></Envelope>
    """
    let fallback = WSDiscovery.parseProbeMatches(Data(bare.utf8), senderHost: "10.0.0.9")
    t.equal(fallback.first?.name, "", "WS-Discovery: без Scopes имени нет")
    t.equal(fallback.first?.displayName, "10.0.0.5", "WS-Discovery: подпись — запасной хост")
    t.equal(fallback.first?.pickerLabel, "10.0.0.5", "WS-Discovery: в списке без имени — только IP, без повтора")

    // Подпись в списке найденных: имя и IP рядом.
    t.equal(device?.pickerLabel, "IPC-HDW Front — 192.168.1.64", "WS-Discovery: в списке имя и IP")

    // Уже добавленные узнаются по IP — схема, порт и регистр не мешают.
    t.check(device!.isListed(in: ["192.168.1.64"]), "WS-Discovery: камера найдена среди сохранённых")
    t.check(device!.isListed(in: ["http://192.168.1.64:80/onvif/device_service"]), "WS-Discovery: сохранённый адрес со схемой тоже совпадает")
    t.check(device!.isListed(in: ["HTTP://192.168.1.64"]), "WS-Discovery: регистр не мешает")
    t.check(!device!.isListed(in: ["192.168.1.65"]), "WS-Discovery: другой IP — не добавлена")
    t.check(!device!.isListed(in: []), "WS-Discovery: пустой список — не добавлена")
    t.check(!device!.isListed(in: [""]), "WS-Discovery: пустая строка не совпадает ни с чем")

    t.equal(DiscoveredDevice.normalize("http://192.168.1.64:80/"), "192.168.1.64", "WS-Discovery: нормализация адреса")
    t.equal(DiscoveredDevice.normalize("  192.168.1.64  "), "192.168.1.64", "WS-Discovery: нормализация голого IP с пробелами")
    t.equal(DiscoveredDevice.normalize(""), "", "WS-Discovery: нормализация пустой строки")

    t.equal(WSDiscovery.hostFromAddress("http://192.168.1.64/onvif/device_service"), "192.168.1.64",
            "WS-Discovery: хост из адреса")
    t.check(WSDiscovery.hostFromAddress("совсем не адрес") == nil, "WS-Discovery: из мусора хост не берётся")

    // Схема и порт из адреса: часть NVR публикует только https, без порта.
    let secure = DiscoveredDevice(
        address: "https://192.168.1.20/onvif/device_service",
        name: "NVR", hardware: "DHI-NVR1108HS", host: "192.168.1.20"
    )
    t.equal(secure.scheme, "https", "WS-Discovery: схема https из адреса")
    t.equal(secure.servicePort, 443, "WS-Discovery: порт по умолчанию для https — 443")

    let plain = DiscoveredDevice(
        address: "http://192.168.1.21:8080/onvif/device_service",
        name: "", hardware: "", host: "192.168.1.21"
    )
    t.equal(plain.scheme, "http", "WS-Discovery: схема http из адреса")
    t.equal(plain.servicePort, 8080, "WS-Discovery: нестандартный порт из адреса")

    t.equal(ONVIFClient.defaultPort(for: "https"), 443, "ONVIF: порт по умолчанию для https")
    t.equal(ONVIFClient.defaultPort(for: "HTTPS"), 443, "ONVIF: регистр схемы не важен")
    t.equal(ONVIFClient.defaultPort(for: "http"), 80, "ONVIF: порт по умолчанию для http")

    // Адрес службы устройства собирается с нужной схемой.
    let httpsClient = ONVIFClient(host: "192.168.1.20", port: 443, scheme: "https")
    t.equal(httpsClient.deviceServiceURL.absoluteString,
            "https://192.168.1.20:443/onvif/device_service", "ONVIF: адрес службы по https")
    let httpClient = ONVIFClient(host: "192.168.1.21")
    t.equal(httpClient.deviceServiceURL.absoluteString,
            "http://192.168.1.21:80/onvif/device_service", "ONVIF: адрес службы по http по умолчанию")
}

// MARK: - HTTP-разбор

func testHTTPClientParse() throws {
    let response = "HTTP/1.1 200 OK\r\nContent-Type: application/soap+xml\r\nContent-Length: 5\r\n\r\nhelloEXTRA"
    let parsed = try HTTPClient.parse(Data(response.utf8))
    t.equal(parsed.statusCode, 200, "HTTP: код 200")
    t.equal(parsed.headers["content-type"], "application/soap+xml", "HTTP: заголовки в нижнем регистре")
    t.equal(parsed.bodyText, "hello", "HTTP: тело обрезается по Content-Length")

    // Без Content-Length берём всё, что осталось.
    let noLength = try HTTPClient.parse(Data("HTTP/1.1 401 Unauthorized\r\n\r\n".utf8))
    t.equal(noLength.statusCode, 401, "HTTP: 401 без тела")
    t.equal(noLength.body.count, 0, "HTTP: пустое тело")

    let anyBody = try HTTPClient.parse(Data("HTTP/1.1 500 Oops\r\n\r\nwhole body".utf8))
    t.equal(anyBody.bodyText, "whole body", "HTTP: без длины — всё тело")

    // Отсутствие разделителя заголовков — ошибка разбора.
    do {
        _ = try HTTPClient.parse(Data("HTTP/1.1 200 OK".utf8))
        t.fail("HTTP: ответ без заголовков должен падать")
    } catch {
        t.check(error is RTSPError, "HTTP: ответ без заголовков → RTSPError")
    }

    // Непонятная статусная строка.
    do {
        _ = try HTTPClient.parse(Data("мусор\r\n\r\n".utf8))
        t.fail("HTTP: мусорная статусная строка должна падать")
    } catch {
        t.check(error is RTSPError, "HTTP: мусорная статусная строка → RTSPError")
    }

    t.equal(HTTPClient.basicAuth(username: "admin", password: "pass"),
            Data("admin:pass".utf8).base64EncodedString(), "HTTP: Basic-авторизация")

    // Нестандартные схемы отвергаются с понятной ошибкой, а не тихо уходят в http.
    do {
        _ = try HTTPClient.post(url: URL(string: "ftp://192.168.1.64/onvif")!,
                                contentType: "text/xml", body: Data(), timeout: 1)
        t.fail("HTTP: ftp:// должен отвергаться")
    } catch let error as RTSPError {
        if case .unsupported = error {
            t.check(true, "HTTP: ftp:// → unsupported")
        } else {
            t.fail("HTTP: ftp:// дал не ту ошибку", "\(error)")
        }
    } catch {
        t.fail("HTTP: ftp:// дал не RTSPError", "\(error)")
    }
}

// MARK: - WS-Security

func testONVIFSecurity() {
    // Формат метки времени — ровно как в SOAP-заголовке.
    let date = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20Z
    t.equal(ONVIFClient.timestamp(date), "2023-11-14T22:13:20Z", "ONVIF: формат Created")

    // PasswordDigest = Base64(SHA1(nonce + created + password)).
    let nonce = Data([1, 2, 3, 4])
    let created = "2023-11-14T22:13:20Z"
    let expected = SHA1.hash(Data([1, 2, 3, 4]) + Data(created.utf8) + Data("secret".utf8))
        .base64EncodedString()
    t.equal(ONVIFClient.passwordDigest(nonce: nonce, created: created, password: "secret"),
            expected, "ONVIF: PasswordDigest")

    // Пароль влияет на дайджест, метка времени тоже.
    t.check(ONVIFClient.passwordDigest(nonce: nonce, created: created, password: "other") != expected,
            "ONVIF: другой пароль → другой дайджест")
    t.check(ONVIFClient.passwordDigest(nonce: nonce, created: "2023-11-14T22:13:21Z", password: "secret") != expected,
            "ONVIF: другая метка → другой дайджест")

    // Экранирование не должно ломать SOAP.
    t.equal(escapeXML("a&b<c>d\"e'f"), "a&amp;b&lt;c&gt;d&quot;e&apos;f", "ONVIF: экранирование XML")
}

// MARK: - Клиент против фейкового сервера

func testONVIFClient() throws {
    let server = try FakeONVIFServer()
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "secret", timeout: 5)

    let info = try client.deviceInformation()
    t.equal(info.manufacturer, "Dahua", "ONVIF: производитель")
    t.equal(info.model, "IPC-HDW2231T", "ONVIF: модель")
    t.equal(info.firmware, "2.820.0000", "ONVIF: прошивка")
    t.equal(info.serialNumber, "SN-0042", "ONVIF: серийный номер")
    t.equal(info.displayName, "Dahua IPC-HDW2231T", "ONVIF: подпись устройства")

    let profiles = try client.profiles()
    t.equal(profiles.count, 3, "ONVIF: три профиля")
    t.equal(profiles.first?.token, "Profile_Main", "ONVIF: токен профиля")
    t.equal(profiles.first?.name, "Main", "ONVIF: имя профиля")
    t.equal(profiles.first?.width, 1920, "ONVIF: ширина")
    t.equal(profiles.first?.height, 1080, "ONVIF: высота")
    t.equal(profiles.first?.encoding, "H264", "ONVIF: кодек")
    t.equal(profiles.first?.displayName, "Main — 1920×1080 (H264)", "ONVIF: подпись профиля")
    t.equal(profiles.last?.encoding, "H265", "ONVIF: кодек третьего профиля (числом) → H265")
    t.equal(profiles.last?.displayName, "Uniview — 2560×1440 (H265)", "ONVIF: числовой кодек в подписи")

    let uri = try client.streamURI(profileToken: "Profile_Main")
    t.equal(uri, "rtsp://127.0.0.1:554/cam/realmonitor?channel=1&subtype=0",
            "ONVIF: адрес потока, &amp; раскодирован")

    // Все запросы внутрь шли на медиаслужбу из GetCapabilities.
    let requests = server.recordedRequests
    t.check(requests.contains { $0.contains("POST /onvif/media_service") },
            "ONVIF: медиазапросы ушли на адрес из GetCapabilities")
    t.check(requests.contains { $0.contains("POST /onvif/device_service") },
            "ONVIF: запросы устройства — на device_service")

    // Заголовок WS-Security собран с дайджестом, а не с паролем в открытом виде.
    let firstDevice = requests.first { $0.contains("GetDeviceInformation") } ?? ""
    t.check(firstDevice.contains("PasswordDigest"), "ONVIF: используется PasswordDigest")
    t.check(!firstDevice.contains(">secret<"), "ONVIF: пароль не уходит в открытом виде")

    // Проверим сам дайджест: он должен сходиться с nonce+created+паролем.
    if let node = XMLTree.parse(Data(FakeONVIFServer.httpBody(firstDevice).utf8)),
       let nonceText = node.value("Nonce"), let created = node.value("Created"),
       let digestBase64 = node.first(named: "Password")?.text,
       let nonceData = Data(base64Encoded: nonceText) {
        let expected = SHA1.hash(nonceData + Data(created.utf8) + Data("secret".utf8)).base64EncodedString()
        t.equal(digestBase64, expected, "ONVIF: дайджест сходится с nonce, created и паролем")
    } else {
        t.fail("ONVIF: не удалось разобрать WS-Security из запроса")
    }
}

func testONVIFHttpsOnlyIsNotAuthFailure() throws {
    // Hikvision с включённым «только HTTPS» отвечает 403 и текстом про HTTPS.
    // Это не отказ в пароле: клиент должен сказать, что нужен TLS.
    let server = try FakeONVIFServer(httpsOnly: true)
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "secret", timeout: 5)

    do {
        _ = try client.deviceInformation()
        t.fail("ONVIF: камера «только HTTPS» должна давать httpsRequired")
    } catch let error as RTSPError {
        t.equal(error, .httpsRequired, "ONVIF: 403 «HTTPS mode» → httpsRequired, а не отказ в пароле")
        t.check(error.errorDescription?.contains("HTTPS") == true,
                "ONVIF: текст ошибки объясняет HTTPS",
                error.errorDescription ?? "")
    } catch {
        t.fail("ONVIF: неожиданная ошибка", "\(error)")
    }
}

func testONVIFRetryWithPlainPassword() throws {
    // Первый запрос сервер отвергает — клиент должен повторить с паролем явно.
    let server = try FakeONVIFServer(rejectionsLeft: 1)
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "secret", timeout: 5)

    let info = try client.deviceInformation()
    t.equal(info.model, "IPC-HDW2231T", "ONVIF: после 401 запрос повторён и прошёл")

    let requests = server.recordedRequests.filter { $0.contains("GetDeviceInformation") }
    t.equal(requests.count, 2, "ONVIF: было ровно две попытки")
    t.check(requests.first?.contains("PasswordDigest") == true, "ONVIF: первая попытка — с дайджестом")
    t.check(requests.last?.contains(">secret<") == true, "ONVIF: вторая попытка — с открытым паролем")
}

func testONVIFWrongPassword() throws {
    // Dahua NVR на неверный пароль отвечает 400 «Sender not Authorized».
    // Для человека это «неверный пароль», а не внутренняя ошибка сервера.
    let server = try FakeONVIFServer(alwaysNotAuthorized: true)
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "wrong", timeout: 5)

    do {
        _ = try client.deviceInformation()
        t.fail("ONVIF: неверный пароль должен давать ошибку входа")
    } catch let error as RTSPError {
        t.equal(error, .authenticationFailed, "ONVIF: 400 «Sender not Authorized» → неверный пароль")
        t.equal(error.errorDescription, "Неверный логин или пароль", "ONVIF: понятный текст ошибки")
    } catch {
        t.fail("ONVIF: неверный пароль дал не тот тип ошибки", "\(error)")
    }
}

// MARK: - 503 и экономия запросов

func testONVIFBusyRetry() throws {
    // Первый ответ — 503 «все сеансы заняты». Клиент должен подождать и повторить.
    let server = try FakeONVIFServer(busyLeft: 1)
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "secret", timeout: 5)

    let info = try client.deviceInformation()
    t.equal(info.model, "IPC-HDW2231T", "ONVIF: после 503 запрос повторён и прошёл")

    let requests = server.recordedRequests.filter { $0.contains("GetDeviceInformation") }
    t.equal(requests.count, 2, "ONVIF: 503 → ровно один повтор")
}

func testONVIFBusyGivesClearError() throws {
    // Если 503 не рассосался, человек должен увидеть объяснение, а не голый код.
    let server = try FakeONVIFServer(busyLeft: 100)
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "secret", timeout: 5)

    do {
        _ = try client.deviceInformation()
        t.fail("ONVIF: устойчивый 503 должен давать ошибку")
    } catch let error as RTSPError {
        let text = error.errorDescription ?? ""
        t.check(text.contains("503"), "ONVIF: в тексте ошибки есть код 503", text)
        t.check(text.contains("занят"), "ONVIF: ошибка объясняет причину", text)
    } catch {
        t.fail("ONVIF: устойчивый 503 дал не тот тип ошибки", "\(error)")
    }
}

func testONVIFCapabilitiesCached() throws {
    // Адрес медиаслужбы запрашивается один раз на клиента, а не перед каждым запросом:
    // каждый лишний HTTP-сеанс приближает камеру к 503.
    let server = try FakeONVIFServer()
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "secret", timeout: 5)

    _ = try client.profiles()
    _ = try client.streamURI(profileToken: "Profile_Main")
    _ = try client.profiles()

    let capabilities = server.recordedRequests.filter { $0.contains("GetCapabilities") }
    t.equal(capabilities.count, 1, "ONVIF: GetCapabilities — ровно один раз")
}

func testONVIFRemembersPlainAuth() throws {
    // Сервер один раз отверг дайджест. После успеха с открытым паролем клиент
    // должен ходить только так — без лишнего запроса на каждую операцию.
    let server = try FakeONVIFServer(rejectionsLeft: 1)
    server.start()
    defer { server.stop() }

    let client = ONVIFClient(host: "127.0.0.1", port: Int(server.port),
                             username: "admin", password: "secret", timeout: 5)

    _ = try client.deviceInformation() // 2 запроса: дайджест → отказ → открытый пароль
    _ = try client.deviceInformation() // должен быть 1 запрос

    let requests = server.recordedRequests
    t.equal(requests.count, 3, "ONVIF: повторный запрос — одним обращением")
    t.check(requests.last?.contains(">secret<") == true,
            "ONVIF: запомнен открытый пароль, дайджест больше не пробуется")
}

// MARK: - Адрес потока в модели камеры

func testONVIFProfileSelection() {
    let main = ONVIFProfile(token: "Profile_Main", name: "Main", width: 1920, height: 1080, encoding: "H264")
    let sub = ONVIFProfile(token: "Profile_Sub", name: "Sub", width: 640, height: 480, encoding: "H264")

    // Пустой список — выбирать нечего.
    t.check(ONVIFProfileSelection.choose(preferred: nil, from: []) == nil, "Выбор потока: пустой список → nil")
    t.check(ONVIFProfileSelection.choose(preferred: "Profile_Main", from: []) == nil,
            "Выбор потока: пустой список и сохранённый профиль → всё равно nil")

    // Сохранённый профиль на камере остался — берём его, даже если он не первый.
    t.equal(ONVIFProfileSelection.choose(preferred: "Profile_Sub", from: [main, sub]), "Profile_Sub",
            "Выбор потока: сохранённый профиль важнее первого")
    t.equal(ONVIFProfileSelection.choose(preferred: "Profile_Main", from: [main, sub]), "Profile_Main",
            "Выбор потока: сохранённый главный поток")

    // Профиль удалили на камере — без падения берём первый.
    t.equal(ONVIFProfileSelection.choose(preferred: "Удалённый", from: [main, sub]), "Profile_Main",
            "Выбор потока: исчезнувший профиль → первый")

    // Ничего не сохранено — первый.
    t.equal(ONVIFProfileSelection.choose(preferred: nil, from: [main, sub]), "Profile_Main",
            "Выбор потока: без сохранения → первый")

    // Один профиль — он же и первый.
    t.equal(ONVIFProfileSelection.choose(preferred: nil, from: [sub]), "Profile_Sub",
            "Выбор потока: единственный профиль")
}

func testCameraStreamOverride() {
    var camera = Camera(host: "192.168.1.64", port: 554, channel: 1, subtype: 1)
    t.equal(camera.streamHost, "192.168.1.64", "Камера: без адреса ONVIF — обычный хост")
    t.equal(camera.streamRequestURI, "/cam/realmonitor?channel=1&subtype=1", "Камера: без адреса ONVIF — обычный путь")
    t.check(camera.displayURL.hasPrefix("rtsp://admin@192.168.1.64"), "Камера: displayURL без ONVIF")

    camera.streamURIOverride = "rtsp://192.168.1.64:554/live/main?token=42"
    t.equal(camera.streamHost, "192.168.1.64", "Камера: хост из адреса ONVIF")
    t.equal(camera.streamPort, 554, "Камера: порт из адреса ONVIF")
    t.equal(camera.streamRequestURI, "/live/main?token=42", "Камера: путь из адреса ONVIF")
    t.check(camera.isConfigured, "Камера: с адресом ONVIF считается настроенной")
    t.equal(camera.displayURL, "rtsp://192.168.1.64:554/live/main?token=42",
            "Камера: displayURL показывает адрес ONVIF")

    // Несъедобный адрес игнорируется — остаются обычные поля.
    camera.streamURIOverride = "не адрес"
    t.equal(camera.streamHost, "192.168.1.64", "Камера: мусорный адрес не ломает хост")
    t.equal(camera.streamRequestURI, "/cam/realmonitor?channel=1&subtype=1",
            "Камера: мусорный адрес не ломает путь")

    // Пробелы схлопываются в nil.
    camera.streamURIOverride = "   "
    camera.sanitize()
    t.check(camera.streamURIOverride == nil, "Камера: пустой адрес ONVIF → nil")

    // Пустые поля «хост» заполняются из адреса ONVIF.
    var discovered = Camera()
    discovered.streamURIOverride = "rtsp://10.0.0.7:8554/stream1"
    discovered.sanitize()
    t.equal(discovered.host, "10.0.0.7", "Камера: хост подставлен из адреса ONVIF")
    t.equal(discovered.port, 8554, "Камера: порт подставлен из адреса ONVIF")
    t.equal(discovered.name, "Камера", "Камера: имя по умолчанию не затирается")

    // Кодирование и учётные данные внутри адреса доходят до камеры как есть.
    var encoded = Camera()
    encoded.streamURIOverride = "rtsp://admin:pa%20ss@192.168.1.90:554/cam%20one/main"
    t.equal(encoded.streamHost, "192.168.1.90", "Камера: хост с учётными данными в адресе")
    t.equal(encoded.streamRequestURI, "/cam%20one/main", "Камера: процентное кодирование сохранено")

    // Codable: старый cameras.json без поля читается, новое поле переживает круг.
    var withOverride = Camera(host: "1.2.3.4")
    withOverride.streamURIOverride = "rtsp://1.2.3.4/live"
    let encodedData = try? JSONEncoder().encode(withOverride)
    let decoded = encodedData.flatMap { try? JSONDecoder().decode(Camera.self, from: $0) }
    t.equal(decoded?.streamURIOverride, "rtsp://1.2.3.4/live", "Камера: адрес ONVIF переживает Codable")

    let legacy = Data(#"{"id":"6F0B6E64-1111-2222-3333-444455556666","name":"Старая","host":"5.6.7.8","port":554,"username":"admin","path":"/cam/realmonitor","channel":1,"subtype":1,"useTCP":true}"#.utf8)
    let oldCamera = try? JSONDecoder().decode(Camera.self, from: legacy)
    t.check(oldCamera?.streamURIOverride == nil, "Камера: старый JSON без адреса ONVIF читается")
    t.equal(oldCamera?.streamRequestURI, "/cam/realmonitor?channel=1&subtype=1",
            "Камера: старый JSON — обычный путь")
}
