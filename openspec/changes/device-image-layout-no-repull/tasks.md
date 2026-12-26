# Задачи

- [x] `ContainerSyncFlow.pendingImageAction`: признак `imageSavedOnDevice`, исход `.layoutOnDevice`
- [x] Тесты `ContainerSyncFlowTests`: сохранённый образ без второго pull, полная синхронизация, приоритет живого Docker
- [x] `EngineController`: `isImageSavedOnDevice`, ветка `.layoutOnDevice` в `syncWithDocker`
- [x] `EngineController`: `layoutDeviceImageByEngineCycle` — цикл выключения/включения ВМ для раскладки образа и продолжение отложенных запусков
- [x] `make test-fast` (262 теста, 0 падений), `make build` (сборка ok)
- [ ] Проверка на устройстве: создание openvscode-server при включённой ВМ не скачивает образ второй раз (код и сборка готовы, на устройстве не проверено)
- [x] `Makefile`: установка `.ipa` через `pymobiledevice3 apps install --streaming` (проверено установкой 1091 на устройство)
