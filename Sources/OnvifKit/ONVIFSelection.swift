import Foundation

/// Что именно выбрано на камере по ONVIF: служба устройства и профиль потока.
///
/// Хранится в самой камере, чтобы при открытии настроек показать тот же список
/// потоков с уже отмеченным — иначе пришлось бы каждый раз искать камеру заново.
///
/// Видео по стандарту ONVIF передаётся RTSP-потоком: `GetStreamUri` возвращает
/// `rtsp://…`, и этот адрес сохраняется в `Camera.streamURIOverride`.
/// Оставшиеся здесь поля — «откуда» он был получен.
public struct ONVIFSelection: Codable, Hashable {
    /// Адрес службы устройства, например `http://192.168.88.23/onvif/device_service`.
    public var serviceAddress: String
    /// Токен профиля потока на камере (основной поток, субпоток…).
    public var profileToken: String
    /// Имя профиля для интерфейса; может быть пустым.
    public var profileName: String

    public init(serviceAddress: String, profileToken: String, profileName: String = "") {
        self.serviceAddress = serviceAddress
        self.profileToken = profileToken
        self.profileName = profileName
    }

    /// Хост службы устройства — запасной источник адреса подключения.
    public var deviceHost: String? {
        URL(string: serviceAddress.trimmingCharacters(in: .whitespaces))?.host
    }

    /// Выбор без адреса или без профиля бессмысленен — такой отбрасывается.
    public var isEmpty: Bool {
        serviceAddress.trimmingCharacters(in: .whitespaces).isEmpty
            || profileToken.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Приводит поля к виду, пригодному для хранения.
    mutating func sanitize() {
        serviceAddress = serviceAddress.trimmingCharacters(in: .whitespaces)
        profileToken = profileToken.trimmingCharacters(in: .whitespaces)
        profileName = profileName.trimmingCharacters(in: .whitespaces)
    }
}

/// Результат выбора потока: готовая точка подключения и то, откуда она получена.
public struct ONVIFStreamChoice {
    public var host: String
    public var port: Int
    /// RTSP-адрес, полученный через ONVIF `GetStreamUri`.
    public var uri: String
    /// Имя устройства для подстановки в название камеры, если оно ещё не задано.
    public var deviceName: String?
    public var selection: ONVIFSelection

    public init(host: String, port: Int, uri: String, deviceName: String?, selection: ONVIFSelection) {
        self.host = host
        self.port = port
        self.uri = uri
        self.deviceName = deviceName
        self.selection = selection
    }
}

/// Какой поток выбрать, когда камера прислала список профилей.
///
/// Правило вынесено из панели: SwiftUI-часть тестами не проверить, а ошибка была
/// как раз здесь — выбор ставился молча, и интерфейс об этом не узнавал, из-за
/// чего адрес потока не подставлялся и кнопки «Проверить» и «Сохранить» молчали.
///
/// Приоритет: сохранённый профиль, если он ещё есть на камере; иначе первый.
/// Профиль мог исчезнуть — его удалили на самой камере или переименовали.
public enum ONVIFProfileSelection {
    public static func choose(preferred: String?, from profiles: [ONVIFProfile]) -> String? {
        let tokens = profiles.map(\.token)
        if let preferred, tokens.contains(preferred) {
            return preferred
        }
        return tokens.first
    }
}
