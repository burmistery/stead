## 1. UI

- [x] 1.1 `ImageCardContent.hubURL`: DHI → `/hardened-images/catalog/dhi/<repo>`, official → `/_/<name>`, прочие → `/r/<namespace>/<name>`, нижний регистр.
- [x] 1.2 `RemoteIconStore.hubPageURL`: те же правила для логотипов DHI и `library`.
- [x] 1.3 Требования §1.64 и задача `dev` §2.39 отправлена.

## 2. Бэкенд

- [x] 2.1 `dev` (`32d0629`): `DockerHubCatalog.parseCategoryRepositoriesPage` берёт имя/namespace из `slug`/`id`, сохраняет корректный `reference` (`dhi/cilium`, `dhi/external-dns`, `dhi/envoy-gateway`), тесты; проверено по коду и `make test`.
- [x] 2.2 `dev`: `DockerHubCatalogClient.imageInfo` для `dhi/<repo>`/`dhi.io/<repo>` разбирает `/hardened-images/catalog/dhi/<repo>.data`: описание, все теги, digest/размер arm64 выбранного тега (через `tagDefinitionId`); `/v2/repositories/dhi/...` больше не запрашивается; тесты `ProductFeaturesTests` (`make test-fast` — 214 тестов, 0 ошибок).

## Проверка

- [x] 3.1 `make build` + `make test-fast`.
- [x] 3.2 URL-ы проверены curl: `/hardened-images/catalog/dhi/{cilium,envoy,external-dns}` → 200; `/r/dhi/...`, `/_/cilium`, `/_/envoy` → 404; `/r/cilium/cilium`, `/r/envoyproxy/envoy` → 200.
- [ ] 3.3 Проверка владельцем на iPhone: «Открыть на Docker Hub» у cilium, envoy, externaldns и др.; логотипы DHI.
