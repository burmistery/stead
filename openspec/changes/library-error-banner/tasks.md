# Задачи

- [x] Требования: `docs/design/ui-requirements.md` §1.18 (ошибки скачивания) и §1.96.
- [x] `LibraryScreen.swift`: убран запрос входа в блоке ошибки; добавлен крестик «Скрыть» (`clearOperationError()`); ошибка скрыта, пока идёт баннер скачивания; очистка при смене запроса и возврате на вкладку.
- [x] `ContainerFormScreen.swift`: из `errorBlock` убрана кнопка входа в реестр.
- [x] `EngineController.swift`: 8 интерполированных сообщений `operationError` через `loc(...)`.
- [x] `en.lproj/Localizable.strings`: добавлены отсутствовавшие переводы (статусы, кнопки, сообщения ошибок).
- [x] `make build` без предупреждений; `make test-fast` — 263 теста, 0 падений.
- [x] Стрелка «назад» без подписи (`steadChevronBack()`) — см. `openspec/changes/screen-rotation/tasks.md`.
- [x] `dev` (`20b78dc`): убраны `registrySignIn`/`RegistrySignInPrompt`, `needsRegistrySignIn` больше не считает «не найдено» требованием входа, добавлены `operationStageText`/`statusDetailText`.
- [x] UI подключён к `operationStageText`/`statusDetailText` (`5336251`), в `en.lproj` — 28 шаблонов этапов/статусов.
- [x] `designer` (`13eb6ef`): макет и `ui-concept.md` — баннер ошибки без кнопок входа, крестик «Скрыть», только стрелка «назад».
- [ ] Проверка на iPhone: ошибка закрывается крестиком, не залипает, английский интерфейс без русских строк.
