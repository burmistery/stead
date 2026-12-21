# Задачи

## SwiftUI (сделано)

- [x] `ExitNoticeStore` (UserDefaults `stead.exitErrorNotices.v1`): `apply`/`acknowledge`/`resolve`, запись кода выхода и признака «замечено»
- [x] `AppItem.hasUnseenExitError` и `AppItem.exitErrorCodeForBanner`; `appLaunchPhase` возвращает `.failed` по неподтверждённой ошибке (не зависит от кэша Docker/ядра)
- [x] `AppsScreen`: `.onAppear`/`.onChange(of: exitObservation)` передают выходы в хранилище; `AppBlockView`/`GroupBlockView` наблюдают `ExitNoticeStore`
- [x] `AppDetailScreen`: открытие настроек подтверждает ошибку; баннер «Приложение вылетело» показывает код из сохранённой записи и при выключенном ядре
- [x] Запуск приложения снимает прежнюю ошибку (`RecentErrorStopStore.markManualStart` → `resolve`)
- [x] `make build` — без ошибок и предупреждений, `make test-fast` — 216/216

## Требования и макет

- [ ] `designer`: обновить описание красного индикатора в `docs/design/stead-ui.html` (`META.apps`/`META.appDetail`) и `docs/design/ui-concept.md` — в очереди

## Проверка на iPhone (владелец)

- [ ] Выход пикокло с ненулевым кодом: красная точка не пропадает при обновлении списка и выключении ядра
- [ ] Открытие настроек: баннер с кодом есть, после возврата в список точка погасла
- [ ] Запуск приложения: точка гаснет; повторный ненулевой выход снова показывает красную точку
