# Задачи

- [x] `ContainerStartFlow`: `cancelled` в снимке, исход `.cancelled`; тест `testCancelledStartStopsFlowInsteadOfRestarting`
- [x] `EngineController`: флаги отмены (`cancelledAfterCreateLocalIDs`, `cancelledImageDownloadReference`), выход цикла `startContainerAfterCreate` по отмене, сброс при новой попытке
- [x] `EngineController.cancelImageDownload`: запоминает отменённую ссылку и приложение; отменённый образ убирается из OCI-расклада
- [x] `DockerStoreKit`: `isCancelled` в `ContainerdStore.sync` и `StreamingLayerExtractor.apply` с откатом снапшотов; тест `testCancelledSyncRollsBackUnpackedLayers` (27/27)
- [x] `make test-fast` (263 теста, 0 падений), `make build` (сборка ok)
- [ ] Проверка на устройстве: отмена во время распаковки и отмена после подъёма ВМ (код и сборка готовы, на устройстве не проверено)
