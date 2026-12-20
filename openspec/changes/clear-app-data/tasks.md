# Задачи

- [x] 1.1 `Sources/SteadCore/ContainerDataClear.swift` + `Tests/SteadCoreTests/ContainerDataClearTests.swift`: объединение локальных и фактических томов, исключение томов других приложений
- [x] 1.2 `EngineController.clearContainerData(_:) async -> String?`: очистка rootfs и незанятых томов через Docker API и offline, пересоздание записи `pending`, пересоздание контейнера при готовом Docker, приложение остаётся остановленным
- [ ] 1.3 `frontend`: кнопка «Очистить данные приложения» в экране приложения (с подтверждением), вызов `clearContainerData(_:)`
- [x] 1.4 Проверки: `./scripts/test.sh`, `./scripts/ios.sh build`, `openspec validate clear-app-data --strict`; на устройстве не проверено
