import Foundation

public enum VideoCodec: String, Equatable {
    case h264 = "H.264"
    case h265 = "H.265"
}

/// Что удалось выяснить о видеопотоке из SDP.
public struct VideoStreamInfo: Equatable {
    public var codec: VideoCodec
    public var payloadType: Int
    public var clockRate: Int
    /// `sprop-parameter-sets` из fmtp: base64 SPS/PPS (H.264) или VPS/SPS/PPS (H.265).
    public var parameterSets: [Data]
    /// Контрольный URL для SETUP (`a=control`), абсолютный или относительный.
    public var controlURI: String?

    public init(
        codec: VideoCodec,
        payloadType: Int,
        clockRate: Int = 90000,
        parameterSets: [Data] = [],
        controlURI: String? = nil
    ) {
        self.codec = codec
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.parameterSets = parameterSets
        self.controlURI = controlURI
    }
}

public enum SDPParser {
    /// Разбирает SDP на предмет видеотрека. Возвращает `nil`, если видео нет.
    ///
    /// H.264 передаётся как `a=rtpmap:96 H264/90000`, H.265 — как `H265` или `HEVC`.
    /// Параметры берём либо из `sprop-parameter-sets`, либо из самих RTP-пакетов
    /// (Dahua обычно присылает их в потоке, но не всегда в SDP).
    public static func parse(_ sdp: String) -> VideoStreamInfo? {
        let lines = sdp.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        // a=control общий для сессии; если нет — берём корень.
        var sessionControl: String?
        var mediaSection: [String] = []
        var inVideo = false

        for line in lines {
            if line.hasPrefix("m=") {
                if inVideo { break }
                inVideo = line.hasPrefix("m=video")
                if inVideo { mediaSection.append(line) }
                continue
            }
            if inVideo {
                mediaSection.append(line)
            } else if line.hasPrefix("a=control:") {
                sessionControl = String(line.dropFirst("a=control:".count))
            }
        }

        guard !mediaSection.isEmpty else { return nil }

        var rtpmap = ""
        var fmtp = ""
        var mediaControl: String?
        for line in mediaSection {
            if line.hasPrefix("a=rtpmap:") && rtpmap.isEmpty {
                rtpmap = String(line.dropFirst("a=rtpmap:".count))
            } else if line.hasPrefix("a=fmtp:") && fmtp.isEmpty {
                fmtp = String(line.dropFirst("a=fmtp:".count))
            } else if line.hasPrefix("a=control:") {
                mediaControl = String(line.dropFirst("a=control:".count))
            }
        }

        guard !rtpmap.isEmpty else { return nil }
        let rtpmapParts = rtpmap.split(separator: " ", maxSplits: 1)
        guard let payloadType = Int(rtpmapParts[0]) else { return nil }

        var encodingName = ""
        var clockRate = 90000
        if rtpmapParts.count > 1 {
            let encoding = rtpmapParts[1].split(separator: "/")
            encodingName = encoding[0].uppercased()
            if encoding.count > 1 {
                clockRate = Int(encoding[1]) ?? 90000
            }
        }

        let codec: VideoCodec
        switch encodingName {
        case "H264": codec = .h264
        case "H265", "HEVC": codec = .h265
        default: return nil
        }

        let control = mediaControl.flatMap { $0 == "*" ? nil : $0 } ?? sessionControl
        return VideoStreamInfo(
            codec: codec,
            payloadType: payloadType,
            clockRate: clockRate,
            parameterSets: parameterSets(fromFmtp: fmtp),
            controlURI: control
        )
    }

    /// Находит `sprop-parameter-sets=` в fmtp и декодирует base64.
    static func parameterSets(fromFmtp fmtp: String) -> [Data] {
        for parameter in fmtp.split(separator: ";") {
            let trimmed = parameter.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("sprop-parameter-sets=") else { continue }
            let value = trimmed.dropFirst("sprop-parameter-sets=".count).trimmingCharacters(in: .whitespaces)
            return value
                .split(separator: ",")
                .compactMap { Data(base64Encoded: String($0).trimmingCharacters(in: .whitespaces)) }
        }
        return []
    }
}
