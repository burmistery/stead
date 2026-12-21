## ADDED Requirements

### Requirement: Ссылка «Открыть на Docker Hub»

Кнопка «Открыть на Docker Hub» MUST открывать существующую страницу образа: DHI — в каталоге `/hardened-images/catalog/dhi/<repo>`, официальные — `/_/<name>`, прочие — `/r/<namespace>/<name>`; для не-Docker-Hub реестров ссылка не строится.

#### Scenario: Docker Hardened Image

- **WHEN** пользователь открывает карточку образа `dhi/cilium`, `dhi/envoy` или `dhi/external-dns`
- **THEN** кнопка открывает `https://hub.docker.com/hardened-images/catalog/dhi/<repo>` без 404

#### Scenario: Обычный и официальный образ

- **WHEN** открывается карточка `cilium/cilium`, `envoyproxy/envoy` или `nginx`
- **THEN** ссылка ведёт на `https://hub.docker.com/r/cilium/cilium`, `https://hub.docker.com/r/envoyproxy/envoy` или `https://hub.docker.com/_/nginx`

#### Scenario: Категория с отображаемым именем

- **WHEN** категория Docker Hub отдаёт DHI-запись с `name = "ExternalDNS"` и `slug = "dhi/external-dns"`
- **THEN** `reference` равен `dhi/external-dns`, а не `dhi/ExternalDNS`

### Requirement: Данные и теги Docker Hardened Images

Карточка образа `dhi/<repo>` (и `dhi.io/<repo>`) MUST получать описание, теги, digest и размер из `.data`-страницы каталога DHI (`/hardened-images/catalog/dhi/<repo>.data`) и её `tagDefinitionId`; запросы к `/v2/repositories/dhi/<repo>/` для DHI MUST NOT выполняться.

#### Scenario: Карточка DHI

- **WHEN** пользователь открывает описание `dhi/nginx:1.30-alpine`
- **THEN** описание, все теги (`1.30-alpine`, `1.30-alpine-fips`, …), digest и размер выбранного linux/arm64-манифеста взяты из страницы каталога DHI, а не из 404 `/v2/repositories/...`

#### Scenario: Ошибка страницы DHI

- **WHEN** страница каталога DHI недоступна или не разбирается
- **THEN** возвращается ошибка страницы каталога, а не сообщение «Описание доступно только для образов Docker Hub»
