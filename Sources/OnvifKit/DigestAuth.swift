import Foundation

/// Разобранный вызов `WWW-Authenticate: Digest ...`.
public struct DigestChallenge: Equatable {
    public var realm: String
    public var nonce: String
    public var opaque: String?
    public var qop: [String]
    public var algorithm: String
    public var stale: Bool

    public init(realm: String, nonce: String, opaque: String? = nil, qop: [String] = [], algorithm: String = "MD5", stale: Bool = false) {
        self.realm = realm
        self.nonce = nonce
        self.opaque = opaque
        self.qop = qop
        self.algorithm = algorithm
        self.stale = stale
    }

    /// Разбирает `Digest realm="IP Camera", nonce="...", qop="auth"`.
    /// Возвращает `nil`, если это не Digest-вызов (Basic и прочее мы не поддерживаем).
    public init?(headerValue: String) {
        let trimmed = headerValue.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("digest") else { return nil }

        var rest = trimmed.dropFirst("digest".count)
        rest = rest.drop(while: { $0 == " " || $0 == "\t" })

        let params = DigestChallenge.parseParameters(String(rest))
        guard let realm = params["realm"], let nonce = params["nonce"] else { return nil }

        self.realm = realm
        self.nonce = nonce
        self.opaque = params["opaque"]
        self.algorithm = params["algorithm"] ?? "MD5"
        self.stale = (params["stale"]?.lowercased() == "true")
        self.qop = (params["qop"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// Делит строку параметров по запятым, не заглядывая внутрь кавычек.
    /// Dahua любит отдавать `qop="auth,auth-int"` — наивный split по запятой это ломает.
    static func parseParameters(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var current = ""
        var inQuotes = false
        var pieces: [String] = []

        for character in raw {
            switch character {
            case "\"":
                inQuotes.toggle()
                current.append(character)
            case "," where !inQuotes:
                pieces.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            pieces.append(current)
        }

        for piece in pieces {
            guard let equals = piece.firstIndex(of: "=") else { continue }
            let key = piece[piece.startIndex..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var value = piece[piece.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }
}

/// Считает заголовок `Authorization` для Digest-аутентификации.
public struct DigestAuth: Equatable {
    public let username: String
    public let password: String
    public let challenge: DigestChallenge
    public let cnonce: String
    private var nonceCount: UInt32 = 0

    public init(username: String, password: String, challenge: DigestChallenge, cnonce: String = "") {
        self.username = username
        self.password = password
        self.challenge = challenge
        self.cnonce = cnonce
    }

    /// Заголовок для конкретного запроса. Digest считается от метода и URI,
    /// поэтому кэшировать его между разными запросами нельзя — только nc.
    public mutating func authorizationHeader(method: String, uri: String) -> String {
        nonceCount += 1
        let nc = String(format: "%08x", nonceCount)
        let usesQopAuth = challenge.qop.contains("auth")

        var ha1 = MD5.hex("\(username):\(challenge.realm):\(password)")
        if challenge.algorithm.lowercased().hasPrefix("md5-sess") {
            ha1 = MD5.hex("\(ha1):\(challenge.nonce):\(cnonce)")
        }
        let ha2 = MD5.hex("\(method):\(uri)")

        let response: String
        if usesQopAuth {
            response = MD5.hex("\(ha1):\(challenge.nonce):\(nc):\(cnonce):auth:\(ha2)")
        } else {
            response = MD5.hex("\(ha1):\(challenge.nonce):\(ha2)")
        }

        var fields = [
            "username=\"\(username)\"",
            "realm=\"\(challenge.realm)\"",
            "nonce=\"\(challenge.nonce)\"",
            "uri=\"\(uri)\"",
        ]
        if challenge.algorithm.lowercased() != "md5" {
            fields.append("algorithm=\(challenge.algorithm)")
        }
        if usesQopAuth {
            fields.append("qop=auth")
            fields.append("nc=\(nc)")
            fields.append("cnonce=\"\(cnonce)\"")
        }
        if let opaque = challenge.opaque {
            fields.append("opaque=\"\(opaque)\"")
        }
        fields.append("response=\"\(response)\"")
        return "Digest " + fields.joined(separator: ", ")
    }
}
