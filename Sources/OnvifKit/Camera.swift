import Foundation

/// Одна камера/канал регистратора.
///
/// Пароль сюда намеренно не входит — он живёт в Keychain (см. `PasswordStore`),
/// чтобы не расползаться по JSON в `Application Support`.
public struct Camera: Identifiable, Codable, Hashable {
    public static let defaultPath = "/cam/realmonitor"

    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var path: String
    public var channel: Int
    /// 0 — основной поток, 1 — субпоток (меньше битрейт и разрешение).
    public var subtype: Int
    /// RTP поверх TCP (interleaved). Практически всегда нужен: проходит через NAT и Wi-Fi.
    public var useTCP: Bool
    /// Готовый RTSP-адрес, найденный через ONVIF. Если он задан, поля
    /// `host`/`port`/`path` только показываются, но не участвуют в подключении:
    /// некоторые регистраторы отдают нестандартные пути, которые не угадать.
    public var streamURIOverride: String?
    /// Профиль потока, выбранный на камере через ONVIF. По нему при открытии
    /// настроек восстанавливается список потоков с отметкой на текущем.
    public var onvif: ONVIFSelection?

    public init(
        id: UUID = UUID(),
        name: String = "Камера",
        host: String = "",
        port: Int = 554,
        username: String = "admin",
        path: String = Camera.defaultPath,
        channel: Int = 1,
        subtype: Int = 1,
        useTCP: Bool = true,
        streamURIOverride: String? = nil,
        onvif: ONVIFSelection? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.path = path
        self.channel = channel
        self.subtype = subtype
        self.useTCP = useTCP
        self.streamURIOverride = streamURIOverride
        self.onvif = onvif
    }

    /// Путь запроса вместе с параметрами канала — то, что уходит в DESCRIBE.
    public var requestURI: String {
        let base = path.hasPrefix("/") ? path : "/" + path
        let separator = base.contains("?") ? "&" : "?"
        return "\(base)\(separator)channel=\(channel)&subtype=\(subtype)"
    }

    // MARK: - Фактическая точка подключения

    /// Разобранный адрес ONVIF: (хост, порт, путь с query). `nil`, если адреса нет.
    /// Берём сырой путь из строки, а не из `URL.path`: процентное кодирование
    /// (`%20` и т.п.) должно дойти до камеры нетронутым.
    private var overrideEndpoint: (host: String, port: Int, requestURI: String)? {
        guard let raw = streamURIOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw), let host = url.host, !host.isEmpty else {
            return nil
        }

        // Отрезаем «rtsp://user:pass@host:554», путь берём из остатка строки
        // без перекодирования.
        var rest = raw
        if let scheme = rest.range(of: "://") {
            rest = String(rest[scheme.upperBound...])
        }
        if let slash = rest.firstIndex(of: "/") {
            rest = String(rest[slash...])
        } else {
            rest = "/"
        }
        if rest.hasPrefix("?") { rest = "/" + rest }

        return (host, url.port ?? 554, rest)
    }

    /// Хост, к которому реально подключаемся.
    public var streamHost: String { overrideEndpoint?.host ?? host }

    /// Порт, к которому реально подключаемся.
    public var streamPort: Int { overrideEndpoint?.port ?? port }

    /// URI запроса, который реально уходит в DESCRIBE.
    public var streamRequestURI: String { overrideEndpoint?.requestURI ?? requestURI }

    /// Значение заголовка `Host`. Порт 554 по умолчанию опускаем, как это делает ffmpeg.
    public var hostHeader: String {
        let endpointHost = streamHost
        let endpointPort = streamPort
        return endpointPort == 554 ? endpointHost : "\(endpointHost):\(endpointPort)"
    }

    /// Полный rtsp:// URL без пароля — для логов и подсказок в интерфейсе.
    public var displayURL: String {
        var user = username
        if !user.isEmpty {
            user += "@"
        }
        if let raw = streamURIOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        return "rtsp://\(user)\(hostHeader)\(streamRequestURI)"
    }

    public var isConfigured: Bool {
        if overrideEndpoint != nil { return true }
        return !host.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(port)
    }

    /// Приводит ввод пользователя к виду, пригодному для подключения:
    /// убирает `rtsp://`, слэш на конце, пробелы, вытаскивает порт из поля «хост».
    public mutating func sanitize() {
        var rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["rtsp://", "rtsps://", "http://"] where rawHost.lowercased().hasPrefix(prefix) {
            rawHost = String(rawHost.dropFirst(prefix.count))
        }
        if let at = rawHost.lastIndex(of: "@") {
            rawHost = String(rawHost[rawHost.index(after: at)...])
        }
        rawHost = rawHost.split(separator: "/").first.map(String.init) ?? rawHost

        // «192.168.1.64:554» — порт забираем в поле порта. IPv6 [::1]:554 не трогаем.
        if !rawHost.hasPrefix("["), let colon = rawHost.lastIndex(of: ":"),
           let portFromHost = Int(rawHost[rawHost.index(after: colon)...]) {
            rawHost = String(rawHost[rawHost.startIndex..<colon])
            port = portFromHost
        }
        host = rawHost.trimmingCharacters(in: .whitespaces)

        streamURIOverride = streamURIOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let override = streamURIOverride, override.isEmpty {
            streamURIOverride = nil
        }

        // Выбор профиля ONVIF без адреса службы или без токена бесполезен —
        // лучше не показывать в настройках недособранную камеру.
        onvif?.sanitize()
        if let selection = onvif, selection.isEmpty {
            onvif = nil
        }
        // Адрес от ONVIF сам содержит хост — если поля «хост» пусты, заполняем их
        // из адреса, чтобы интерфейс не выглядел недонастроенным.
        if host.isEmpty, let endpoint = overrideEndpoint {
            host = endpoint.host
            port = endpoint.port
        }

        path = path.trimmingCharacters(in: .whitespaces)
        if path.isEmpty {
            path = Camera.defaultPath
        }
        if !path.hasPrefix("/") {
            path = "/" + path
        }
        channel = max(1, channel)
        subtype = max(0, subtype)
        username = username.trimmingCharacters(in: .whitespaces)
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            name = streamHost
        }
    }
}
