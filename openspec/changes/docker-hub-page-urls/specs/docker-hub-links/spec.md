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
