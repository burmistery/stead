## 1. Реализация

- [x] 1. `DockerAPIKit.DockerErrorText` + перевод `DockerClientError.description`; тесты `DockerErrorTextTests`, обновлён `testPullStreamErrorIsReported`.
- [x] 2. Гостевой агент: метки конфигурации частями (`containerConfigLabels`, `parseContainerConfig`, обновление `network.go`); тесты `TestContainerConfigLabelsChunkOversizedPortainer`, `TestContainerConfigLabelsUpdateAlwaysChunkedAndUTF8`.
- [x] 3. Отмена каталога/сетей: `CatalogError.isCancellation`, тихий выход в `searchCatalog`/`loadMoreCatalogSearch`, debug в `refreshGroups`; тест `testCatalogCancellationIsReadableAndNotAnError`.

## 2. Проверка

- [x] 4. `cd .packages/DockerAPIKit && swift test` — 44 теста, 0 падений.
- [x] 5. `(cd guest/agent && go test ./...)` — ok.
- [x] 6. `./scripts/test.sh` — 125 тестов, 0 падений; `./scripts/ios.sh build` — без предупреждений.
- [ ] 7. Проверка на iPhone владельцем: создать portainer-ce, ввести несуществующий тег вроде neosmemo/memos:latest, убедиться в понятном тексте ошибки.
