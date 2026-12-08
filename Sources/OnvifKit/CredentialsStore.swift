import Foundation

/// Пароли камер, отдельно от `cameras.json`.
///
/// Keychain здесь не используется намеренно: приложение собирается локально и
/// подписывается ad-hoc, поэтому после каждой пересборки Keychain спрашивал бы
/// разрешение заново. Файл лежит в `Application Support` с правами 0600.
/// Это защита от случайного взгляда, а не от злоумышленника с доступом к аккаунту.
public final class CredentialsStore {
    private let url: URL
    private let queue = DispatchQueue(label: "ru.dahuaviewer.credentials")
    private var cache: [UUID: String]

    public init(url: URL) {
        self.url = url
        self.cache = CredentialsStore.read(from: url)
    }

    public func password(for id: UUID) -> String? {
        queue.sync { cache[id] }
    }

    public func setPassword(_ password: String?, for id: UUID) {
        queue.sync {
            if let password, !password.isEmpty {
                cache[id] = password
            } else {
                cache.removeValue(forKey: id)
            }
            flush()
        }
    }

    public func removePassword(for id: UUID) {
        setPassword(nil, for: id)
    }

    private func flush() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try encoder.encode(cache)
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            NSLog("Onvifr: не удалось сохранить пароли: \(error)")
        }
    }

    private static func read(from url: URL) -> [UUID: String] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([UUID: String].self, from: data)) ?? [:]
    }
}
