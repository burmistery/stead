# Задачи

## SwiftUI (сделано)

- [x] Кнопки «Создать»/«Запустить» и «Сохранить» закреплены внизу формы поверх прокрутки (`ContainerFormScreen.actionBar`, `safeAreaInset`), таб-бар на форме скрыт
- [x] Поиск в «Библиотеке» игнорирует тег и дайджест (`searchTerm`/`searchNeedle`, запрос и локальные фильтры)
- [x] Свайп по плитке приложения не открывает приложение и не нажимает кнопки (`PageSwipeDragLock.tapsSuppressed`, проверки в `AppsScreen`)
- [x] Перетаскивание плитки отдаёт текст настроек внешним приложениям и `id` для внутреннего дропа (`AppDragPayload`, `ProxyRepresentation` + `CodableRepresentation`)
- [x] Меню «Поделиться»: убраны «Скопировать текст»/«Скопировать адрес», новые названия «Показать QR-код настроек», «Поделиться настройками», «Показать QR-код адреса», «Поделиться адресом»; QR-код адреса открывает `QRShareSheet` с адресом
- [x] Локализация en для новых строк
- [x] `make build` — без ошибок и предупреждений

## Требования и макет

- [ ] `designer`: обновить `docs/design/stead-ui.html` (`shareItemsHtml`, `META.sharemenu`, `META.share`, `META.library`, `META.apps`, `META.create`, `s-qr` для адреса) и `docs/design/ui-concept.md` — в очереди

## Проверка на iPhone (владелец)

- [ ] Кнопки создания/запуска и сохранения видны поверх формы без прокрутки, клавиатура их не ломает
- [ ] Поиск `traefik:latest` находит traefik
- [ ] Свайп по плитке для смены вкладки не открывает настройки приложения
- [ ] Перетаскивание плитки в Telegram вставляет текст настроек
- [ ] Меню «Поделиться»: новые названия, нет пунктов копирования, QR-код адреса, копирование в системном листе

## Автотома `<образ>-XXXXXXXX` и запуск после миграции (dev, 21.12)

- [x] Имя автотома — базовое имя образа + 8 hex хеша образа и пути (`memos-b1f11511`), а не буквальный префикс `image-`; прежние имена (`memos`, `memos-<hash>`, `image-<hash>`) распознаются и переносятся без потери данных (`Sources/SteadCore/ImageVolumeNames.swift`, `guest/agent/imagevolumes.go`)
- [x] После переименования тома обновляется сохранённый OCI spec контейнера в containerd, иначе запуск падает `failed to fulfil mount request: open /var/lib/stead/volumes/<старое имя>: no such file or directory` (`guest/agent/imagevolumes.go`, `guest/agent/runtime.go`)
- [x] `designer`: заменить в `docs/design/ui-concept.md`, `ui-requirements.md` и `stead-ui.html` формат `image-XXXXXXXX` на `<образ>-XXXXXXXX` (пример `memos-XXXXXXXX`), убрав формулировку про буквальный префикс `image-`

## Поиск образов во всех реестрах по приоритету и остановка при отказе (dev, 21.12)

- [x] Бесконечный повтор запуска при отсутствии образа убран: полная синхронизация не трогает записи в состоянии `failed`, а ошибка подготовки образа/создания контейнера снимает только свою строку из очереди `pendingStarts` и показывает ошибку; приложение больше не синхронизируется каждую секунду и не запускает контейнер снова само (`App/Sources/Stead/EngineController.swift`)
- [x] Образ без явного реестра (`home-assistant/home-assistant:stable`) ищется во всех реестрах по порядку приоритета: сначала проверяется Docker, затем реестры по списку, берётся первый, где образ доступен для arm64; явный реестр в имени образа (`ghcr.io/...`) поиск не расширяет (`Sources/SteadCore/RegistryPriority.swift`, `RegistrySearch.swift`, `EngineController.swift`)
- [x] Порядок реестров хранится в UserDefaults (`stead.registryOrder.v1`), Docker Hub всегда в списке; `@Published registryOrder` и методы `reorderRegistries(_:)` / `moveRegistry(fromOffsets:toOffset:)` дают UI двигать реестры местами, включая Docker Hub (`EngineController.swift`)
- [x] При скачивании в Docker из закрытого реестра передаётся `X-Registry-Auth` с логином и токеном выбранного реестра (`.packages/DockerAPIKit`, сабмодуль `main`)
- [x] `frontend`: экран «Реестры» — единый список с перетаскиванием, включая Docker Hub; строка Docker Hub всегда доступна в списке (даже без входа), порядок — `controller.registryOrder`, перемещение — `await controller.moveRegistry(fromOffsets:toOffset:)`; перетаскивание за отдельную ручку-полоски `line.3.horizontal` справа (не долгим нажатием на строку), тап по строке открывает форму; подсказка «Верхний реестр — приоритетный при поиске образов. Перетаскивайте строки за полоски, чтобы изменить порядок.»
- [x] `designer`: требование в `ui-requirements.md` и макет `stead-ui.html` — единый список `#regList` с Docker Hub и своими реестрами, ручка-полоски `.reg-handle` (`#i-grip`) справа в каждой строке, drag только за ручку, тап по строке открывает форму; подсказка обновлена; `ui-concept.md` §5.34/§5.54; `node --check` и `mockup-audit.py` — OK
- [ ] Проверка на iPhone: образ, которого нет в верхнем реестре (например `home-assistant/home-assistant:stable` при ghcr.io выше Docker Hub), находится в нижнем; при отсутствии образа везде запуск останавливается с ошибкой без повторов

- [x] Проверка входа в реестр (OCIKit): убраны `invalidCredentialsGitHub`, `verifyGitHubToken`, ветка `host == "ghcr.io"` и запрос к `api.github.com`; при 401/403 на обмене токена со scope из челленджа проверка повторяет запрос токена без scope; ошибка учётных данных одна — «Неверный логин или токен, либо у токена недостаточно прав»; подсказка адреса реестра нейтральная (`registry.example.com`)
