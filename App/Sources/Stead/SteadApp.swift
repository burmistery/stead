import SwiftUI
import UIKit
import UIKit

@main
struct SteadApp: App {
    @StateObject private var controller = EngineController()

    init() {
        // Единая непрозрачная шапка у всех экранов (включая ранее прозрачные):
        // на iOS 26 системный бар по умолчанию просвечивает и кнопки
        // наезжают на тело страницы.
        let background = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 11 / 255, green: 11 / 255, blue: 15 / 255, alpha: 1)
                : UIColor(red: 228 / 255, green: 233 / 255, blue: 246 / 255, alpha: 1)
        }
        let title = UIColor { traits in
            traits.userInterfaceStyle == .dark ? .white : .black
        }
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = background
        appearance.shadowColor = .clear
        appearance.titleTextAttributes = [.foregroundColor: title]
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactScrollEdgeAppearance = appearance
    }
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
