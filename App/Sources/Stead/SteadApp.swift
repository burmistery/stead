import SwiftUI
import UIKit

@main
struct SteadApp: App {
    @StateObject private var controller = EngineController()

    @State private var launched = false
    @State private var autoLaunchPending = false
    @State private var sawSavingGolden = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
                .onAppear {
                    guard !launched else { return }
                    launched = true
                    controller.startOnAppear()
                    if EngineLaunchMode.current == .withApp {
                        // Настройка «Вместе со Stead»: запускаем ядро сразу при
                        // открытии программы. Если системного снимка ещё нет,
                        // первый холодный запуск снимет его и вернёт ядро в
                        // idle — тогда поднимаем ядро ещё раз уже из снимка.
                        autoLaunchPending = true
                        controller.toggleVM()
                    } else {
                        // Как раньше: Docker при входе не запускается — ядро
                        // стартует по кнопке или при запуске приложения.
                        controller.prepareGoldenInBackgroundIfNeeded()
                    }
                }
                .onChange(of: controller.status.phase) { _, phase in
                    guard autoLaunchPending else { return }
                    switch phase {
                    case .ready, .failed:
                        autoLaunchPending = false
                        sawSavingGolden = false
                    case .savingGolden:
                        sawSavingGolden = true
                    case .idle:
                        if sawSavingGolden {
                            sawSavingGolden = false
                            autoLaunchPending = false
                            controller.toggleVM()
                        }
                    default:
                        break
                    }
                }
                .onChange(of: controller.keepsScreenAwake, initial: true) { _, awake in
                    UIApplication.shared.isIdleTimerDisabled = awake
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    controller.memoryWarning()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                controller.enterBackground()
            case .active:
                controller.enterForeground()
            default:
                break
            }
        }
    }
}
