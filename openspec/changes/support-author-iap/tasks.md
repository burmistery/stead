# Задачи: поддержать автора (StoreKit 2)

## Требования и макет
- [x] Требование владельца зафиксировано в `docs/design/ui-requirements.md` §1.88
- [x] `designer`: строка «Поддержать автора» в «Профиле» и лист `s-support` (варианты, загрузка, покупка, успех, ошибка) в `stead-ui.html`/`ui-concept.md`

## Бэкенд (dev)
- [x] StoreKit 2 сервис: загрузка 3 consumable-товаров `dev.stead.app.support.small|medium|large`, локализованная цена из `displayPrice`
- [x] Покупка: `product.purchase()`, `.verified` → `finish()`, обработка `.userCancelled`, `.pending`, ошибок; повторная загрузка
- [x] Публичное состояние/методы для SwiftUI (без `StoreKit` в Linux-сборке: `#if canImport(StoreKit)`), тесты чистой логики; сборка xtool с StoreKit

## UI (frontend)
- [x] Строка «Поддержать автора» в `SettingsScreen`
- [x] Лист `SupportAuthorSheet`: 3 варианта с ценами из StoreKit, выбор, «Поддержать», спиннер, «Спасибо за поддержку!», ошибка + «Повторить»
- [x] Строки в `App/Localization/{ru,en}.lproj`
- [ ] `designer`: в `s-support` состояние `pending` — кнопка «Закрыть» (закрывает лист), а не «Отмена»: ожидающую покупку StoreKit отменить нельзя, повторная покупка заблокирована

## Владелец / App Store Connect
- [ ] Создать 3 Consumable IAP с ID `dev.stead.app.support.small|medium|large`, цены ~100/500/1000 ₽ (App Store сам пересчитает валюты)
- [ ] Проверить покупку в TestFlight/Sandbox на iPhone (без реального списания)
