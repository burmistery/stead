# Задачи

- [x] `InAppBrowser.swift`: окно на `WKWebView`, шапка «Готово» / адрес / «Обновить», панель «Назад / Вперёд / Поделиться», ошибка и «Повторить».
- [x] Удалить `SafariSheet.swift` (`SFSafariViewController`), заменить все `.sheet` с браузером на `.fullScreenCover` с `InAppBrowserSheet`.
- [x] `AppEndpoint.localURL` — адрес окна всегда `localhost`; `AppItem.browserTarget` — `local`-адрес + `shareText` с локальным IP.
- [x] «Поделиться» в окне открывает `QRShareSheet` с адресом по IP и строкой приложения.
- [x] en-локализация новых строк (вперёд, ошибки загрузки).
- [x] Макет `stead-ui.html` (`s-browser`, CSS `.sf*`, описание `browser`, `browserAddrText`) и `ui-concept.md` §5.26.
- [x] Требование §1.94 в `docs/design/ui-requirements.md`.
- [x] `make build` без предупреждений.
- [ ] Проверка на iPhone: окно браузера у приложения с доступом из локальной сети (адрес `localhost`, страница открывается, «Поделиться» даёт IP + QR); приложение с HTTPS; Docker Hub из библиотеки; «Готово» возвращает в Stead.
