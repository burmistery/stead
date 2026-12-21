# Telegram-бот @stead_app

Отдельный сервис поддержки Stead: принимает заявки об ошибках и предложения,
пересылает их владельцу `@burmistery`, показывает способы поддержать автора из
серверного `support.json` и отвечает на команды `/start` и `/cancel`.

Только Python 3 (стандартная библиотека, long polling через `urllib`), без
зависимостей от iOS-приложения, Swift и сторонних пакетов. Токен бота в
репозитории не хранится: он читается только из переменной окружения
`STEAD_BOT_TOKEN`.

## Файлы

- `bot/__main__.py`, `bot/service.py` — запуск, Telegram Bot API, обработка сообщений.
- `bot/logic.py` — чистая логика: меню, состояния, очередь заявок, разбор `support.json`.
- `bot/support.example.json` — шаблон реквизитов **без реальных данных**.
- `bot/tests/` — офлайн-тесты (`unittest`, без сети).
- `bot/state.json` — создаётся при работе рядом с сервисом (переопределяется
  `STEAD_BOT_STATE_FILE`); в `.gitignore`.
- `bot/support.json` — реальные реквизиты, в репозиторий не входят (`.gitignore`).

## Переменные окружения

| Переменная | Обязательна | Назначение |
|---|---|---|
| `STEAD_BOT_TOKEN` | да | Токен бота из BotFather. Только из окружения, никогда из репозитория. |
| `STEAD_BOT_OWNER_USERNAME` | нет | Username владельца без `@`; по умолчанию `burmistery`. |
| `STEAD_BOT_OWNER_CHAT_ID` | нет | Chat ID владельца числом; если задан, имеет приоритет над сохранённым после `/start`. |
| `STEAD_BOT_SUPPORT_FILE` | нет | Путь к `support.json`; по умолчанию `bot/support.json` рядом с сервисом. |
| `STEAD_BOT_STATE_FILE` | нет | Путь к JSON-состоянию; по умолчанию `bot/state.json` рядом с сервисом. |
| `STEAD_BOT_POLL_TIMEOUT` | нет | Таймаут long polling, секунды (1–60, по умолчанию 25). |
| `STEAD_BOT_API_BASE` | нет | Базовый URL API (по умолчанию `https://api.telegram.org`); нужен только для отладки. |

Указывайте `STEAD_BOT_OWNER_USERNAME` или `STEAD_BOT_OWNER_CHAT_ID` (лучше оба
не противоречащие): chat ID можно узнать, написав боту `/start` с аккаунта
`@burmistery` — бот ответит `chat_id: …` и запомнит его в `state.json`.

## Меню и сценарии

После `/start` бот показывает меню:

- **Сообщить об ошибке** — просит текст, пересылает владельцу (`@username`, id
  пользователя/чата и текст), отвечает подтверждением.
- **Предложить улучшение** — то же для предложений.
- **Поддержать автора** — показывает способы из `support.json` (текст, ссылки,
  QR-файлы отдельными сообщениями). Если файла нет или он не настроен — отвечает
  «Способы поддержки пока не настроены…» и не показывает мёртвую кнопку.
- **Написать автору** — просит текст и пересылает владельцу.
- `/cancel` — отменяет ожидание текста; повторный `/cancel` сообщает, что
  отменять нечего.

Если `chat_id` владельца ещё не известен (владелец не писал `/start` и
`STEAD_BOT_OWNER_CHAT_ID` не задан), заявки **не теряются**: они сохраняются в
`state.json` и досылаются владельцу после первого `/start` с `@burmistery` (или
после запуска с `STEAD_BOT_OWNER_CHAT_ID`). При ошибке отправки запись остаётся
в очереди до следующей попытки.

Автоматический приём платежей через Telegram Payments **пока не подключён**:
секция `payments` в `support.json` — только заготовка на будущее, бот её не
использует. Провайдер оплат и реквизиты не зашиты в код.

## `support.json`

Скопируйте шаблон `bot/support.example.json` в `support.json` (на VPS — в
`/etc/stead-bot/support.json`) и замените заглушки своими данными. Реальные
реквизиты в Git не коммитить. Структура:

```json
{
  "title": "Поддержать автора",
  "intro": "Спасибо, что хотите поддержать разработку Stead! Выберите удобный способ.",
  "methods": [
    {
      "name": "СБП",
      "details": "Перевод по СБП: номер телефона или ссылка",
      "qr_file": "qr-sbp.png",
      "note": "Комментарий к переводу"
    },
    {
      "name": "Boosty",
      "url": "https://boosty.to/ваш-профиль",
      "details": "Разовая поддержка или подписка"
    }
  ],
  "footer": "Спасибо за поддержку!",
  "payments": {
    "enabled": false,
    "provider": "",
    "provider_token_env": "",
    "note": "Заготовка для Telegram Payments"
  }
}
```

- `methods` — непустой список; у каждого способа `name` и хотя бы одно из
  `details`, `url`, `qr_file`, `note`.
- `url` — только `http://` или `https://`.
- `qr_file` — путь к файлу относительно каталога `support.json` (например,
  `qr-sbp.png` рядом с `/etc/stead-bot/support.json`) или абсолютный путь; файл
  отправляется отдельным фото. Если файла нет, способ показывается текстом,
  а в журнал пишется предупреждение.
- `payments` — необязательная заготовка; `enabled: true` сейчас ничего не
  включает, кроме предупреждения в `--check-config`.

## Установка на VPS

На машине разработки `api.telegram.org` недоступен (запросы зависают до
таймаута), поэтому бот запускается только на VPS с доступом в Telegram.

