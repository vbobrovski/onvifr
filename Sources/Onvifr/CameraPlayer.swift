import AVFoundation
import Combine
import Foundation

/// Состояние одного окна видеонаблюдения: держит `AVSampleBufferDisplayLayer`
/// и подписку на RTSP, переводит кадры RTP в `CMSampleBuffer`.
///
/// Очередь рендеринга отдельная (`videoQueue`) — декодирование и постановка кадров
/// не должны дёргать главный поток, иначе сетка из 9 окон начнёт дёргаться.
final class CameraPlayer: ObservableObject, Identifiable {
    enum Status: Equatable {
        case idle
        case connecting
        case live
        case failed(String)
    }

    let id: UUID
    @Published private(set) var status: Status = .idle
    @Published private(set) var detail: String = ""
    @Published private(set) var framesPerSecond: Double = 0
    @Published private(set) var resolution: String = ""
    @Published private(set) var isLive: Bool = false

    let displayLayer = AVSampleBufferDisplayLayer()

    private let videoQueue = DispatchQueue(label: "ru.dahuaviewer.video", qos: .userInitiated)
    private var client: RTSPClient?
    private var builder: SampleBufferBuilder?
    private var configuration: RTSPConfiguration?
    private var running = false
    private var isPaused = false

    private var framesInWindow = 0
    private var lastFrameAt: Date?
    private var windowStartedAt = Date()
    private var droppedFrames = 0
    private var stallTimer: Timer?

    init(id: UUID) {
        self.id = id
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor(gray: 0.05, alpha: 1)
    }

    deinit {
        stop()
    }

    // MARK: - Управление

    func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    func start(configuration: RTSPConfiguration) {
        if running, let current = self.configuration, current == configuration {
            return
        }
        stop()
        running = true
        self.configuration = configuration
        update(status: .connecting, detail: "Подключение…")

        let client = RTSPClient(configuration: configuration)
        client.onStateChange = { [weak self] state in
            self?.handle(state)
        }
        client.onStreamInfo = { [weak self] info in
            self?.configure(info)
        }
        client.onTransportChange = { _ in }
        client.onAccessUnit = { [weak self] unit in
            self?.enqueue(unit)
        }
        self.client = client
        client.start()
        startStallWatchdog()
    }

    func stop() {
        stallTimer?.invalidate()
        stallTimer = nil
        client?.stop()
        client = nil
        running = false
        videoQueue.async { [weak self] in
            self?.builder = nil
            self?.displayLayer.flushAndRemoveImage()
        }
        update(status: .idle)
        framesInWindow = 0
        lastFrameAt = nil
    }

    func restart() {
        guard let configuration else { return }
        stop()
        start(configuration: configuration)
    }

    // MARK: - Поток кадров

    private func configure(_ info: VideoStreamInfo) {
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.builder = SampleBufferBuilder(codec: info.codec, parameterSets: info.parameterSets)
            self.displayLayer.flush()
            DispatchQueue.main.async {
                self.resolution = info.codec.rawValue
                self.isLive = true
            }
        }
    }

    private func enqueue(_ unit: VideoAccessUnit) {
        videoQueue.async { [weak self] in
            guard let self else { return }

            guard let builder = self.builder else { return }
            builder.absorbParameterSets(from: unit)

            guard let sample = builder.makeSampleBuffer(from: unit) else { return }

            if self.displayLayer.status == .failed {
                self.displayLayer.flush()
            }
            if self.displayLayer.isReadyForMoreMediaData {
                self.displayLayer.enqueue(sample)
                self.noteFrame(builder: builder)
            } else {
                self.droppedFrames += 1
                // Слой долго не готов — скорее всего, завис декодер. Начинаем с чистого листа.
                if self.droppedFrames > 60 {
                    self.droppedFrames = 0
                    self.displayLayer.flush()
                    self.builder?.resetTiming()
                }
            }
        }
    }

    private func noteFrame(builder: SampleBufferBuilder) {
        let now = Date()
        lastFrameAt = now
        framesInWindow += 1

        let elapsed = now.timeIntervalSince(windowStartedAt)
        guard elapsed >= 1 else { return }
        let rate = Double(framesInWindow) / elapsed
        framesInWindow = 0
        windowStartedAt = now

        var description = resolution
        if let format = builder.formatDescription {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            description = "\(builder.codec.rawValue) · \(dimensions.width)×\(dimensions.height)"
        }

        DispatchQueue.main.async {
            self.framesPerSecond = rate
            self.resolution = description
            self.detail = "\(description) · \(Int(rate.rounded())) к/с"
        }
    }

    // MARK: - Состояние

    private func handle(_ state: RTSPState) {
        switch state {
        case .idle:
            update(status: .idle, detail: "")
            isLive = false
        case .connecting:
            update(status: .connecting, detail: "Подключение…")
            isLive = false
        case .playing:
            // «Живой» поток показываем только когда реально поехали кадры.
            update(status: .connecting, detail: "Ожидание кадров…")
        case .failed(let message):
            isLive = false
            detail = message
            update(status: .failed(message))
        }
    }

    private func update(status newStatus: Status, detail newDetail: String? = nil) {
        DispatchQueue.main.async {
            self.status = newStatus
            if let newDetail {
                self.detail = newDetail
            }
            if case .failed = newStatus {
                self.framesPerSecond = 0
            }
        }
    }

    /// Если кадров нет дольше 15 секунд при статусе «играет» — перезапускаем поток.
    /// Так переживается засыпание ноутбука и смена сети, не дожидаясь таймаута TCP.
    private func startStallWatchdog() {
        DispatchQueue.main.async {
            self.stallTimer?.invalidate()
            self.stallTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                guard let self, self.running, !self.isPaused else { return }
                if case .failed = self.status { return }
                guard let last = self.lastFrameAt else { return }
                if Date().timeIntervalSince(last) > 15 {
                    self.restart()
                }
            }
        }
    }
}

extension RTSPConfiguration: Equatable {
    public static func == (lhs: RTSPConfiguration, rhs: RTSPConfiguration) -> Bool {
        lhs.host == rhs.host
            && lhs.port == rhs.port
            && lhs.requestURI == rhs.requestURI
            && lhs.username == rhs.username
            && lhs.password == rhs.password
    }
}
