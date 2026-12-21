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
- [ ] `designer`: заменить в `docs/design/ui-concept.md`, `ui-requirements.md` и `stead-ui.html` формат `image-XXXXXXXX` на `<образ>-XXXXXXXX` (пример `memos-XXXXXXXX`), убрав формулировку про буквальный префикс `image-`
