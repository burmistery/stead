# Design

- Остановка Docker — `EngineController.stopEngineNow()` (безопасная, проверяет `status.isReady`), кнопка в `statusCard` рядом с «Перезапустить»/«Журнал».
- Запуск после создания — флаг формы `startAfterCreate`; `startWhenReady` ждёт готовности Docker/создания (`dockerID != nil`, `!operationBusy`, `!dockerSyncing`) и вызывает `startContainer`, без открытия браузера.
- Адрес приложения — `AppItem.browserURL(lanAddress:localOnly:)`: `127.0.0.1` при `localOnly`, иначе LAN-адрес; `DeviceNetwork.lanAddress()` отдаёт Wi-Fi (`en0`), пропуская служебные интерфейсы.
- Сортировка Библиотеки — `LibrarySort` (`downloads`/`stars`/`name`) + `Menu` в шапке; серверные списки сортируются локально по всем загруженным страницам.
- Карточка образа — `CatalogImageSheet` с опциональными `titleReference`/`allowsCreate`; используется и в `AppDetailScreen` (по нажатию на «Образ») без кнопки создания.
- Журнал — `LogLevelFilter` с порогом `rank` (Debug=0 → Error=3), по умолчанию Info; ZIP собирает `LogShareBuilder` через `DiagnosticsBundle.zipData()`, системный лист — `LogShareSheet` (`UIActivityViewController`).
- Сеансы контейнера — `EngineController.containerLogSessions`/`containerLogsSelectedSession`, `selectContainerLogSession` перезапускает опрос с выбранным `session`; старые сеансы кэшируются.
- Вкладки — `.id(tab)` + асимметричный `.move`; панель скрывается через `TabBarHiddenKey` (терминал).
