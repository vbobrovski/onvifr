import SwiftUI

/// Список камер с живым индикатором состояния.
struct Sidebar: View {
    @ObservedObject var state: AppState
    /// Камера, удаление которой ждёт подтверждения.
    @State private var pendingDelete: Camera?
    /// Камера, имя которой сейчас правят в строке списка. `nil` — никто.
    @State private var renamingID: UUID?
    @State private var renameText = ""

    var body: some View {
        VStack(spacing: 0) {
            List {
                Section {
                    ForEach(state.store.cameras) { camera in
                        CameraRow(
                            camera: camera,
                            player: state.players[camera.id],
                            isFocused: state.focusedCamera == camera.id,
                            canMoveUp: canMove(camera, by: -1),
                            canMoveDown: canMove(camera, by: 1),
                            isRenaming: renamingID == camera.id,
                            renameText: $renameText,
                            onFocus: { state.toggleFocus(camera) },
                            onEdit: { state.edit(camera) },
                            onRename: { beginRename(camera) },
                            onRenameCommit: { commitRename(camera) },
                            onRenameCancel: { renamingID = nil },
                            onDelete: { pendingDelete = camera },
                            onMove: { state.shiftCamera(camera, by: $0) }
                        )
                    }
                    // Перетаскивание мышью: порядок в списке — это порядок в сетке.
                    .onMove { indices, destination in
                        state.moveCameras(from: indices, to: destination)
                    }
                } header: {
                    Text("Камеры")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

                if state.store.cameras.isEmpty {
                    Text("Камер пока нет.\nНажмите «+», чтобы добавить первую.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }
            }
            .listStyle(.sidebar)

            Divider()

            HStack(spacing: 6) {
                Button {
                    state.addCamera()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("Добавить камеру")

                Spacer()

                Button {
                    state.refreshPlayers()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Переподключить все камеры")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        // Удаление необратимо: вместе с камерой стирается и её пароль, поэтому
        // спрашиваем подтверждение, а не убираем по одному щелчку.
        .alert("Удалить камеру?", isPresented: deleteAlertShown, presenting: pendingDelete) { camera in
            Button("Удалить", role: .destructive) {
                state.delete(camera)
                pendingDelete = nil
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { camera in
            Text("«\(camera.name)» исчезнет из списка вместе с сохранённым паролем.")
        }
    }

    private var deleteAlertShown: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }

    // MARK: - Переименование

    private func beginRename(_ camera: Camera) {
        renameText = camera.name
        renamingID = camera.id
    }

    /// Enter — сохранить, Esc — отменить.
    private func commitRename(_ camera: Camera) {
        renamingID = nil
        state.rename(camera, to: renameText)
    }

    /// Есть ли куда сдвинуть камеру — крайние кнопки в меню надо гасить.
    private func canMove(_ camera: Camera, by offset: Int) -> Bool {
        guard let index = state.store.cameras.firstIndex(where: { $0.id == camera.id }) else {
            return false
        }
        return Reordering.shiftedDestination(index, by: offset, count: state.store.cameras.count) != nil
    }
}

struct CameraRow: View {
    let camera: Camera
    let player: CameraPlayer?
    let isFocused: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    /// Строка сейчас в режиме правки имени.
    let isRenaming: Bool
    @Binding var renameText: String
    var onFocus: () -> Void
    var onEdit: () -> Void
    var onRename: () -> Void
    var onRenameCommit: () -> Void
    var onRenameCancel: () -> Void
    var onDelete: () -> Void
    /// Вызвано со сдвигом: -1 — выше, +1 — ниже.
    var onMove: (Int) -> Void

    @FocusState private var nameFocused: Bool
    /// Esc уже отменил правку — по потере фокуса сохранять не надо.
    @State private var cancelRequested = false

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                if isRenaming {
                    TextField("Название", text: $renameText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($nameFocused)
                        .onSubmit(onRenameCommit)
                        .onExitCommand {
                            cancelRequested = true
                            onRenameCancel()
                        }
                        .onAppear {
                            cancelRequested = false
                            // Фокус нельзя ставить прямо в onAppear — окно ещё не готово.
                            DispatchQueue.main.async { nameFocused = true }
                        }
                        // Клик мимо поля — это «готово», а не «бросить как есть».
                        .onChange(of: nameFocused) { focused in
                            if !focused && !cancelRequested { onRenameCommit() }
                        }
                } else {
                    Text(camera.name)
                        .font(.system(size: 12, weight: isFocused ? .semibold : .regular))
                        .lineLimit(1)
                }
                Text(subtitle)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        // Одинарный клик только выделяет строку в списке и ничего не открывает:
        // разворот на всё окно — по двойному клику, как на плитке в сетке.
        .onTapGesture(count: 2, perform: onFocus)
        .contextMenu {
            Button("Переименовать…", action: onRename)
                .disabled(isRenaming)
            Button("Настройки…", action: onEdit)
            Button(isFocused ? "Показать все камеры" : "Показать только эту камеру", action: onFocus)
            Divider()
            Button("Переместить выше") { onMove(-1) }
                .disabled(!canMoveUp)
            Button("Переместить ниже") { onMove(1) }
                .disabled(!canMoveDown)
            Divider()
            Button("Удалить камеру", role: .destructive, action: onDelete)
        }
    }

    private var subtitle: String {
        guard !camera.host.isEmpty else { return "не настроена" }
        if let selection = camera.onvif, !selection.profileName.isEmpty {
            // Главное — какой поток смотрим: основной или субпоток.
            return "\(camera.streamHost) · \(selection.profileName)"
        }
        if camera.streamURIOverride != nil {
            return "\(camera.streamHost) · ONVIF"
        }
        return camera.host
    }

    private var dotColor: Color {
        switch player?.status {
        case .live: return .green
        case .connecting: return .yellow
        case .failed: return .red
        default: return .secondary.opacity(0.4)
        }
    }
}
