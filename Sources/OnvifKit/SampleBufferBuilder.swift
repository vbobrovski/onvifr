import CoreMedia
import Foundation

/// Превращает кадр RTP в `CMSampleBuffer`, пригодный для `AVSampleBufferDisplayLayer`.
///
/// Ключевые моменты:
/// — описание формата строится из SPS/PPS (H.264) или VPS/SPS/PPS (H.265);
/// — данные кадра переписываются в AVCC/HEVC-формат: префикс длины 4 байта;
/// — метка времени RTP (90 кГц) пересчитывается в `CMTime` с учётом переполнения 32 бит.
public final class SampleBufferBuilder {
    public let codec: VideoCodec
    private(set) public var parameterSets: [Data]
    public private(set) var formatDescription: CMVideoFormatDescription?

    private var lastTimestamp: UInt32?
    private var elapsedTicks: Int64 = 0

    private let timescale: CMTimeScale = 90000

    public init(codec: VideoCodec, parameterSets: [Data] = []) {
        self.codec = codec
        self.parameterSets = SampleBufferBuilder.normalizedParameterSets(codec: codec, parameterSets: parameterSets)
        rebuildFormatDescription()
    }

    /// Добавляет параметры потока, найденные в самом кадре. Возвращает `true`,
    /// если они отличаются от текущих (то есть описание формата нужно пересобрать).
    @discardableResult
    public func absorbParameterSets(from accessUnit: VideoAccessUnit) -> Bool {
        var found: [Data] = []
        for nal in accessUnit.nalUnits {
            if isParameterSet(nal) {
                found.append(nal)
            }
        }
        guard !found.isEmpty else { return false }

        let merged = SampleBufferBuilder.normalizedParameterSets(
            codec: codec,
            parameterSets: parameterSets + found
        )
        guard merged != parameterSets else { return false }
        parameterSets = merged
        rebuildFormatDescription()
        return true
    }

    /// Собирает `CMSampleBuffer` или возвращает `nil`, если не хватает параметров потока.
    public func makeSampleBuffer(from accessUnit: VideoAccessUnit) -> CMSampleBuffer? {
        guard let formatDescription else { return nil }

        // В AVCC кладём только сами данные кадра: SPS/PPS уже в описании формата,
        // повторное включение допускается, но лишние байты на каждом ключевом кадре ни к чему.
        var payload = [UInt8]()
        payload.reserveCapacity(accessUnit.nalUnits.reduce(0) { $0 + $1.count + 4 })
        var isKeyframe = false

        for nal in accessUnit.nalUnits {
            if isParameterSet(nal) || isAccessUnitDelimiter(nal) {
                continue
            }
            if isIDR(nal) {
                isKeyframe = true
            }
            let size = UInt32(nal.count)
            payload.append(UInt8((size >> 24) & 0xff))
            payload.append(UInt8((size >> 16) & 0xff))
            payload.append(UInt8((size >> 8) & 0xff))
            payload.append(UInt8(size & 0xff))
            payload.append(contentsOf: nal)
        }

        guard !payload.isEmpty else { return nil }

        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let block = blockBuffer else { return nil }

        let copyStatus = payload.withUnsafeBytes { rawBuffer in
            CMBlockBufferReplaceDataBytes(
                with: rawBuffer.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: payload.count
            )
        }
        guard copyStatus == noErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = payload.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: nextPresentationTime(rtpTimestamp: accessUnit.timestamp),
            decodeTimeStamp: .invalid
        )

        let createStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            if !isKeyframe {
                CFDictionarySetValue(
                    dictionary,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        return sampleBuffer
    }

    /// Сбрасывает счёт времени — после переподключения метки времени начинаются заново.
    public func resetTiming() {
        lastTimestamp = nil
        elapsedTicks = 0
    }

    // MARK: - Время

    /// Пересчитывает метку времени RTP в `CMTime`. Внутренняя, но доступна тестам
    /// (тест-цель собирается одним модулем с OnvifKit).
    func nextPresentationTime(rtpTimestamp: UInt32) -> CMTime {
        guard let previous = lastTimestamp else {
            lastTimestamp = rtpTimestamp
            return CMTime(value: 0, timescale: timescale)
        }
        // Разность в 32-битной арифметике корректно переживает переполнение:
        // при 90 кГц метка оборачивается примерно раз в 13 часов.
        let delta = Int64(Int32(bitPattern: rtpTimestamp &- previous))
        elapsedTicks = max(0, elapsedTicks + delta)
        lastTimestamp = rtpTimestamp
        return CMTime(value: elapsedTicks, timescale: timescale)
    }

    // MARK: - Параметры потока

    private func rebuildFormatDescription() {
        formatDescription = SampleBufferBuilder.makeFormatDescription(codec: codec, parameterSets: parameterSets)
    }

    static func makeFormatDescription(codec: VideoCodec, parameterSets: [Data]) -> CMVideoFormatDescription? {
        let sets = normalizedParameterSets(codec: codec, parameterSets: parameterSets)
        let required = codec == .h264 ? 2 : 3
        guard sets.count >= required else { return nil }

        var allocated: [UnsafeMutablePointer<UInt8>] = []
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        for set in sets {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: buffer, count: set.count)
            allocated.append(buffer)
            pointers.append(UnsafePointer(buffer))
            sizes.append(set.count)
        }
        defer { allocated.forEach { $0.deallocate() } }

        var description: CMVideoFormatDescription?
        let status: OSStatus
        switch codec {
        case .h264:
            status = pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: sets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &description
                    )
                }
            }
        case .h265:
            status = pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: sets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &description
                    )
                }
            }
        }
        guard status == noErr else { return nil }
        return description
    }

    /// Приводит наборы в канонический порядок и убирает дубли:
    /// H.264 — [SPS, PPS], H.265 — [VPS, SPS, PPS]. Лишние (например, slice) не нужны.
    static func normalizedParameterSets(codec: VideoCodec, parameterSets: [Data]) -> [Data] {
        var sps: Data?
        var pps: Data?
        var vps: Data?

        for set in parameterSets {
            guard let first = set.first else { continue }
            switch codec {
            case .h264:
                let type = first & 0x1f
                if type == 7, sps == nil { sps = set }
                if type == 8, pps == nil { pps = set }
            case .h265:
                let type = (first >> 1) & 0x3f
                if type == 32, vps == nil { vps = set }
                if type == 33, sps == nil { sps = set }
                if type == 34, pps == nil { pps = set }
            }
        }

        switch codec {
        case .h264:
            return [sps, pps].compactMap { $0 }
        case .h265:
            return [vps, sps, pps].compactMap { $0 }
        }
    }

    private func isParameterSet(_ nal: Data) -> Bool {
        SampleBufferBuilder.isParameterSet(nal, codec: codec)
    }

    static func isParameterSet(_ nal: Data, codec: VideoCodec) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            let type = first & 0x1f
            return type == 7 || type == 8
        case .h265:
            let type = (first >> 1) & 0x3f
            return type == 32 || type == 33 || type == 34
        }
    }

    private func isIDR(_ nal: Data) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            return (first & 0x1f) == 5
        case .h265:
            return (16...21).contains((first >> 1) & 0x3f)
        }
    }

    private func isAccessUnitDelimiter(_ nal: Data) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .h264:
            return (first & 0x1f) == 9
        case .h265:
            return ((first >> 1) & 0x3f) == 35
        }
    }
}
