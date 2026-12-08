import Combine
import SwiftUI

/// Сквозное состояние окна: камеры, их плееры, раскладка и редактор.
final class AppState: ObservableObject {
    let store: CameraStore

    /// Плееры живут столько же, сколько приложение: переключение раскладки
    /// не должно рвать соединения и заново дожидаться ключевого кадра.
    @Published private(set) var players: [UUID: CameraPlayer] = [:]
    @Published var slots: Int = 4
    @Published var focusedCamera: UUID?
    @Published var editorTarget: EditorTarget?

    enum EditorTarget: Identifiable {
        case new
        case edit(Camera)

        var id: String {
            switch self {
            case .new: return "new"
            case .edit(let camera): return camera.id.uuidString
            }
        }
    }

    private var cancellables = Set<AnyCancellable>()

    init(store: CameraStore? = nil) {
        let resolved = store ?? (DemoMode.isEnabled ? DemoMode.makeStore() : CameraStore())
        self.store = resolved
        resolved.$cameras
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.refreshPlayers()
            }
            .store(in: &cancellables)
    }

    /// Камеры, которые сейчас видны в сетке.
    var visibleCameras: [Camera] {
        let all = store.cameras
        if let focused = focusedCamera, let camera = all.first(where: { $0.id == focused }) {
            return [camera]
        }
        return Array(all.prefix(slots))
    }

    /// В сетке ровно одна камера — развёрнутая на всё поле.
    var isSingleView: Bool {
        focusedCamera != nil && visibleCameras.count == 1
    }

    /// Сколько окон рисует сетка: в режиме одной камеры — одно.
    var gridSlots: Int {
        isSingleView ? 1 : max(slots, 1)
    }

    func player(for camera: Camera) -> CameraPlayer {
        if let existing = players[camera.id] {
            return existing
        }
        let player = CameraPlayer(id: camera.id)
        players[camera.id] = player
        return player
    }

    /// Запускает видимые камеры и останавливает те, что ушли из кадра.
    func refreshPlayers() {
        // В демо-режиме подключаться некуда и незачем: адреса выдуманные.
        guard !DemoMode.isEnabled else { return }

        let visible = Set(visibleCameras.map { $0.id })

        for camera in store.cameras where visible.contains(camera.id) {
            let player = player(for: camera)
            if camera.isConfigured {
                player.start(configuration: store.configuration(for: camera))
            } else {
                player.stop()
            }
        }

        for (id, player) in players where !visible.contains(id) {
            player.stop()
        }

        // Плееры удалённых камер больше не нужны.
        let known = Set(store.cameras.map { $0.id })
        for id in players.keys where !known.contains(id) {
            players[id]?.stop()
            players[id] = nil
        }
    }

    func stopAll() {
        players.values.forEach { $0.stop() }
    }

    func setLayout(_ slots: Int) {
        self.slots = slots
        focusedCamera = nil
        refreshPlayers()
    }

    // MARK: - Порядок камер

    /// Перетаскивание в списке. Живые потоки не рвутся: `start` у плеера
    /// на ту же конфигурацию ничего не делает.
    func moveCameras(from source: IndexSet, to destination: Int) {
        store.move(from: source, to: destination)
        refreshPlayers()
    }

    /// «Выше» или «ниже» на одну позицию из меню строки.
    func shiftCamera(_ camera: Camera, by offset: Int) {
        if store.shift(camera, by: offset) {
            refreshPlayers()
        }
    }

    func focus(_ camera: Camera?) {
        focusedCamera = camera?.id
        refreshPlayers()
    }

    /// Двойной клик по плитке: повторный разворачивает обратно сетку.
    func toggleFocus(_ camera: Camera) {
        focus(focusedCamera == camera.id ? nil : camera)
    }

    // MARK: - Редактор

    func addCamera() {
        editorTarget = .new
    }

    func edit(_ camera: Camera) {
        editorTarget = .edit(camera)
    }

    func commit(_ camera: Camera, password: String) {
        store.save(camera, password: password)
        refreshPlayers()
    }

    /// Переименование из меню строки. Плееры не трогаем: имя не влияет на поток.
    @discardableResult
    func rename(_ camera: Camera, to name: String) -> Bool {
        store.rename(camera.id, to: name)
    }

    func delete(_ camera: Camera) {
        players[camera.id]?.stop()
        players[camera.id] = nil
        store.remove(camera)
        if focusedCamera == camera.id {
            focusedCamera = nil
        }
        refreshPlayers()
    }
}
