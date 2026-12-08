import Darwin
import Foundation

/// Найденная в сети камера.
public struct DiscoveredDevice: Equatable, Identifiable {
    public var id: String { address }
    /// Адрес службы устройства, например `http://192.168.1.64/onvif/device_service`.
    public var address: String
    /// Имя из `Scopes` (`onvif://www.onvif.org/name/...`), если камера его сообщила.
    public var name: String
    public var hardware: String
    /// IP, с которого пришёл ответ — запасной вариант, если в XAddrs мусор.
    public var host: String

    public var displayName: String {
        if !name.isEmpty { return name }
        if !hardware.isEmpty { return hardware }
        return host
    }

    /// Подпись в списке найденных: имя и IP рядом, чтобы две одинаково названные
    /// камеры можно было различить. Если имени нет — остаётся только IP.
    public var pickerLabel: String {
        let label = displayName
        guard !host.isEmpty, label != host else { return label }
        return "\(label) — \(host)"
    }

    /// Хост в виде, пригодном для сравнения: без схемы, порта и регистра.
    public var normalizedHost: String { Self.normalize(host) }

    /// Приводит адрес или голый IP к одному виду: `http://192.168.1.64:80/` → `192.168.1.64`.
    public static func normalize(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        let withScheme = value.contains("://") ? value : "http://" + value
        if let host = URL(string: withScheme)?.host { return host.lowercased() }
        return value.lowercased()
    }

    /// Камера с таким же адресом уже есть в списке сохранённых.
    /// Сравнение по IP: схема, порт и регистр не мешают.
    public func isListed(in hosts: Set<String>) -> Bool {
        let mine = normalizedHost
        guard !mine.isEmpty else { return false }
        return hosts.contains { Self.normalize($0) == mine }
    }

    /// Схема службы устройства. Часть NVR (в частности Dahua) публикует только https.
    public var scheme: String {
        address.lowercased().hasPrefix("https://") ? "https" : "http"
    }

    /// Порт службы устройства из XAddr.
    public var servicePort: Int {
        URL(string: address)?.port ?? ONVIFClient.defaultPort(for: scheme)
    }
}

/// Обнаружение камер в локальной сети по WS-Discovery (UDP multicast).
///
/// Камеры, у которых ONVIF включён, отвечают на широковещательный запрос своим
/// адресом службы. Это единственный способ узнать адрес камеры, не вводя его руками.
public enum WSDiscovery {
    static let multicastGroup = "239.255.255.250"
    static let port: UInt16 = 3702

    public static func discover(
        timeout: TimeInterval = 2,
        interfaceAddress: String? = nil
    ) -> [DiscoveredDevice] {
        guard let fd = makeProbeSocket(interfaceAddress: interfaceAddress) else { return [] }
        defer { Darwin.close(fd) }

        let probe = probeMessage()
        probe.withUnsafeBytes { raw in
            var destination = sockaddr_in()
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_port = port.bigEndian
            destination.sin_addr.s_addr = inet_addr(multicastGroup)

            _ = withUnsafePointer(to: &destination) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var found: [String: DiscoveredDevice] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 65535)

        while Date() < deadline {
            var descriptorSet = fd_set()
            fdZero(&descriptorSet)
            fdSet(fd, &descriptorSet)
            var wait = timeval(tv_sec: 0, tv_usec: 200_000)

            let ready = select(fd + 1, &descriptorSet, nil, nil, &wait)
            if ready <= 0 { continue }

            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &senderLength)
                }
            }
            guard received > 0 else { continue }

            let senderHost = String(cString: inet_ntoa(sender.sin_addr))
            let data = Data(buffer[0..<received])
            for device in parseProbeMatches(data, senderHost: senderHost) {
                found[device.address] = device
            }
        }

        return found.values.sorted { $0.host < $1.host }
    }

    private static func makeProbeSocket(interfaceAddress: String?) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // Не блокируемся: таймауты держим через select().
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var ttl: UInt8 = 4
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        if let interfaceAddress {
            var address = in_addr()
            inet_pton(AF_INET, interfaceAddress, &address)
            if address.s_addr != 0 {
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &address, socklen_t(MemoryLayout<in_addr>.size))
            }
        }

        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        local.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    static func probeMessage() -> Data {
        let uuid = UUID().uuidString
        let text = """
        <?xml version="1.0" encoding="UTF-8"?>
        <e:Envelope xmlns:e="http://www.w3.org/2003/05/soap-envelope" \
        xmlns:w="http://schemas.xmlsoap.org/ws/2004/08/addressing" \
        xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery" \
        xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
          <e:Header>
            <w:MessageID>uuid:\(uuid)</w:MessageID>
            <w:To e:mustUnderstand="true">urn:schemas-xmlsoap-org:ws:2005:04:discovery</w:To>
            <w:Action e:mustUnderstand="true">http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</w:Action>
          </e:Header>
          <e:Body>
            <d:Probe>
              <d:Types>dn:NetworkVideoTransmitter</d:Types>
            </d:Probe>
          </e:Body>
        </e:Envelope>
        """
        return Data(text.utf8)
    }

    static func parseProbeMatches(_ data: Data, senderHost: String) -> [DiscoveredDevice] {
        guard let tree = XMLTree.parse(data) else { return [] }

        var devices: [DiscoveredDevice] = []
        for match in tree.descendants(named: "ProbeMatch") {
            let addresses = (match.value("XAddrs") ?? "")
                .split(whereSeparator: { $0 == " " || $0 == "\n" })
                .map(String.init)
            let scopes = (match.value("Scopes") ?? "")
                .split(whereSeparator: { $0 == " " || $0 == "\n" })
                .map(String.init)

            var name = ""
            var hardware = ""
            for scope in scopes {
                if let value = scopeValue(scope, key: "name") { name = value }
                if let value = scopeValue(scope, key: "hardware") { hardware = value }
            }

            // Берём первый XAddr — он и есть служба устройства.
            guard let first = addresses.first(where: { $0.hasPrefix("http://") }) ?? addresses.first else {
                continue
            }
            devices.append(DiscoveredDevice(
                address: first,
                name: decodeScope(name),
                hardware: decodeScope(hardware),
                host: hostFromAddress(first) ?? senderHost
            ))
        }
        return devices
    }

    private static func scopeValue(_ scope: String, key: String) -> String? {
        // onvif://www.onvif.org/name/My%20Camera — ищем последний сегмент после «/name/».
        guard let range = scope.range(of: "/\(key)/", options: .backwards) else { return nil }
        return String(scope[range.upperBound...]).nonEmpty
    }

    private static func decodeScope(_ value: String) -> String {
        value.removingPercentEncoding ?? value
    }

    static func hostFromAddress(_ address: String) -> String? {
        URL(string: address)?.host
    }
}

// MARK: - fd_set для select()

private func fdZero(_ set: inout fd_set) {
    withUnsafeMutablePointer(to: &set.fds_bits) { pointer in
        pointer.withMemoryRebound(to: Int32.self, capacity: 32) { bits in
            for index in 0..<32 { bits[index] = 0 }
        }
    }
}

private func fdSet(_ fd: Int32, _ set: inout fd_set) {
    let index = Int(fd) / 32
    let bit = Int32(1) << (Int(fd) % 32)
    withUnsafeMutablePointer(to: &set.fds_bits) { pointer in
        pointer.withMemoryRebound(to: Int32.self, capacity: 32) { bits in
            bits[index] |= bit
        }
    }
}
