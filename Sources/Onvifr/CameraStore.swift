import Combine
import Foundation

/// Камеры, пароли и сохранение на диск.
final class CameraStore: ObservableObject {
    @Published private(set) var cameras: [Camera] = []

    private let directory: URL
    private let camerasFile: URL
    private let credentials: CredentialsStore
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    init(directory override: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let folder = override ?? support.appendingPathComponent("Onvifr", isDirectory: true)
        if override == nil {
            CameraStore.migrateIfNeeded(to: folder, in: support)
        }
        directory = folder
        camerasFile = directory.appendingPathComponent("cameras.json")
        credentials = CredentialsStore(url: directory.appendingPathComponent("secrets.json"))

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    /// Приложение называлось по-разному: `DahuaViewer`, потом `Vzor`, теперь `Onvifr`.
    /// Один раз переносим папку настроек целиком, чтобы после переименования список
    /// камер не опустел. Порядок — от самой свежей к самой старой: первая найденная
    /// и побеждает. Копией, старая папка остаётся на месте. Если новая уже есть —
    /// не трогаем вообще.
    private static func migrateIfNeeded(to newFolder: URL, in support: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: newFolder.path) else { return }
        for name in ["Vzor", "DahuaViewer"] {
            let oldFolder = support.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: oldFolder.path) else { continue }
            do {
                try fm.copyItem(at: oldFolder, to: newFolder)
            } catch {
                NSLog("Onvifr: не удалось перенести настройки из \(name): \(error)")
            }
            return
        }
    }

    // MARK: - Чтение и запись

    private func load() {
        guard let data = try? Data(contentsOf: camerasFile),
              let decoded = try? JSONDecoder().decode([Camera].self, from: data) else {
            cameras = []
            return
        }
        cameras = decoded
    }

    private func save() {
        do {
            let data = try encoder.encode(cameras)
            try data.write(to: camerasFile, options: .atomic)
        } catch {
            NSLog("Onvifr: не удалось сохранить камеры: \(error)")
        }
    }

    // MARK: - Камеры

    func password(for id: UUID) -> String {
        credentials.password(for: id) ?? ""
    }

    /// Сохраняет камеру (новую или существующую) и возвращает её id.
    @discardableResult
    func save(_ camera: Camera, password: String) -> UUID {
        var stored = camera
        stored.sanitize()

        if let index = cameras.firstIndex(where: { $0.id == stored.id }) {
            cameras[index] = stored
        } else {
            cameras.append(stored)
        }
        credentials.setPassword(password, for: stored.id)
        save()
        return stored.id
    }

    func remove(_ camera: Camera) {
        cameras.removeAll { $0.id == camera.id }
        credentials.removePassword(for: camera.id)
        save()
    }

    /// Меняет только название. Через `save` нельзя: он переписывает пароль,
    /// а здесь его под рукой нет — переименование стёрло бы сохранённый.
    /// Пустое имя не сохраняем: камера осталась бы безымянной в списке.
    @discardableResult
    func rename(_ id: UUID, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = cameras.firstIndex(where: { $0.id == id }),
              cameras[index].name != trimmed else { return false }
        cameras[index].name = trimmed
        save()
        return true
    }

    func move(from source: IndexSet, to destination: Int) {
        let reordered = Reordering.reorder(cameras, from: source, to: destination)
        guard reordered.map(\.id) != cameras.map(\.id) else { return }
        cameras = reordered
        save()
    }

    /// Сдвиг камеры на одну позицию: «выше» и «ниже» из меню строки.
    @discardableResult
    func shift(_ camera: Camera, by offset: Int) -> Bool {
        guard let index = cameras.firstIndex(where: { $0.id == camera.id }),
              let destination = Reordering.shiftedDestination(index, by: offset, count: cameras.count)
        else { return false }
        move(from: IndexSet(integer: index), to: destination)
        return true
    }

    func camera(with id: UUID) -> Camera? {
        cameras.first { $0.id == id }
    }

    /// Конфигурация подключения для камеры.
    func configuration(for camera: Camera) -> RTSPConfiguration {
        RTSPConfiguration(
            host: camera.streamHost,
            port: camera.streamPort,
            requestURI: camera.streamRequestURI,
            username: camera.username,
            password: password(for: camera.id),
            useTCP: camera.useTCP
        )
    }
}
