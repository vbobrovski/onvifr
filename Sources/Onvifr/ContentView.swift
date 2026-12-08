import SwiftUI

struct ContentView: View {
    @ObservedObject var state: AppState
    @State private var sidebarVisible = true

    var body: some View {
        HSplitView {
            if sidebarVisible {
                Sidebar(state: state)
                    .frame(minWidth: 200, idealWidth: 230, maxWidth: 300)
            }

            CameraGrid(state: state)
                .layoutPriority(1)
        }
        .frame(minWidth: 720, minHeight: 460)
        .background(Color.black)
        .sheet(item: $state.editorTarget) { target in
            CameraEditor(target: target, store: state.store) { camera, password in
                state.commit(camera, password: password)
                state.editorTarget = nil
            } onCancel: {
                state.editorTarget = nil
            } onDelete: { camera in
                state.delete(camera)
                state.editorTarget = nil
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    sidebarVisible.toggle()
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .help("Показать или скрыть список камер")
            }

            ToolbarItemGroup {
                if state.isSingleView {
                    Button {
                        state.focus(nil)
                    } label: {
                        Image(systemName: "rectangle.grid.2x2")
                    }
                    .help("Показать все камеры")
                }

                Picker("", selection: Binding(
                    get: { state.isSingleView ? 1 : state.slots },
                    set: { newValue in
                        // «1» в развёрнутой камере ничего не меняет: она уже одна.
                        if newValue == 1, state.isSingleView { return }
                        state.setLayout(newValue)
                    }
                )) {
                    Text("1").tag(1)
                    Text("4").tag(4)
                    Text("9").tag(9)
                    Text("16").tag(16)
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
                .help("Сколько камер показывать одновременно")

                Button {
                    state.addCamera()
                } label: {
                    Image(systemName: "plus")
                }
                .help("Добавить камеру")
            }
        }
        .onAppear {
            state.refreshPlayers()
        }
    }
}

/// Сетка окон видеонаблюдения.
struct CameraGrid: View {
    @ObservedObject var state: AppState

    private var columns: Int {
        switch state.gridSlots {
        case 1: return 1
        case 4: return 2
        case 9: return 3
        default: return 4
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 2
            let totalColumns = CGFloat(columns)
            let slots = state.gridSlots
            let rows = CGFloat((slots + columns - 1) / columns)
            let tileWidth = (geometry.size.width - spacing * (totalColumns - 1)) / totalColumns
            let tileHeight = (geometry.size.height - spacing * (rows - 1)) / rows

            let visible = state.visibleCameras
            ZStack(alignment: .topLeading) {
                Color.black

                ForEach(0..<slots, id: \.self) { index in
                    let column = index % columns
                    let row = index / columns
                    Group {
                        if index < visible.count {
                            let camera = visible[index]
                            CameraTile(
                                camera: camera,
                                player: state.player(for: camera),
                                isFocused: state.isSingleView,
                                onDoubleTap: { state.toggleFocus(camera) },
                                onEdit: { state.edit(camera) }
                            )
                        } else {
                            EmptySlot(onAdd: { state.addCamera() })
                        }
                    }
                    .frame(width: max(tileWidth, 1), height: max(tileHeight, 1))
                    .offset(
                        x: CGFloat(column) * (tileWidth + spacing),
                        y: CGFloat(row) * (tileHeight + spacing)
                    )
                }
            }
        }
    }
}

struct EmptySlot: View {
    var onAdd: () -> Void

    var body: some View {
        ZStack {
            Color(white: 0.09)
            Button(action: onAdd) {
                VStack(spacing: 6) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 22, weight: .light))
                    Text("Добавить камеру")
                        .font(.system(size: 11))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }
}
