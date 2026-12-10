import SwiftUI

/// Подключение камеры по ONVIF: поиск в сети, логин/пароль, выбор потока.
///
/// Это единственный путь настройки, поэтому панель всегда раскрыта. Клиент ONVIF
/// создаётся один раз на устройство и переиспользуется для всех запросов: камера
/// считает каждое обращение отдельным сеансом и на их перебор отвечает 503.
///
/// Видео по стандарту ONVIF идёт RTSP-потоком: приложение получает адрес через
/// `GetStreamUri` и здесь же показывает, какой именно профиль (основной поток,
/// субпоток) выбран — переключение не требует повторного поиска камеры.
struct ONVIFPanel: View {
    @Binding var username: String
    @Binding var password: String

    /// Сохранённый ранее выбор: по нему панель восстанавливает список потоков.
    let selection: ONVIFSelection?
    /// Запасной адрес, если ONVIF-выбор ещё не сохранён (старая камера).
    let fallbackHost: String
    /// Адреса уже сохранённых камер: по ним в списке найденных ставится пометка.
    var existingHosts: Set<String> = []

    /// Выбранный поток: готовая точка подключения и профиль, откуда она взята.
    var onStream: (ONVIFStreamChoice) -> Void

    @State private var isSearching = false
    @State private var isFetching = false
    @State private var devices: [DiscoveredDevice] = []
    @State private var selectedAddress: String?
    @State private var onvifPort: Int = 80
    @State private var profiles: [ONVIFProfile] = []
    @State private var selectedProfile: String?
    @State private var status: Status?
    @State private var hasSearched = false
    @State private var client: ONVIFClient?
    @State private var clientKey: String?
    @State private var manualHost: String = ""
    @State private var showManualAddress = false
    /// Панель уже восстановила сохранённый выбор — повторно не нужно.
    @State private var didRestore = false
    /// Уже переключились на HTTPS без спроса — второй раз не пробуем.
    @State private var didSwitchToHttps = false

    private enum Status: Equatable {
        case info(String)
        case error(String)

        var text: String {
            switch self {
            case .info(let text), .error(let text): return text
            }
        }

        var isError: Bool {
            if case .error = self { return true }
            return false
        }
    }

    init(
        username: Binding<String>,
        password: Binding<String>,
        selection: ONVIFSelection?,
        fallbackHost: String,
        existingHosts: Set<String> = [],
        onStream: @escaping (ONVIFStreamChoice) -> Void
    ) {
        _username = username
        _password = password
        self.selection = selection
        self.fallbackHost = fallbackHost
        self.existingHosts = existingHosts
        self.onStream = onStream

        // Сохранённая камера открывается сразу с её устройством и профилем:
        // иначе выбор потока пришлось бы искать заново при каждой правке.
        if let selection, !selection.isEmpty {
            let device = DiscoveredDevice(
                address: selection.serviceAddress,
                name: "",
                hardware: "",
                host: selection.deviceHost ?? fallbackHost
            )
            _devices = State(initialValue: [device])
            _selectedAddress = State(initialValue: selection.serviceAddress)
            _onvifPort = State(initialValue: device.servicePort)
            _selectedProfile = State(initialValue: selection.profileToken)
        } else if !fallbackHost.isEmpty {
            // Старая камера без сохранённого профиля: ищем ONVIF по её адресу.
            let address = "http://\(fallbackHost):80/onvif/device_service"
            _devices = State(initialValue: [DiscoveredDevice(address: address, name: "", hardware: "", host: fallbackHost)])
            _selectedAddress = State(initialValue: address)
        }
    }

    private var selectedDevice: DiscoveredDevice? {
        devices.first { $0.address == selectedAddress }
    }

    /// Схема берётся из найденного адреса: если устройство объявило https, туда и идём.
    private var selectedScheme: String { selectedDevice?.scheme ?? "http" }

    /// Можно повторить загрузку профилей: устройство выбрано, но список пуст.
    private var canRetry: Bool {
        selectedDevice != nil && profiles.isEmpty && !isFetching && !isSearching
    }

