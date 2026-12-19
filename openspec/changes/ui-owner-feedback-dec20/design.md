# Design

- Сброс вкладки: `MainTabs` держит `@State resetToken`; биндинг вкладки увеличивает его при любом выборе (в том числе активной), экраны через `.onChange(of: resetToken)` чистят `path`/поиск/группу/лист; библиотека дополнительно прокручивается к началу.
- Кэш браузера: `AppEndpoint.address` строит `scheme://host:port` (host — `DeviceNetwork.lanAddress()` при доступе из сети, иначе `127.0.0.1`); `AppEndpoint.browserURL` добавляет `_stead=<8 случайных символов>` только для Safari. Отображаемый/копируемый адрес без параметра.
- Протокол: `AppWebScheme` (http/https), метка `stead.scheme` в `LocalContainer.labels` — переживает рецепт и клон без изменения `SteadCore`; значение по умолчанию http. UI: строка «Протокол» в форме рядом с «Доступ с других устройств», адрес для подключения под блоком.
- Теги: `ImageInfoCardContent` берёт список тегов из `catalogImageInfo` по репозиторию, выбирает `latest` при наличии, иначе первый реальный тег; при нажатии «Создать приложение» проверяет тег, при необходимости дозагружает `fetchCatalogImageInfo`; при отсутствии показывает alert и не вызывает `onCreate`.
- Смена образа: в форме редактирования поле «Образ» активно; `updated.imageReference = trimmedImage`; движок обязан подготовить образ (требование `dev`).
- Свайп: `SwipeDeleteRow` — `ZStack` с красной кнопкой справа, `simultaneousGesture(DragGesture)` с проверкой горизонтального направления; открытие на 96 pt, полный свайп (≥1.45×) удаляет; строки расширенных настроек — отдельные `steadCard()`.
- Запуск при скачивании: UI-расширение `EngineController` в `AppsScreen.swift` (`isImageDownloading(for:)`, `uiCanStartContainer(_:)`) читает `operationBusy`/`pullProgress`/`operationStage == "скачиваю …"`, сравнивает `ImageNameMatch`; кнопки запуска используют `uiCanStartContainer`; статус — «Скачивается…». Движок добавит собственное состояние (задача dev).
- Удаление: общий компонент `DeleteAppRow` в `SteadComponents.swift`.
- Вкладки: активная капсула `Capsule` с `matchedGeometryEffect`, кнопка без `guard tab != item`.

## Risks

- Метка `stead.scheme` должна сохраняться `ContainerRecipe`/импортом/клоном — проверка и при необходимости перенос на стороне `dev`.
- Пока `dev` не добавит состояние скачивания, UI-гейт опирается на текст `operationStage`; после ответа `dev` перевести на публичный API.
- Проверка кэша порта 8080 на устройстве зависит и от браузера, и от переадресации порта в гостевой ВМ (задача `dev`).
