import Foundation

/// Один кусок данных от сервера: либо текстовый ответ RTSP, либо
/// вставленный в поток RTP-пакет (`$\x00\x01\x08\x00...`).
enum RTSPIncoming {
    case response(RTSPMessage)
    case interleaved(channel: UInt8, payload: Data)
}

/// Разбирает байтовый поток RTSP в сообщения.
///
/// RTSP поверх TCP «интерливит» RTP прямо в тот же сокет, обрамляя каждый пакет
/// символом `$`, номером канала (1 байт) и длиной (2 байта, big-endian).
/// Обычный текстовый ответ заканчивается пустой строкой, а если есть тело —
/// ровно `Content-Length` байт после неё.
struct RTSPStreamParser {
    private var buffer = Data()

    mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    /// Возвращает следующее сообщение или `nil`, если данных ещё не хватает.
    mutating func next() -> RTSPIncoming? {
        while !buffer.isEmpty {
            if buffer[buffer.startIndex] == UInt8(ascii: "$") {
                guard buffer.count >= 4 else { return nil }
                let base = buffer.startIndex
                let channel = buffer[base + 1]
                let length = Int(buffer[base + 2]) << 8 | Int(buffer[base + 3])
                let total = 4 + length
                guard buffer.count >= total else { return nil }
                let start = buffer.index(base, offsetBy: 4)
                let end = buffer.index(start, offsetBy: length)
                let payload = Data(buffer[start..<end])
                buffer.removeFirst(total)
                return .interleaved(channel: channel, payload: payload)
            }

            guard let headerEndRange = buffer.range(of: RTSPDelimiters.headerEnd) else {
                return nil
            }
            let headLength = buffer.distance(from: buffer.startIndex, to: headerEndRange.lowerBound)
            let head = String(decoding: buffer[buffer.startIndex..<headerEndRange.lowerBound], as: UTF8.self)

            var contentLength = 0
            for line in head.components(separatedBy: "\r\n") {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                }
            }

            let bodyStart = headerEndRange.upperBound
            let bodyAvailable = buffer.distance(from: bodyStart, to: buffer.endIndex)

            let headerBytes = headLength + RTSPDelimiters.headerEnd.count

            // Длины тела не бывает отрицательной, а больше `maxBodyBytes` она
            // для RTSP не встречается — значит, заголовок битый. Выбрасываем
            // только его: тело резать по такому числу нельзя, индекс ушёл бы
            // за границы буфера и уронил процесс фатальной ошибкой
            // («Range requires lowerBound <= upperBound»).
            // Нулевая длина — это законный ответ без тела (OPTIONS, PLAY),
            // его разбираем как обычно.
            if contentLength < 0 || contentLength > Self.maxBodyBytes {
                buffer.removeFirst(headerBytes)
                continue
            }

            guard bodyAvailable >= contentLength else { return nil }

            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
            let body = Data(buffer[bodyStart..<bodyEnd])
            buffer.removeFirst(headerBytes + contentLength)
            if let message = RTSPWire.parse(head: head, body: body) {
                return .response(message)
            }
            // Мусор вместо заголовка — блок уже выброшен, идём дальше.
        }
        return nil
    }
}

/// Ограничение на тело ответа: настоящий SDP — единицы килобайт.
/// Ответ, обещающий гигабайты, разбирать нельзя — иначе буфер растёт без предела.
extension RTSPStreamParser {
    static let maxBodyBytes = 1 << 20
}

enum RTSPDelimiters {
    static let headerEnd = Data([0x0d, 0x0a, 0x0d, 0x0a])
}
