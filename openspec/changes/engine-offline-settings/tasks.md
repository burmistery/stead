# Задачи

- [x] 1.1 `EngineStatus.isFirstRunSetup`, заголовки и детали первичной настройки, тест
- [x] 1.2 `LocalDiskSpace` + `LocalDiskSpaceTests`; `EngineController.dataDiskSpace`/`imagesDiskSpace`/`refreshDiskSpace()`
- [x] 1.3 `LocalLogStore.storage/updateSettings/prune` + тест; `EngineController.logStorage/updateLogRetention/pruneLogsNow` офлайн
- [x] 1.4 `loadSystemInfo()` отдаёт локальную сводку при выключенном ядре
- [x] 2.1 UI (зона frontend): тексты первичной настройки, кнопка «Включить ядро» и индикатор слева, убрать «Ядро недоступно» и «Автоматически», «все ядра телефона» → число, переименовать «Снимок ядра» → «Системный снимок», показывать «всего/занято/свободно» диска по `dataDiskSpace` и расширять в одинаковых единицах
- [x] 2.2 `dev`: при работающем ядре статистика дисков читается через гостевой агент `GET /_stead/diskspace` (`DockerAPIKit.diskSpace()`); `loadDiskUsage()`/`refreshDiskSpace()` обновляют `dataDiskSpace`/`imagesDiskSpace`; Go-тест `TestFilesystemUsageAndHandler`, тест `testDiskSpaceDecodesGuestUsage`
