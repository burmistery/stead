# Задачи

- [x] `ContainerSyncFlow.pendingImageAction`: признак `imageSavedOnDevice`, исход `.layoutOnDevice`
- [x] Тесты `ContainerSyncFlowTests`: сохранённый образ без второго pull, полная синхронизация, приоритет живого Docker
- [x] `EngineController`: `isImageSavedOnDevice`, ветка `.layoutOnDevice` в `syncWithDocker`
- [x] `OCIKit.OCIArchive`: OCI-архив (`index.json` + `blobs/sha256/*`) из локального расклада, манифест-лист раскрывается по linux/arm64; тесты `OCIArchiveTests` (5/5), `swift test` OCIKit 95/95
- [x] `EngineController.importDeviceImageInGuest`: при работающей ВМ образ уходит в гостевой `POST /images/load`, гость сам раскладывает слои в containerd; привязка к запуску и к скачиванию при работающей ВМ (без ожидания выключения ВМ и без сообщения «подготовится после выключения ВМ»)
- [x] Ошибка гостя: без цикла — выключение ВМ с раскладкой силами iPhone (если нет запущенных приложений) или ошибка
- [x] `make test-fast`, `make test`, `make build`
- [x] Ошибки реестра из журнала: пустой OCI-индекс (`linuxserver/emulatorjs:latest`) — «нет версии для устройства (arm64)», а не «в манифесте нет конфига образа»; 401 — «закрытый или его нет — проверьте имя» (без обещания входа); `describeError` печатает `RegistryError`/`RegistryLookupError`/`OCIArchiveError` по-русски, а не `OCIKit.RegistryError 2` (тесты OCIKit 97/97)
- [ ] Проверка на устройстве: создание приложения с образом на устройстве при работающей ВМ — образ появляется в Docker без выключения ВМ (код и сборка готовы, на устройстве не проверено)
- [x] `Makefile`: установка `.ipa` через `pymobiledevice3 apps install --streaming` (проверено установкой 1091 на устройство)
