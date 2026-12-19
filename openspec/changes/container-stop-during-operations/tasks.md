## 1. Реализация

- [x] 1. `Sources/SteadCore/ContainerStopFlow.swift`: `ContainerStopSnapshot`, `ContainerStopGate`, `ContainerStopFlow`, `ContainerEngineStopFlow`, `ContainerStartAttemptFlow`.
- [x] 2. `EngineController`: `stopSnapshot`/`canStopContainer`/`stopContainer` через flow, сохранение UI-гейта frontend; отложенное выключение ВМ (`deferredEngineStopReason`, `stopEngineWhenIdleIfNeeded` в мониторе и в конце синхронизации); `startContainer`/`setPendingStart`/`continuePendingStartIfNeeded`/`performStartContainer` без гонки; отмена старта.
- [x] 3. `DockerHubCatalog.search`: фильтрация Hub и кэша по `reference`, `partialSearchMatches`/`partialMatches` только по reference; тесты обновлены и добавлены.
- [x] 4. Тесты `ContainerStopFlowTests` и `PartialCatalogSearchTests.testSearchMatchesOnlyReferenceAndFiltersHubDescriptionMatches`.

## 2. Проверка

- [x] 5. `./scripts/test.sh --fast` — 132 теста, 0 падений.
- [x] 6. `./scripts/ios.sh build` — сборка приложения без предупреждений/ошибок.
- [ ] 7. Проверка на iPhone владельцем: остановить работающий контейнер во время скачивания образа/синхронизации; нажать ■ у запускающегося при выключенной ВМ; поиск `HANDY ONLINE` в Библиотеке не находит it-tools по описанию.
