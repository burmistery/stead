## 1. Реализация

- [x] 1. `DockerAPIKit.DockerErrorText` + перевод `DockerClientError.description`; тесты `DockerErrorTextTests`, обновлён `testPullStreamErrorIsReported`.
- [x] 2. Гостевой агент: метки конфигурации частями (`containerConfigLabels`, `parseContainerConfig`, обновление `network.go`); тесты `TestContainerConfigLabelsChunkOversizedPortainer`, `TestContainerConfigLabelsUpdateAlwaysChunkedAndUTF8`.
- [x] 3. Отмена каталога/сетей: `CatalogError.isCancellation`, тихий выход в `searchCatalog`/`loadMoreCatalogSearch`, debug в `refreshGroups`; тест `testCatalogCancellationIsReadableAndNotAnError`.

## 2. Проверка

- [x] 4. `cd .packages/DockerAPIKit && swift test` — 45 тестов, 0 падений.
- [x] 5. `(cd guest/agent && go test ./...)` — ok.
- [x] 6. `./scripts/test.sh` — 132 теста, 0 падений; `./scripts/ios.sh build` — без предупреждений.
- [x] 7. Сетевые ошибки Docker: `DockerClientError.transport`, `DockerErrorText.describeTransport`, тест `testTransportErrorsAreHumanReadable`; возврат из фона во время операции — `scheduleForegroundRecovery` (ожидание операции, QMP, пробросы, Docker/golden).
- [ ] 8. Проверка на iPhone владельцем: создать portainer-ce, ввести несуществующий тег вроде neosmemo/memos:latest, уйти в фон во время подготовки контейнеров и вернуться — нет сырых NSURLErrorDomain; Docker API восстанавливается.
