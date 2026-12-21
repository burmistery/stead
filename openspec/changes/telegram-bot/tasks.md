# Задачи: Telegram-бот @stead_app и строка «Поддержка»

## Требования и макет
- [x] Требование зафиксировано в `docs/design/ui-requirements.md` §1.88 (владелец: `@stead_app`, `@burmistery`, строка «Поддержка»)
- [x] `designer`: строка «Поддержка» в `s-settings` (paperplane) и описание в `ui-concept.md`/`META.settings` (`c6c69a8`)

## UI (frontend)
- [x] Строка «Поддержка» в `SettingsScreen`, открывает `https://t.me/stead_app` внешним приложением
- [x] Строка в `App/Localization/en.lproj` («Support»)

## Бот (dev)
- [x] Сервис бота (Python 3 stdlib, long polling): меню, заявки владельцу, конфиг поддержки, тесты (`bot/`, 26 офлайн-тестов)
- [x] Инструкция запуска (systemd/env-файл с токеном) и `support.json`-пример без реальных реквизитов (`bot/README.md`, `bot/support.example.json`)

## Владелец
- [x] Хостинг/VPS с доступом в Telegram: французский VPS владельца из проекта VPN; бот развёрнут в `/opt/stead-bot` (systemd unit `stead-bot`, пользователь `steadbot`, env `/etc/stead-bot/env`, тесты на сервере OK)
- [x] Токен перевыпущен в BotFather, проверен `getMe` (@stead_app) и положен в `/etc/stead-bot/env` (в репозиторий не попал)
- [ ] Написать боту `/start` с аккаунта `@burmistery` (чтобы бот знал chat_id для заявок)
- [x] Реквизиты поддержки в серверном `support.json`: способ «СБП» со ссылкой Т-Банка (кнопка «Открыть СБП»), Telegram Stars 50/100/250/500/1000 включены
- [x] Оплата иностранными картами: Telegram Stars (XTR) и ссылки-кнопки способов поддержки в боте (dev `c40a922`; 38 тестов OK, обновление выкачено на VPS)
- [ ] Самозанятость/налоги — решение владельца (СБП настроен, ЮMoney не используется)
