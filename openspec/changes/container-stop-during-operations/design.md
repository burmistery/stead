## Decisions

- `ContainerStopFlow.gate(ContainerStopSnapshot)` — единая точка правды для `canStopContainer` и `stopContainer`: запускающийся контейнер (`isStarting`) можно отменить всегда; работающий — когда Docker готов (`row.isRunning && dockerID != nil && engineReady`). Флаги `busy`, `operationBusy`, `dockerSyncing`, `imageDownloadActive` на доступность не влияют.
- `takesOperationBusy` равно `!operationBusy && !busy && !dockerSyncing`: остановка не меняет общий этап и `operationBusy`, если уже идёт другая операция; по завершении она чистит только то, что выставила сама.
- `ContainerEngineStopFlow.afterStop` решает судьбу ВМ после успешной остановки: если остались работающие контейнеры — ничего; если появился `pendingStart` — отменить отложенное выключение; если идёт скачивание/синхронизация/запуск ВМ — отложить (`deferredEngineStopReason`), и `stopEngineWhenIdleIfNeeded` (монитор, конец синхронизации) выключит ВМ, когда всё стихнет и запуск не появился. Иначе выключить сразу.
- `ContainerStartAttemptFlow` формализует проверки attempt-id: `canBeginInDocker` (попытка жива, нет синхронизации), `shouldContinueAfterImagePreparation` (после скачивания образа), `canContinuePendingStart` (очередь после ВМ/синхронизации/скачивания), `shouldStopAfterCancelledLateStart` (Docker успел стартовать после отмены — погасить только без новой попытки). `startContainer`/`setPendingStart` сбрасывают отложенное выключение ВМ; в `continuePendingStartIfNeeded` отменённая попытка не стартует.
- Поиск каталога: `partialSearchText` возвращает только `repository.reference.lowercased()`; `partialSearchMatches`, ответы Hub (страницы 1 и 2), попадание в свежий кэш и офлайн-фолбэк фильтруются `partialMatches(query:repository:)`. Парсер ответа Hub не меняется — фильтр применяется в `search`.

## Risks

- Фильтрация страницы Hub по reference может уменьшить число карточек на странице; `hasMore`/`total` остаются из ответа Hub, догрузка следующих страниц работает как раньше.
- Отложенное выключение ВМ проверяется монитором раз в секунду и в конце синхронизации; новый запуск контейнера или `pendingStart` его отменяют.
