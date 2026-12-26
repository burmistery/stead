# Задачи

- [x] Требования: `docs/design/ui-requirements.md` §1.18 (ошибки скачивания) и §1.96.
- [x] `LibraryScreen.swift`: убран запрос входа в блоке ошибки; добавлен крестик «Скрыть» (`clearOperationError()`); ошибка скрыта, пока идёт баннер скачивания; очистка при смене запроса и возврате на вкладку.
- [x] `ContainerFormScreen.swift`: из `errorBlock` убрана кнопка входа в реестр.
- [x] `EngineController.swift`: 8 интерполированных сообщений `operationError` через `loc(...)`.
- [x] `en.lproj/Localizable.strings`: добавлены отсутствовавшие переводы (статусы, кнопки, сообщения ошибок).
- [x] `make build` без предупреждений; `make test-fast` — 263 теста, 0 падений.
- [x] Стрелка «назад» без подписи (`steadChevronBack()`) — см. `openspec/changes/screen-rotation/tasks.md`.
- [ ] `dev`: убрать `registrySignIn`/`RegistrySignInPrompt` из `EngineController` и `SteadCore`, исправить `needsRegistrySignIn` (сейчас даёт true на «не найдено»).
- [ ] `designer`: убрать кнопку входа из макетного баннера ошибки (если ещё есть).
- [ ] Проверка на iPhone: ошибка закрывается крестиком, не залипает, английский интерфейс без русских строк.
