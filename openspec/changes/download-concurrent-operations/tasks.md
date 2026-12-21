## 1. Реализация

- [x] 1. `EngineController.downloadImage`: сетевой этап без `operationBusy`, раскладка на `images.img` — с ожиданием свободного `operationBusy` и сохранением прежнего поведения при работающей ВМ.
- [x] 2. `beginDockerImagePull`/`finishDockerImagePull`: убрано владение `operationBusy`, возврат баннера при оставшемся скачивании, `stopEngine` откладывает выключение на время скачивания.
- [x] 3. `continuePendingStartIfNeeded`: пропуск контейнеров со скачиваемым образом без остановки очереди, отложенные возвращаются в начало.
- [x] 4. `syncWithDocker`: пропуск контейнеров со скачиваемым образом и сохранение этапа скачивания; `startContainerAfterCreate` — через `ImageDownloadConcurrency.waitsForImageDownload`.
- [x] 5. `ImageDownloadConcurrency` в `Sources/SteadCore` + тесты `ImageDownloadConcurrencyTests`.
- [x] 6. removal/reset guards: `removeImageRow`, `removeImages`, `recreateGoldenSnapshot`, `extendDataDisk`.

## 2. Проверка

- [x] 7. `make test-fast` — 228 тестов, 0 падений.
- [x] 8. `make build` — сборка приложения без ошибок.
- [ ] 9. Проверка на iPhone владельцем: во время скачивания образа из Библиотеки запустить/остановить другой контейнер, запустить группу, открыть настройки; ▶ при выключенной ВМ поднимает ВМ; после остановки последнего контейнера ВМ выключается по окончании скачивания.