1. Скопируйте каталог `bot/` на VPS, например в `/opt/stead-bot/bot` (или
   склонируйте репозиторий и возьмите оттуда только `bot/`). Создайте
   системного пользователя и каталоги:

   ```bash
   sudo useradd --system --home-dir /opt/stead-bot --shell /usr/sbin/nologin steadbot
   sudo install -d -o steadbot -g steadbot -m 750 /opt/stead-bot
   sudo rsync -a --delete --exclude '__pycache__' bot/ /opt/stead-bot/bot/
   sudo chown -R steadbot:steadbot /opt/stead-bot
   ```

2. Создайте `/etc/stead-bot/env` с токеном (файл только для root, `chmod 600`):

   ```bash
   sudo install -d -o root -g steadbot -m 750 /etc/stead-bot
   sudo install -o root -g root -m 600 /dev/null /etc/stead-bot/env
   sudo nano /etc/stead-bot/env
   ```

   Содержимое (токен вставьте свой, не присылайте его в чат и не коммитьте):

   ```dotenv
   STEAD_BOT_TOKEN=<токен из BotFather>
   STEAD_BOT_OWNER_USERNAME=burmistery
   # Необязательно; можно не задавать — бот запомнит chat_id после /start владельца:
   # STEAD_BOT_OWNER_CHAT_ID=123456789
   STEAD_BOT_SUPPORT_FILE=/etc/stead-bot/support.json
   # Необязательно; по умолчанию состояние лежит в bot/state.json рядом с сервисом:
   # STEAD_BOT_STATE_FILE=/var/lib/stead-bot/state.json
   ```

   `STEAD_BOT_TOKEN` обязателен; без него сервис завершится с понятной ошибкой
   в журнале, не показывая токен.

3. Положите реквизиты поддержки в `/etc/stead-bot/support.json` (шаблон —
   `bot/support.example.json`) и QR-файлы рядом. Владелец сервиса `steadbot`
   должен иметь право читать `support.json` и QR-файлы:

   ```bash
   sudo cp bot/support.example.json /etc/stead-bot/support.json
   sudo nano /etc/stead-bot/support.json
   sudo chown root:steadbot /etc/stead-bot/support.json
   sudo chmod 640 /etc/stead-bot/support.json
   # если используете QR-файл:
   sudo cp qr-sbp.png /etc/stead-bot/qr-sbp.png
   sudo chown root:steadbot /etc/stead-bot/qr-sbp.png
   sudo chmod 640 /etc/stead-bot/qr-sbp.png
   ```

4. Создайте unit `/etc/systemd/system/stead-bot.service`:

   ```ini
   [Unit]
   Description=Stead Telegram support bot (@stead_app)
   After=network-online.target
   Wants=network-online.target

   [Service]
   User=steadbot
   Group=steadbot
   WorkingDirectory=/opt/stead-bot
   EnvironmentFile=/etc/stead-bot/env
   ExecStart=/usr/bin/python3 -m bot
   Restart=always
   RestartSec=5
   UMask=0077
   NoNewPrivileges=true
   PrivateTmp=true
   ProtectSystem=full
   ProtectHome=true

   [Install]
   WantedBy=multi-user.target
   ```

5. Проверьте конфигурацию без сети, затем запустите сервис:

   ```bash
   sudo bash -c 'set -a; . /etc/stead-bot/env; set +a; cd /opt/stead-bot && python3 -m bot --check-config'
   sudo systemctl daemon-reload
   sudo systemctl enable --now stead-bot
   sudo journalctl -u stead-bot -f
   ```

   `--check-config` проверяет токен, путь состояния, `support.json` и наличие
   QR-файлов, но не печатает токен и не обращается к `api.telegram.org`.

6. Напишите боту `/start` с аккаунта `@burmistery`: бот ответит приветствием и
   `chat_id`, запомнит его в состоянии и досылает накопившиеся заявки. Если
   хотите задать chat ID явно — впишите его в `STEAD_BOT_OWNER_CHAT_ID` в
   `/etc/stead-bot/env` и перезапустите `systemctl restart stead-bot`.

## Перевыпуск токена в BotFather

Если токен попал в переписку, лог или репозиторий — сразу перевыпустите его:

1. Откройте в Telegram чат с **@BotFather**.
2. Отправьте `/revoke`, выберите бота `@stead_app` (или `/mybots` → `@stead_app`
   → **API Token** → **Revoke current token**).
3. BotFather выдаст новый токен. Старый после `/revoke` перестаёт работать.
4. Замените строку `STEAD_BOT_TOKEN=...` в `/etc/stead-bot/env` (не присылайте
   токен в чат и не коммитьте), затем:

   ```bash
   sudo systemctl restart stead-bot
   sudo journalctl -u stead-bot -n 20 --no-pager
   ```

   В журнале не должно быть строк `telegram` URL с токеном: сервис его не
   выводит.

## Запуск вручную и тесты (офлайн)

Из корня репозитория (или из каталога, где лежит пакет `bot/`):

```bash
python3 -m unittest discover -s bot/tests -v
```

Тесты используют подменённый Telegram API и временные файлы, сеть не нужна.
Запуск сервиса без systemd (после экспорта переменных окружения):

```bash
set -a; . /etc/stead-bot/env; set +a
cd /opt/stead-bot
python3 -m bot
```

Для локальной проверки логики на машине разработки не задавайте реальный токен:
используйте `STEAD_BOT_TOKEN=dummy` только с `--check-config` или тестами;
`python3 -m bot` с real-токеном с этой машины не запускайте — `api.telegram.org`
недоступен.
