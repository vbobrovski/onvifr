import Foundation

/// Текстовое сообщение RTSP (запрос или ответ).
public struct RTSPMessage {
    /// Метод для запроса, `nil` для ответа.
    public let method: String?
    /// URI для запроса.
    public let uri: String?
    /// Код ответа, `nil` для запроса.
    public let statusCode: Int?
    public let reason: String?
    /// Все заголовки по порядку. Ключи в нижнем регистре — в RTSP регистр не фиксирован.
    public let headerList: [(name: String, value: String)]
    public let body: Data

    public init(
        method: String? = nil,
        uri: String? = nil,
        statusCode: Int? = nil,
        reason: String? = nil,
        headers: [(String, String)] = [],
        body: Data = Data()
    ) {
        self.method = method
        self.uri = uri
        self.statusCode = statusCode
        self.reason = reason
        self.headerList = headers.map { (name: $0.0.lowercased(), value: $0.1) }
        self.body = body
    }

    /// Значение заголовка; при повторах выигрывает последний.
    public func header(_ name: String) -> String? {
        let key = name.lowercased()
        return headerList.last { $0.name == key }?.value
    }

    public var headers: [String: String] {
        var result: [String: String] = [:]
        for header in headerList {
            result[header.name] = header.value
        }
        return result
    }

    public var bodyText: String {
        String(data: body, encoding: .utf8) ?? String(data: body, encoding: .isoLatin1) ?? ""
    }

    /// Dahua и live555 умеют отдавать несколько `WWW-Authenticate` подряд.
    public var authenticateChallenges: [String] {
        headerList.filter { $0.name.hasPrefix("www-authenticate") }.map { $0.value }
    }
}

/// Сборка и разбор RTSP-сообщений.
enum RTSPWire {
    static func request(
        method: String,
        uri: String,
        cseq: Int,
        headers: [(String, String)] = [],
        authorization: String? = nil
    ) -> Data {
        var lines = ["\(method) \(uri) RTSP/1.0", "CSeq: \(cseq)"]
        if let authorization {
            lines.append("Authorization: \(authorization)")
        }
        for (name, value) in headers {
            lines.append("\(name): \(value)")
        }
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    /// Разбирает один текстовый блок RTSP. Тело вырезается вызывающим кодом по `Content-Length`.
    static func parse(head: String, body: Data) -> RTSPMessage? {
        let lines = head.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        guard let statusLine = lines.first else { return nil }

        var headers: [(String, String)] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers.append((name, value))
            }
        }

        if statusLine.hasPrefix("RTSP/") {
            let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2, let code = Int(parts[1]) else { return nil }
            let reason = parts.count > 2 ? String(parts[2]) : ""
            return RTSPMessage(statusCode: code, reason: reason, headers: headers, body: body)
        }

        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3 else { return nil }
        return RTSPMessage(method: String(parts[0]), uri: String(parts[1]), headers: headers, body: body)
    }
}
