# Задачи: native-swipe-delete

- [x] 1. Требования: `ui-requirements.md` §1.36 п.5, §1.70 (замена), §1.90
- [x] 2. Удалить кастомный `SwipeDeleteRow` из `RunOptions.swift`
- [x] 3. Форма приложения — нативный `List` (`ContainerFormScreen`): секции,
      `cardRow`, `formSectionHeader`, `addressFooter`, `DeleteAppRow(showsCard:)`
- [x] 4. Свайп-удаление строк портов, томов и параметров —
      `.swipeActions(edge: .trailing, allowsFullSwipe: true)` +
      `Button(role: .destructive)`
- [x] 5. Сборка `make build` (без `warning:`) и `make test-fast`
- [x] 6. `designer`: описать в `stead-ui.html`/`ui-concept.md`, что свайп-удаление
      строк — штатный жест iOS (`List`), а не выезжающая кнопка; секции формы —
      нативный сгруппированный список (сделано, `9be40fe`)
- [ ] 7. Проверка владельцем на iPhone: короткий свайп (системная «Удалить»),
      полный свайп, свайп-удаление доп. порта, папки, параметра; прокрутка формы
      и клавиатура
