import Foundation

/// Разобранный RTP-пакет (RFC 3550).
public struct RTPPacket: Equatable {
    public let payloadType: Int
    public let marker: Bool
    public let sequenceNumber: UInt16
    public let timestamp: UInt32
    public let ssrc: UInt32
    public let payload: Data

    public init?(_ data: Data) {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] >> 6 == 2 else { return nil }

        let padding = (bytes[0] & 0x20) != 0
        let hasExtension = (bytes[0] & 0x10) != 0
        let csrcCount = Int(bytes[0] & 0x0f)

        var offset = 12 + csrcCount * 4
        guard bytes.count >= offset else { return nil }

        if hasExtension {
            guard bytes.count >= offset + 4 else { return nil }
            let words = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4 + words * 4
            guard bytes.count >= offset else { return nil }
        }

        var end = bytes.count
        if padding {
            let padLength = Int(bytes[bytes.count - 1])
            guard padLength > 0, end - padLength >= offset else { return nil }
            end -= padLength
        }

        self.payloadType = Int(bytes[1] & 0x7f)
        self.marker = (bytes[1] & 0x80) != 0
        self.sequenceNumber = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        self.timestamp = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        self.ssrc = UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11])
        self.payload = Data(bytes[offset..<end])
    }
}

/// Один кадр (access unit), собранный из RTP-пакетов.
public struct VideoAccessUnit: Equatable {
    /// NAL-юниты кадра в порядке следования. Параметры потока (SPS/PPS/VPS) могут
    /// быть внутри — сборщик `CMSampleBuffer` сам их вытащит.
    public let nalUnits: [Data]
    public let isKeyframe: Bool
    /// Метка времени RTP, тики по `clockRate`.
    public let timestamp: UInt32

    public init(nalUnits: [Data], isKeyframe: Bool, timestamp: UInt32) {
        self.nalUnits = nalUnits
        self.isKeyframe = isKeyframe
        self.timestamp = timestamp
    }
}

/// Собирает RTP-пакеты в кадры: склеивает FU-A фрагменты, распаковывает STAP-A.
/// Класс не потокобезопасен — вызывать с одной очереди.
public final class RTPDepacketizer {
    public let codec: VideoCodec
    private var currentNALUnits: [Data] = []
    private var currentTimestamp: UInt32 = 0
    private var assembling = false
    private var fragment: Data?
    /// Кадры, готовые к выдаче со следующих вызовов.
    /// `consume` отдаёт не больше одного кадра за раз, а за один пакет их
    /// может получиться два: смена метки времени закрывает старый кадр,
    /// а marker закрывает новый. Второй нельзя терять — он ждёт в очереди.
    private var pending: [VideoAccessUnit] = []

    public init(codec: VideoCodec) {
        self.codec = codec
    }

