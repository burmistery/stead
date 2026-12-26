# Образ, скачанный на устройство, раскладывается без повторной загрузки

## Why

Приложение, созданное при работающей ВМ, сначала скачивает образ на iPhone в
OCI-расклад, а затем явный запуск (▶) тянет тот же образ из реестра второй раз
через гостевой Docker: образ качается дважды и блобы дублируются на
`images.img`. Если образ уже на устройстве, а в Docker его нет, запуск либо
выключал ВМ ради раскладки силами iPhone, либо показывал «образ скачан на
устройство — он подготовится в ядре после выключения ВМ» и ждал.

## What Changes

- `ContainerSyncFlow.pendingImageAction` получает признак `imageSavedOnDevice`:
  если образ уже лежит в OCI-раскладе iPhone, явный запуск не скачивает его
  из реестра, а возвращает `.layoutOnDevice`.
- Действие выполняется той стороной, которая работает: при выключенной ВМ
  образ раскладывает iPhone (`ContainerdStore.sync` в containerd на
  `images.img`), при работающей ВМ — сама ВМ: iPhone собирает OCI-архив из
  расклада (`OCIKit.OCIArchive`) и отдаёт его в гостевой `POST /images/load`,
  агент гостя проверяет digest'ы и раскладывает слои в containerd. ВМ не
  выключается, из реестра образ не качается, сообщения об ожидании
  выключения ВМ нет.
- Образ, скачанный при работающей ВМ, сразу отдаётся в ядро тем же путём.
- Ошибка гостя: повторного импорта нет; если запущенных приложений нет, ВМ
  штатно выключается (раскладка силами iPhone) и включается снова, иначе —
  ошибка операции.
- Установка `.ipa` в `Makefile` переведена на `pymobiledevice3 apps install
  --streaming` (корректный бандл без второго экземпляра).

## Impact

- `Sources/SteadCore/ContainerSyncFlow.swift`, `Tests/SteadCoreTests/ContainerSyncFlowTests.swift`
- `.packages/OCIKit` (`OCIArchive`, `OCIArchiveTests`)
- `App/Sources/Stead/EngineController.swift` (`layoutDeviceImageByEngineCycle`,
  `importDeviceImageInGuest`, `fallbackImageLayoutAfterGuestFailure`, ветка
  `.layoutOnDevice`, скачивание образа при работающей ВМ)
- `Makefile` (установка `.ipa` на устройство)
