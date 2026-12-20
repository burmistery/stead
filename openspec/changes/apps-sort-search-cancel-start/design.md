# Изменения экрана «Приложения»: поиск, сортировка, остановка запуска

## Решения

- **Поиск**: `AppsSearchBar` — отдельное представление, владеющее `@FocusState` и `@State frame`; `OutsideTapDismiss` и кнопка «Отмена» живут внутри него. Родительский `AppsScreen` получает только `@Binding query` и не перерисовывает сетку при фокусе/клавиатуре. Сброс фокуса — по `tab != .apps` и `resetToken`.
- **Сортировка**: `AppsSort` (`name`, `lastOpened`, `added`) в `@AppStorage("stead.apps.sort")`; `AppOpenHistory` хранит `[id: timestamp]` в `UserDefaults` (`stead.apps.lastOpenedAt.v1`). Отметка ставится при открытии карточки/браузера/терминала и нажатии «Запустить», в `AppDetailScreen.onAppear` и групповом окне. Сортировка применяется к приложениям внутри секций «Работают»/«Остановлены», к группам и составу группы; при равенстве — по имени.
- **Остановка запуска**: UI-гейты используют `item.isRunning || controller.isStartingContainer(item.row)` и `controller.canStopContainer(item.row)`; кнопка показывает стоп-иконку и «Остановить» без спиннера. После нажатия `stoppingIDs`/`stopping` дают «Останавливается…» до подтверждения, отмены старта или ошибки; в деталях `stopping` сбрасывается по `onChange` `isRunning`/`isStarting`.
- **Группы**: `anyActive` включает запускающихся участников, поэтому кнопка «Остановить» доступна и во время запуска группы.