    /// Отдаёт готовый кадр на границе кадра: по флагу marker, либо по смене
    /// метки времени (на случай потерянного маркера).
    public func consume(_ packet: RTPPacket) -> VideoAccessUnit? {
        let ready = pending.isEmpty ? nil : pending.removeFirst()

        if assembling && packet.timestamp != currentTimestamp && !currentNALUnits.isEmpty {
            // Пакет уже из следующего кадра — сначала закрываем накопленное.
            if let closed = takeAccessUnit(timestamp: currentTimestamp) {
                if ready == nil {
                    pending.append(closed)
                } else {
                    // `ready` уже назначен на выдачу — закрытый кадр встаёт первым.
                    pending.insert(closed, at: 0)
                }
            }
        }

        ingest(packet)

        if ready != nil { return ready }
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    private func ingest(_ packet: RTPPacket) {
        if !assembling {
            assembling = true
            currentTimestamp = packet.timestamp
        }

        appendPacket(packet)

        if packet.marker, let finished = takeAccessUnit(timestamp: packet.timestamp) {
            pending.append(finished)
        }
    }

    /// Сбросить недоделанный кадр (разрыв соединения).
    public func reset() {
        currentNALUnits.removeAll()
        fragment = nil
        assembling = false
        pending.removeAll()
    }

    private func takeAccessUnit(timestamp: UInt32) -> VideoAccessUnit? {
        defer {
            currentNALUnits.removeAll(keepingCapacity: true)
            fragment = nil
            assembling = false
        }
        guard !currentNALUnits.isEmpty else { return nil }
        let isKeyframe = currentNALUnits.contains { isKeyframeNAL($0) }
        return VideoAccessUnit(nalUnits: currentNALUnits, isKeyframe: isKeyframe, timestamp: timestamp)
    }

    private func appendPacket(_ packet: RTPPacket) {
        switch codec {
        case .h264: appendH264(packet.payload, marker: packet.marker)
        case .h265: appendH265(packet.payload, marker: packet.marker)
        }
    }

    // MARK: - H.264 (RFC 6184)

    private func appendH264(_ payload: Data, marker: Bool) {
        guard let first = payload.first else { return }
        let nalType = first & 0x1f

        switch nalType {
        case 1...23:
            currentNALUnits.append(payload)
        case 24:
            // STAP-A: 2-байтовые длины подряд
            var offset = 1
            let bytes = [UInt8](payload)
            while offset + 2 <= bytes.count {
                let size = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                offset += 2
                guard size > 0, offset + size <= bytes.count else { break }
                currentNALUnits.append(Data(bytes[offset..<(offset + size)]))
                offset += size
            }
        case 28:
            // FU-A: [indicator][header][далее фрагмент]
            guard payload.count > 2 else { return }
            let bytes = [UInt8](payload)
            let header = bytes[1]
            let isStart = (header & 0x80) != 0
            let isEnd = (header & 0x40) != 0
            let reconstructed = (bytes[0] & 0xe0) | (header & 0x1f)
            let chunk = Data(bytes[2...])

            if isStart {
                fragment = Data([reconstructed])
                fragment?.append(chunk)
            } else if fragment != nil {
                fragment?.append(chunk)
            }

            if isEnd, let finished = fragment {
                currentNALUnits.append(finished)
                fragment = nil
            }
        default:
            break
        }
    }

    // MARK: - H.265 (RFC 7798)

    private func appendH265(_ payload: Data, marker: Bool) {
        guard payload.count >= 2 else { return }
        let nalType = (payload[0] >> 1) & 0x3f

        switch nalType {
        case 0...47:
            currentNALUnits.append(payload)
        case 48:
            // AP: 2-байтовые длины подряд
            let bytes = [UInt8](payload)
            var offset = 2
            while offset + 2 <= bytes.count {
                let size = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                offset += 2
                guard size > 0, offset + size <= bytes.count else { break }
                currentNALUnits.append(Data(bytes[offset..<(offset + size)]))
                offset += size
            }
        case 49:
            // FU: [2 байта заголовка][1 байт FU header][данные]
            guard payload.count > 3 else { return }
            let bytes = [UInt8](payload)
            let fuHeader = bytes[2]
            let isStart = (fuHeader & 0x80) != 0
            let isEnd = (fuHeader & 0x40) != 0
            let reconstructedType = fuHeader & 0x3f
            let chunk = Data(bytes[3...])

            if isStart {
                var header = bytes[0]
                header = (header & 0x81) | (reconstructedType << 1)
                fragment = Data([header, bytes[1]])
                fragment?.append(chunk)
            } else if fragment != nil {
                fragment?.append(chunk)
            }

            if isEnd, let finished = fragment {
                currentNALUnits.append(finished)
                fragment = nil
            }
        default:
            break
        }
    }

    private func isKeyframeNAL(_ nal: Data) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            let type = first & 0x1f
            return type == 5 || type == 7
        case .h265:
            let type = (first >> 1) & 0x3f
            return (16...21).contains(type) || type == 32 || type == 33
        }
    }
}
