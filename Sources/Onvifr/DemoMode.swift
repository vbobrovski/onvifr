import AppKit
import SwiftUI

/// Демонстрационный режим: выдуманные камеры и нарисованный кадр вместо потока.
///
/// Нужен, чтобы показывать приложение на скриншотах, не светя ни реальные адреса,
/// ни картинку с камер. Включается ключом `--demo` в командной строке.
///
/// `--snapshot <путь>` снимает окно в PNG и завершает работу: так README получает
/// честный снимок живого интерфейса без разрешения «Запись экрана».
///
/// Состояние идёт мимо настоящего хранилища: камеры кладутся во временную папку,
/// поэтому боевой конфиг не читается и не меняется.
enum DemoMode {
    static var isEnabled: Bool {
        snapshotPath != nil || CommandLine.arguments.contains("--demo")
    }

    /// Путь для снимка — значение после `--snapshot`.
    static var snapshotPath: String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--snapshot"), index + 1 < args.count else {
            return nil
        }
        let path = args[index + 1]
        return path.hasPrefix("-") ? nil : path
    }

    /// Хранилище с выдуманными камерами во временной папке.
    ///
    /// Адреса взяты из `192.0.2.0/24` — это TEST-NET-1 из RFC 5737, он зарезервирован
    /// под документацию и в реальной сети никуда не ведёт.
    static func makeStore() -> CameraStore {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("onvifr-demo", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)

        let store = CameraStore(directory: folder)
        let fillers = [
            ("Вход", 11, "Основной поток", 0),
            ("Двор", 12, "Субпоток", 1),
            ("Склад", 13, "Основной поток", 0),
            ("Парковка", 14, "Субпоток", 1),
        ]
        for (name, octet, profile, subtype) in fillers {
            let host = "192.0.2.\(octet)"
            let camera = Camera(
                name: name,
                host: host,
                username: "admin",
                subtype: subtype,
                onvif: ONVIFSelection(
                    serviceAddress: "http://\(host)/onvif/device_service",
                    profileToken: "profile-\(subtype)",
                    profileName: profile
                )
            )
            store.save(camera, password: "демо")
        }
        return store
    }

    // MARK: - Снимок окна

    /// Ждёт, пока окно отрисуется, снимает его в PNG и выходит.
    static func scheduleSnapshot(after delay: TimeInterval = 2.0) {
        guard let path = snapshotPath else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let window = NSApp.windows.first(where: { $0.isVisible }) else {
                FileHandle.standardError.write(Data("снимок: окно не найдено\n".utf8))
                exit(1)
            }
            window.setContentSize(NSSize(width: 1180, height: 720))
            window.displayIfNeeded()

            // Заголовок и панель инструментов живут в рамке окна, поэтому снимаем
            // её, а не только содержимое: иначе на картинке не будет видно, что это окно.
            let view = window.contentView?.superview ?? window.contentView
            guard let target = view,
                  let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else {
                FileHandle.standardError.write(Data("снимок: не удалось отрисовать окно\n".utf8))
                exit(1)
            }
            target.cacheDisplay(in: target.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else {
                FileHandle.standardError.write(Data("снимок: не удалось закодировать PNG\n".utf8))
                exit(1)
            }
            do {
                try data.write(to: URL(fileURLWithPath: path))
                print("Снимок: \(path)")
            } catch {
                FileHandle.standardError.write(Data("снимок: \(error)\n".utf8))
                exit(1)
            }
            exit(0)
        }
    }
}

/// Кадр-заглушка на месте видеопотока.
///
/// Ничего не значит и ничего не изображает из реальности: ровный градиент,
/// редкая сетка и подпись «демо». Разница между окнами — только оттенок,
/// чтобы сетка не выглядела одной картинкой, размноженной четыре раза.
struct DemoFrame: View {
    let seed: Int

    private static let tints: [(top: Color, bottom: Color)] = [
        (Color(red: 0.15, green: 0.20, blue: 0.27), Color(red: 0.05, green: 0.07, blue: 0.10)),
        (Color(red: 0.27, green: 0.20, blue: 0.14), Color(red: 0.09, green: 0.07, blue: 0.05)),
        (Color(red: 0.15, green: 0.22, blue: 0.18), Color(red: 0.05, green: 0.08, blue: 0.06)),
        (Color(red: 0.22, green: 0.17, blue: 0.22), Color(red: 0.08, green: 0.06, blue: 0.08)),
    ]

    static func seed(for name: String) -> Int {
        name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
    }

    private var tint: (top: Color, bottom: Color) {
        Self.tints[abs(seed) % Self.tints.count]
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [tint.top, tint.bottom], startPoint: .top, endPoint: .bottom)

            // Трети кадра: намёк на кадрирование, а не на реальную съёмку.
            GeometryReader { geometry in
                let oneThird = geometry.size.width / 3
                let oneThirdY = geometry.size.height / 3
                Path { path in
                    for i in 1...2 {
                        let x = oneThird * CGFloat(i)
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: geometry.size.height))
                        let y = oneThirdY * CGFloat(i)
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.045), lineWidth: 1)
            }

            RadialGradient(
                colors: [.clear, .black.opacity(0.45)],
                center: .center,
                startRadius: 40,
                endRadius: 420
            )
        }
        .overlay(alignment: .bottomTrailing) {
            Text("демо")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
                .padding(7)
        }
    }
}
