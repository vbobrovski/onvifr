import SwiftUI
import Darwin

@main
struct OnvifrApp: App {
    @StateObject private var state = AppState()

    init() {
        // SO_NOSIGPIPE не спасает от всех случаев: если камера уже успела
        // сбросить соединение RST, setsockopt на macOS отдаёт EINVAL и флаг
        // остаётся невыставленным — тогда отправка убивает процесс сигналом.
        // Игнорируем сигнал и полагаемся на EPIPE в `send`: камера может
        // пропасть в любой момент, это штатная ситуация, а не авария.
        signal(SIGPIPE, SIG_IGN)

        if DemoMode.snapshotPath != nil {
            DemoMode.scheduleSnapshot()
        }
    }

    var body: some Scene {
        WindowGroup("Onvifr") {
            ContentView(state: state)
                .onDisappear {
                    state.stopAll()
                }
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Добавить камеру…") {
                    state.addCamera()
                }
                .keyboardShortcut("n", modifiers: .command)

                Divider()

                ForEach([1, 4, 9, 16], id: \.self) { slots in
                    Button("Раскладка \(slots)") {
                        state.setLayout(slots)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(slots)")), modifiers: .command)
                }

                Divider()

                Button("Переподключить все") {
                    state.refreshPlayers()
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Выйти из полноэкранного") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
                .keyboardShortcut("f", modifiers: [.command, .control])
            }
        }
    }
}
