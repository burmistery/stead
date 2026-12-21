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

## 3. Подготовка образа в госте без блокировки (правки по отзыву владельца)

- [x] 10. `EngineController`: подготовка образа в госте вынесена в фоновую очередь `activeGuestImageJob`/`queuedGuestImageJobs` без `operationBusy`; `syncWithDocker` при отсутствии образа ставит подготовку фоном и не ждёт её; контейнер остаётся `pending` и создаётся после готовности образа.
- [x] 11. Отмена подготовки образа: `cancelImageDownload` отменяет гостевую задачу; агент `POST /_stead/images/cancel` отменяет контекст containerd и ждёт остановки распаковки; `cancelStartingContainer` снимает ожидание запуска; `DockerAPIKit.cancelImagePull` + тест.
- [x] 12. Остановка ядра во время подготовки: `requestEngineStop`/`stopEngine` отменяют гостевую подготовку и откладывают выключение; `stopEngineWhenIdleIfNeeded` больше не отменяет ручное выключение из-за режима запуска «ядро вместе с приложением».
- [x] 13. Прогресс распаковки: `GuestImageProgressPolicy` (`Sources/SteadCore`) делит полосу (скачивание 40 %, распаковка 60 %) и разбирает «распаковываю слои: K из N, прошло M:SS, ~осталось R:SS»; агент считает готовые слои по chainID снапшотов; тесты `GuestImageProgressTests`, `pullprogress_test.go`.
- [x] 14. Журнал: один старт скачивания/распаковки и итог вместо повтора каждые 16 с; «ядро запущено», «выключение ядра», «приложение … запущено/остановлено»; убраны повторы «образы готовы» и периодическое «жду ядро».
- [ ] 15. Проверка на iPhone владельцем: во время распаковки слоёв запускать/останавливать другие приложения, править приложение, остановить ядро и отменить подготовку образа.
- [x] 16. OCIKit `ImageLayout.removeUnreferencedBlobs()` и `LocalStore.prepare()`: при старте удаляются блобы без образа в индексе; испорченный индекс блобы не трогает.
- [x] 17. OCIKit `RegistryClient.pull`: при любой незавершённой попытке (отмена, обрыв связи, ошибка digest/места) удаляются временные файлы и блобы манифеста/конфига/слоёв этого образа, не нужные другим образам; тесты.
- [x] 18. DockerStoreKit `ContainerdStore.sync`: снимаются устаревшие lease'ы, чистятся ingest-записи и каталоги, удаляются физические блобы вне content store и осиротевшие снапшоты; тест `testSyncRemovesStaleLeaseIngestAndOrphanBlob`.
- [x] `dev`: старт ВМ с готовыми образами не ждёт сбор мусора (`ContainerdStore.sync(cleanupOrphans:)`); уборка остатков — при выключении ВМ или явном удалении; в лог добавлены этапы/счётчики; тест `testSyncWithoutOrphanCleanupLeavesGarbageUntilStop`
- [x] `dev`: оборванное скачивание образа в госте начинается с чистого листа — агент чистит недокачанные ingest'ы слоёв образа (`cleanupIncompleteIngests`), `DockerAPIKit.pullImage` повторяет Pull на «unable to resume write to layer-…»; фоновое время iOS на скачивание/запуск контейнера; тесты `TestCleanupIncompleteIngestsRemovesStaleLayer`, `testPullImageRetriesWhenGuestReportsStaleIngestResumeError`
