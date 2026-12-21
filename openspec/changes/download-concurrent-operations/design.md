# Решение

## Где был блок

`downloadImage` ставил `operationBusy = true` на всё время сетевого скачивания и раскладки, а `beginDockerImagePull` — на время pull в гостевом Docker. Все операции, которые проверяют `operationBusy` (`startEngineIfNeeded`, `syncWithDocker`, `createContainer`, `removeImageRow`, сброс движка) и UI-гейт `canLocalOperate`, на это время закрывались. Дополнительно `continuePendingStartIfNeeded` на первой же записи с `imageDownloadActive` делал `return`, замораживая всю очередь.

## Что сделано

- `downloadImage` больше не выставляет `operationBusy` на сетевой этап. Флаг занимается только на короткую раскладку `ContainerdStore.sync` при выключенной ВМ; если ВМ в этот момент уже работает или включается, образ остаётся в OCI-раскладе и попадёт в containerd в `stopEngine`. Если `operationBusy` заняла другая короткая операция, раскладка ждёт до 200 мс циклами и отпускает флаг в `defer`-ветках `do/catch`.
- `beginDockerImagePull`/`finishDockerImagePull` больше не трогают `operationBusy`; при нескольких скачиваниях баннер возвращает ссылку оставшегося. `stopEngine` откладывает выключение ВМ, пока есть активное скачивание; после его окончания вызывается `stopEngineWhenIdleIfNeeded`.
- `continuePendingStartIfNeeded` откладывает записи с `isImageDownloading` в локальный `skipped`, запускает следующие, а в `defer` возвращает отложенные в начало `ContainerPendingStartQueue` в прежнем порядке.
- `syncWithDocker` пропускает контейнеры, чей образ ещё скачивается, и не перетирает этап скачивания; `finishDockerImagePull` восстанавливает ссылку/этап оставшегося скачивания.
- `ImageDownloadConcurrency.waitsForImageDownload` (SteadCore) — чистый предикат ожидания запуска: ждём только свой образ или отсутствие готового образа при активном скачивании; контейнер с готовым образом запускается параллельно. Используется в `startContainerAfterCreate`, покрыт тестами.
- `removeImageRow`, `removeImages`, `recreateGoldenSnapshot`, `extendDataDisk` получили явный отказ на время скачивания, чтобы не менять OCI-расклад/`images.img` под пишущейся задачей.

## Проверка

- `make test-fast`: 228 тестов, 0 падений (включая новые `ImageDownloadConcurrencyTests`).
- `make build`: приложение собрано без ошибок.
- На iPhone владелец проверяет сценарий из tasks.md (сборка `.ipa` — после опустошения очередей через гейт `stead-install-gate.sh`).