    /// Профиль, выбранный сейчас в списке.
    private var currentProfile: ONVIFProfile? {
        profiles.first { $0.token == selectedProfile }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 11))
                Text("Камера по ONVIF")
                    .font(.system(size: 12, weight: .semibold))
            }

            HStack(spacing: 8) {
                Button(isSearching ? "Поиск…" : "Найти в сети") {
                    search()
                }
                .disabled(isSearching || isFetching)

                if isSearching || isFetching {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()

                Text("Порт ONVIF")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("80", value: $onvifPort, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                    .onChange(of: onvifPort) { newValue in
                        // Порт поменяли руками — старый клиент больше не годится.
                        // Программная подстановка порта при выборе камеры клиента не трогает.
                        if let client, client.port != newValue {
                            invalidateClient()
                        }
                    }
                if selectedScheme == "https" {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .help("Устройство отвечает по ONVIF только через HTTPS")
                }
            }

            if !devices.isEmpty {
                Picker("Камера", selection: $selectedAddress) {
                    ForEach(devices) { device in
                        Text(device.isListed(in: existingHosts)
                             ? "\(device.pickerLabel) · уже добавлена"
                             : device.pickerLabel)
                            .tag(Optional(device.address))
                    }
                }
                .onChange(of: selectedAddress) { _ in
                    if let device = selectedDevice {
                        onvifPort = device.servicePort
                    }
                    profiles = []
                    selectedProfile = nil
                    loadProfiles()
                }
            }

            // Поиск по сети может не пройти: часть роутеров режет multicast между
            // клиентами. Тогда адрес вводят руками — подключение всё равно по ONVIF.
            if showManualAddress {
                HStack(spacing: 8) {
                    TextField("Адрес камеры", text: $manualHost, prompt: Text("192.168.1.64"))
                        .textFieldStyle(.roundedBorder)
                    Button("Подключиться") {
                        connectManually()
                    }
                    .disabled(isFetching || manualHost.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } else {
                Button("Указать адрес вручную") {
                    showManualAddress = true
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }

            // Выбор потока. Профиль ONVIF — это и есть поток камеры:
            // основной, субпоток и т.п., с разрешением и кодеком в подписи.
            if !profiles.isEmpty {
                HStack(spacing: 8) {
                    Picker("Поток", selection: $selectedProfile) {
                        ForEach(profiles, id: \.token) { profile in
                            Text(profile.displayName).tag(Optional(profile.token))
                        }
                    }
                    .onChange(of: selectedProfile) { token in
                        if let token { applyProfile(token: token) }
                    }

                    Button {
                        // Список мог поменяться на камере — перечитываем его.
                        invalidateClient()
                        loadProfiles()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isFetching)
                    .help("Перечитать список потоков с камеры")
                }

                if let currentProfile, !currentProfile.resolutionLabel.isEmpty {
                    Text("Разрешение: \(currentProfile.resolutionLabel)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            if canRetry {
                HStack(spacing: 8) {
                    Button("Повторить") {
                        // Логин или пароль могли исправить — начинаем с чистого клиента.
                        client = nil
                        clientKey = nil
                        loadProfiles()
                    }
                    .controlSize(.small)
                    Text("Исправьте логин и пароль выше, затем повторите.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            if let status {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: status.isError ? "exclamationmark.triangle" : "info.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(status.isError ? Color.orange : Color.secondary)
                    Text(status.text)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if hasSearched && devices.isEmpty && !isSearching {
                Text("Камеры не ответили. Проверьте, что ONVIF включён в настройках устройства, а компьютер в той же сети.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
        )
        .onChange(of: username) { _ in invalidateClient() }
        .onChange(of: password) { _ in invalidateClient() }
        .onAppear(perform: restoreSavedSelection)
    }

    // MARK: - Восстановление сохранённого выбора

    /// Открывает сохранённую камеру на её профиле: перечитывает список потоков,
    /// чтобы подписи были свежими, и оставляет отметку на сохранённом профиле.
    private func restoreSavedSelection() {
        guard !didRestore else { return }
        didRestore = true
        guard selectedDevice != nil else { return }
        loadProfiles()
    }

    // MARK: - Клиент

    /// Клиент переживает все запросы к одному устройству с одними учётными данными:
    /// так адрес медиаслужбы запрашивается один раз, а удачный способ авторизации
    /// запоминается. Новый клиент — только при смене устройства или пароля.
    private func currentClient(for device: DiscoveredDevice) -> ONVIFClient {
        let key = "\(device.host)|\(onvifPort)|\(device.scheme)|\(username)|\(password)"
        if let client, clientKey == key {
            return client
        }
        let fresh = ONVIFClient(
            host: device.host,
            port: onvifPort,
            username: username,
            password: password,
            timeout: 6,
            scheme: device.scheme
        )
        client = fresh
        clientKey = key
        return fresh
    }

    private func invalidateClient() {
        client = nil
        clientKey = nil
    }

    // MARK: - Действия

    /// Поиск по сети. Сеть и SOAP — только в фоне: интерфейс не должен замирать.
    private func search() {
        isSearching = true
        hasSearched = true
        devices = []
        profiles = []
        selectedAddress = nil
        selectedProfile = nil
        status = nil
        didSwitchToHttps = false
        invalidateClient()

        DispatchQueue.global(qos: .userInitiated).async {
            let found = WSDiscovery.discover(timeout: 3)

            DispatchQueue.main.async {
                isSearching = false
                devices = found
                if found.count == 1, let only = found.first {
                    // Одна камера — сразу выбираем её: onChange загрузит профили.
                    selectedAddress = only.address
                } else if found.isEmpty {
                    status = .error("Камеры не найдены")
                } else {
                    status = .info("Найдено камер: \(found.count). Выберите нужную.")
                }
            }
        }
    }

    /// Подключение по введённому вручную адресу: устройства нет в списке найденных,
    /// поэтому добавляем его туда и выбираем — дальше всё как обычно.
    private func connectManually() {
        var host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        // Схема в вводе не мешает: https:// у камер чаще всего на 443.
        var scheme = "http"
        if let range = host.range(of: "://") {
            let typed = String(host[host.startIndex..<range.lowerBound]).lowercased()
            if typed == "https" { scheme = "https" }
            host = String(host[range.upperBound...])
        }
        host = host.split(separator: "/").first.map(String.init) ?? host
        host = host.split(separator: ":").first.map(String.init) ?? host
        guard !host.isEmpty else { return }

        let port = scheme == "https" ? 443 : onvifPort
        let device = DiscoveredDevice(
            address: "\(scheme)://\(host):\(port)/onvif/device_service",
            name: "",
            hardware: "",
            host: host
        )
        devices = [device]
        selectedAddress = device.address
        onvifPort = port
        profiles = []
        selectedProfile = nil
        hasSearched = false
        didSwitchToHttps = scheme == "https"
        loadProfiles()
    }

    /// Сведения об устройстве и список потоков для выбранной камеры.
    private func loadProfiles() {
        guard let device = selectedDevice else { return }

        isFetching = true
        profiles = []
        status = nil
        // Сохранённый профиль не теряем: после загрузки вернём на него отметку.
        let preferred = selectedProfile ?? selection?.profileToken

        let client = currentClient(for: device)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let info = try client.deviceInformation()
                let list = try client.profiles()
                DispatchQueue.main.async {
                    isFetching = false
                    profiles = list
                    guard !list.isEmpty else {
                        status = .error("Камера не сообщила ни одного профиля потока")
                        return
                    }
                    status = .info("\(info.displayName) — потоков: \(list.count)")
                    // Отметка остаётся на сохранённом профиле; если его больше нет
                    // или он не был сохранён — берём первый из списка.
                    let chosen = ONVIFProfileSelection.choose(preferred: preferred, from: list)
                    guard let chosen else { return }
                    selectedProfile = chosen
                    // `onChange` здесь не сработает: список и выбор встали одним
                    // обновлением, и Picker создаётся сразу с готовым значением.
                    // Без явного вызова адрес потока не подставится, а кнопки
                    // «Проверить» и «Сохранить» останутся выключены.
                    applyProfile(token: chosen)
                }
            } catch {
                let rtsp = error as? RTSPError
                let httpsRequired = rtsp == .httpsRequired
                let message = rtsp?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    // Камера попросила TLS — переключаемся и пробуем ещё раз.
                    if httpsRequired, trySwitchToHttps() { return }
                    isFetching = false
                    status = .error("ONVIF: \(message)")
                }
            }
        }
    }

    /// Камера потребовала TLS: переводим её адрес на https (порт 443) и делаем
    /// ещё одну попытку. Один раз: если и по TLS не выйдет — показываем ошибку.
    /// Вызывать только из главного потока: меняет состояние интерфейса.
    private func trySwitchToHttps() -> Bool {
        guard !didSwitchToHttps, let device = selectedDevice else { return false }
        guard device.scheme != "https" else { return false }
        didSwitchToHttps = true

        let secure = DiscoveredDevice(
            address: "https://\(device.host):443/onvif/device_service",
            name: device.name,
            hardware: device.hardware,
            host: device.host
        )
        devices = devices.map { $0.address == device.address ? secure : $0 }
        invalidateClient()
        onvifPort = 443
        // `onChange` на адресе перезагрузит профили уже по https.
        selectedAddress = secure.address
        return true
    }

    /// Забирает адрес выбранного потока (`GetStreamUri`) и отдаёт его редактору.
    /// Токен передаётся явно: профиль может смениться, пока идёт запрос.
    private func applyProfile(token: String) {
        guard let device = selectedDevice else { return }

        isFetching = true
        let client = currentClient(for: device)
        let deviceName = device.name.isEmpty ? nil : device.name
        let profileName = profiles.first { $0.token == token }?.shortName ?? ""

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let uri = try client.streamURI(profileToken: token)
                let port = URL(string: uri)?.port ?? 554
                let host = URL(string: uri)?.host ?? device.host
                let choice = ONVIFStreamChoice(
                    host: host,
                    port: port,
                    uri: uri,
                    deviceName: deviceName,
                    selection: ONVIFSelection(
                        serviceAddress: device.address,
                        profileToken: token,
                        profileName: profileName
                    )
                )
                DispatchQueue.main.async {
                    isFetching = false
                    // Пока шёл запрос, могли выбрать другой поток — чужой адрес не отдаём.
                    guard selectedProfile == token else { return }
                    onStream(choice)
                    status = .info("Поток получен через ONVIF")
                }
            } catch {
                let message = (error as? RTSPError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    isFetching = false
                    guard selectedProfile == token else { return }
                    status = .error("ONVIF: \(message)")
                }
            }
        }
    }
}
