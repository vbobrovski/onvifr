import SwiftUI

/// Добавление и правка камеры.
///
/// Подключение только через ONVIF: камера сама сообщает адрес потока, поэтому
/// вводить путь, канал и номер потока вручную не нужно — и негде ошибиться.
struct CameraEditor: View {
    let target: AppState.EditorTarget
    let store: CameraStore
    var onSave: (Camera, String) -> Void
    var onCancel: () -> Void
    var onDelete: (Camera) -> Void

    @State private var draft: Camera
    @State private var password: String
    @State private var isTesting = false
    @State private var testResult: TestResult?
    @State private var showStreamAddress = false

    private enum TestResult: Equatable {
        case success(String)
        case failure(String)
    }

    private let existingID: UUID?

    init(
        target: AppState.EditorTarget,
        store: CameraStore,
        onSave: @escaping (Camera, String) -> Void,
        onCancel: @escaping () -> Void,
        onDelete: @escaping (Camera) -> Void
    ) {
        self.target = target
        self.store = store
        self.onSave = onSave
        self.onCancel = onCancel
        self.onDelete = onDelete

        switch target {
        case .new:
            existingID = nil
            _draft = State(initialValue: Camera())
            _password = State(initialValue: "")
        case .edit(let camera):
            existingID = camera.id
            _draft = State(initialValue: camera)
            _password = State(initialValue: store.password(for: camera.id))
        }
    }

    /// Сохранять можно только камеру, у которой есть адрес потока от ONVIF.
    private var canSave: Bool {
        draft.streamURIOverride?.isEmpty == false
    }

    /// Адреса уже добавленных камер — чтобы в списке найденных их было видно.
    /// Правящуюся камеру не считаем: она добавляется сейчас.
    private var existingHosts: Set<String> {
        var hosts: Set<String> = []
        for camera in store.cameras where camera.id != existingID {
            hosts.insert(camera.host)
            if let onvifHost = camera.onvif?.deviceHost {
                hosts.insert(onvifHost)
            }
        }
        hosts.remove("")
        return hosts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(existingID == nil ? "Новая камера" : "Камера")
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 10) {
                TextField("Название", text: $draft.name)
                    .textFieldStyle(.roundedBorder)

                TextField("Логин", text: $draft.username)
                    .textFieldStyle(.roundedBorder)
                SecureField("Пароль", text: $password)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            ONVIFPanel(
                username: $draft.username,
                password: $password,
                selection: draft.onvif,
                fallbackHost: draft.host,
                existingHosts: existingHosts
            ) { choice in
                // Имя не затираем: подставляем только если оно ещё «по умолчанию».
                let isDefaultName = draft.name == Camera().name || draft.name.isEmpty
                draft.host = choice.host
                draft.port = choice.port
                draft.streamURIOverride = choice.uri
                draft.onvif = choice.selection
                if isDefaultName, let name = choice.deviceName, !name.isEmpty {
                    draft.name = name
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            if draft.streamURIOverride != nil {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(.green)
                        Text(streamLabel)
                            .font(.system(size: 11))
                        Spacer()
                        Button("Сбросить") {
                            draft.streamURIOverride = nil
                            draft.onvif = nil
                            testResult = nil
                            showStreamAddress = false
                        }
                        .controlSize(.mini)
                    }
                    // Сам адрес — техническая подробность: главное здесь — профиль ONVIF.
                    DisclosureGroup(isExpanded: $showStreamAddress) {
                        Text(draft.streamURIOverride ?? "")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .padding(.top, 2)
                    } label: {
                        Text("Адрес потока")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            } else {
                Text("Выберите камеру и поток по ONVIF — адрес подставится сам.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
            }

            Toggle("RTP поверх TCP", isOn: $draft.useTCP)
                .help("Почти всегда нужен: проходит через NAT и Wi-Fi без потерь пакетов")
                .padding(.horizontal, 20)
                .padding(.bottom, 12)

            if testResult != nil {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: iconName)
                        .foregroundStyle(iconColor)
                    Text(resultText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            }

            Divider()

            HStack {
                if existingID != nil {
                    Button("Удалить", role: .destructive) {
                        onDelete(draft)
                    }
                }

                Spacer()

                Button(isTesting ? "Проверка…" : "Проверить") {
                    testConnection()
                }
                .disabled(isTesting || !canSave)

                Button("Отмена", action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button("Сохранить") {
                    onSave(draft, password)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(16)
        }
        .frame(width: 460)
    }

    /// Что показать как выбранный поток: имя профиля, а не сырой RTSP-адрес.
    private var streamLabel: String {
        if let name = draft.onvif?.profileName, !name.isEmpty {
            return "Поток: \(name)"
        }
        return "Поток выбран через ONVIF"
    }

    private var resultText: String {
        switch testResult {
        case .success(let text), .failure(let text): return text
        case nil: return ""
        }
    }

    private var iconName: String {
        if case .success = testResult { return "checkmark.circle" }
        return "xmark.circle"
    }

    private var iconColor: Color {
        if case .success = testResult { return .green }
        return .orange
    }

    /// Проверяет подключение и наличие видеопотока, не запуская воспроизведение.
    private func testConnection() {
        var probeConfig = draft
        probeConfig.sanitize()
        let configuration = RTSPConfiguration(
            host: probeConfig.streamHost,
            port: probeConfig.streamPort,
            requestURI: probeConfig.streamRequestURI,
            username: probeConfig.username,
            password: password,
            useTCP: probeConfig.useTCP,
            requestTimeout: 6
        )

        isTesting = true
        testResult = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let result: TestResult
            do {
                let info = try RTSPClient.probe(configuration)
                let parameters = info.parameterSets.isEmpty ? "" : ", параметры потока в SDP"
                result = .success("Поток найден: \(info.codec.rawValue), PT \(info.payloadType)\(parameters)")
            } catch {
                let message = (error as? RTSPError)?.errorDescription ?? error.localizedDescription
                result = .failure(message)
            }
            DispatchQueue.main.async {
                isTesting = false
                testResult = result
            }
        }
    }
}
