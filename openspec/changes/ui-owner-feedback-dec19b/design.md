## Decisions

- Кнопки в форме создания: «Создать» — `SecondaryButtonStyle`, создаёт и оставляет остановленным; «Запустить» — `PrimaryButtonStyle`, создаёт и запускает. В редактировании одна кнопка «Сохранить».
- Запуск после создания не полагается на один `startContainer` сразу: UI ждёт готовности образа/синхронизации, а для выключенной ВМ ставит `startContainer` в очередь (он поднимает движок). Долгосрочно — публичный `createAndStartContainer` от `dev` (§2.31).
- Поиск: Docker Hub `query=it-` возвращает `count:0`, поэтому `DockerHubCatalog.search` дополняет выдачу частичными совпадениями по локальному кэшу (`repositories`, `searches`, `imageInfo`) без опечаток; UI дополнительно показывает установленные образы, подходящие по подстроке.
- Карточка образа: переиспользуемый порядок для листа `CatalogImageSheet` и экрана `ImageDetailScreen`; выбранный тег хранится в `@State`, полное имя `repo:tag` — строка для создания. «О образе» берёт данные выбранного тега (из `CatalogImageTag` или `fetchCatalogImageInfo(reference: repo:tag)`).
- «Удалить» в карточке показывается только при наличии установленного образа и требует подтверждения; из свойств контейнера (`allowsCreate=false`) пара кнопок скрыта.
- Markdown-рендер — собственный лёгкий `MarkdownView` на `AttributedString(markdown:)` с блочной разметкой; сырой HTML/markdown-картинки (бейджи) вычищаются/декодируются. Ссылки открываются системно.
- Имя приложения: `AppCatalog.displayName` = пользовательская метка → имя контейнера → короткое имя образа (`AppCatalog.nativeName`); в форме редактирования `humanName` берётся только из `labels[humanNameLabel]`, поле пустое, если метки нет.
- Светлая тема: `SteadColors.bg` рисуется на `ScrollView`/`NavigationStack`-контенте с `ignoresSafeArea`; поле поиска — белое с рамкой `rgba(0,0,0,.08)`; тени в `GlassBackground`/`GlyphTile` зависят от `colorScheme`.
- Liquid glass: усилены блик, кромка и голубой отсвет, тень компактная; `matchedGeometryEffect` в `SteadTabBar` переносит выделение между вкладками.
