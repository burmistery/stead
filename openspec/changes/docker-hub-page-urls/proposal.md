## Why

Кнопка «Открыть на Docker Hub» у части образов из категорий (Docker Hardened Images: cilium, envoy, externaldns и др.) открывает 404: каталог отдаёт отображаемое имя (`Cilium`, `ExternalDNS`), а не `slug` (`dhi/cilium`, `dhi/external-dns`), а страницы DHI находятся в `/hardened-images/catalog/dhi/<slug>`, не в `/r/...`.

## What Changes

- `ImageCardContent.hubURL` и `RemoteIconStore.hubPageURL`: DHI → `/hardened-images/catalog/dhi/<repo>`, official `library` → `/_/<name>`, остальные → `/r/<namespace>/<name>`, строчный регистр.
- `DockerHubCatalog.parseCategoryData` (задача `dev` §2.39): имя/namespace из `slug`/`id`, отображаемое имя не подменяет repo-идентификатор; тесты.

## Out of Scope

- Новые экраны и изменения карточек образов; фильтрация Helm-chart записей DHI.
