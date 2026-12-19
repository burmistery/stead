## 1. Реализация

- [x] 1. `Sources/SteadCore/EngineStopRequestFlow.swift`: `EngineStopAction`, `EngineStopRequestFlow.decide`, `EngineStopRequestFlow.afterCancelledStart`.
- [x] 2. `EngineController`: `requestEngineStop(reason:)`, `toggleVM`/`stopEngineNow`/`canToggleVM` через flow, снятие очереди запуска и отмена скачивания при отложенном выключении.
- [x] 3. `EngineController.cancelStartingContainer`: после отмены запуска решение `afterCancelledStart` → выключение/отложенное выключение ВМ.
- [x] 4. `stopEngineWhenIdleIfNeeded` после восстановления ВМ и отмены скачивания образа; проверка живости ядра в `stopEngineWhenIdleIfNeeded`.
- [x] 5. Тесты `Tests/SteadCoreTests/EngineStopRequestFlowTests.swift` (6 кейсов).

## 2. Проверка

- [x] 6. `./scripts/test.sh --fast` — 157 тестов, 0 падений.
- [x] 7. `./scripts/ios.sh build` — `Build complete!`.
- [ ] 8. Проверка на iPhone владельцем: нажать выключение во время старта ВМ и во время скачивания образа; отменить запуск контейнера, поднявшего ВМ, и убедиться, что ВМ выключается.
