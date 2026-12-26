# Что проверить в Stead первым: список образов с минимальными настройками

Для ручной проверки ядра на устройстве (19.12). Все образы ниже публикуют
`linux/arm64` — проверено `skopeo inspect --raw` (18.12). В самом Stead ни один не
запускался: живой прогон — за владельцем.

Принципы «минимальных настроек»: только образ, один порт, лимит памяти, где надо —
том; переменные среды не требуются. Помни: **«Доступ из локальной сети» по
умолчанию выключен** — открывать во встроенном браузере по `http://127.0.0.1:<порт>`;
для проверки с другого устройства переключатель включается в настройках контейнера.

## Очередь 1 — ядро, порты, браузер, тома (5–10 минут)

| Образ | Порт (хост:конт.) | Память | Что проверяем |
|---|---|---|---|
| `nginx:alpine` | 8081:80 | 64 МБ | самое начало: скачался → запустился → страница в браузере |
| `traefik/whoami` | 8082:80 | 32 МБ | порт проброшен верно: whoami отдаёт заголовки и адрес запроса |
| `corentinth/it-tools` | 8083:80 | 128 МБ | тяжёлый JS в WebView: не рассыпается ли интерфейс |
| `filebrowser/filebrowser` | 8084:80 | 128 МБ | том `/srv`, загрузка файла, сохраняется ли после перезапуска |
| `neosmemo/memos` | 8085:5230 | 128 МБ | том `/var/opt/memos`, запись живёт после рестарта |
| `amir20/dozzle` | 8086:8080 | 64 МБ | логи контейнеров из UI (второй взгляд на журналы) |

## Очередь 2 — тяжёлые приложения и память

| Образ | Порт | Память | Что проверяем |
|---|---|---|---|
| `bkimminich/juice-shop` | 8087:3000 | 512 МБ | Node-приложение: старт, отклик, потребление памяти |
| `louislam/uptime-kuma` | 8088:3001 | 256 МБ | том `/app/data`, SQLite, фоновый процесс внутри |
| `codercom/code-server` | 8089:8080 | 512 МБ | web-IDE — самый честный тест «тяжело, но работает» |

## Очередь 3 — новые возможности (группы, API, Portainer, ИИ)

| Образ | Порт | Память | Что проверяем |
|---|---|---|---|
| `portainer/portainer-ce` | 9000:9000 | 256 МБ | контейнер **в группе** видит `stead-api:2375` и управляет только своей группой |
| две штуки `traefik/whoami` в одной группе | 8090, 8091 | по 32 МБ | резолв имён участников группы: `curl http://<имя>:80` из соседа |
| `ghcr.io/sipeed/picoclaw` | 8092:18800 | 128 МБ | веб-лоаунчер; env `PICOCLAW_GATEWAY_HOST=0.0.0.0` (иначе только loopback) |
| `ollama/ollama` | 8093:11434 | 1024 МБ | «число на экране»: токены/с на маленькой модели |

## Очередь 4 — хайп и игры (по желанию)

| Образ | Порт | Память | Что проверяем |
|---|---|---|---|
| `kasmweb/doom:1.16.0` | 8094:6901 (https) | 512 МБ | VNC без GPU: кадры/с |
| `itzg/minecraft-server` | 8095:25565 | 1024 МБ | игровой сервер на 1–2 игроков |

## Чего в этот список не ставим

- `vulnerables/web-dvwa`, `cm2network/steamcmd` — только amd64; `dockurr/windows` —
  нужен `/dev/kvm`. Эмуляции `binfmt`+`qemu-user` в Stead нет.
- `adguard/adguardhome`, `pihole/pihole` — как DNS для всей сети требуют 53-й порт
  и режим `host`, а `--network` приложение не даёт.
- Всё, что требует `--device`, `--privileged`, нескольких томов или compose.

## Как добавлять (одно и то же для всех)

«+» → образ → порт `хост:контейнер` → лимит памяти → создать → запустить →
открыть во встроенном браузере `http://127.0.0.1:<порт>`. С другого устройства —
сначала включить «Доступ из локальной сети» в настройках контейнера.

## Проверка своих реестров: образы, которых нет на Docker Hub (только ghcr.io)

Проверено 21.12: на Docker Hub таких репозиториев **404**, на `ghcr.io` есть и
публикуют `linux/arm64`. Публичные пакеты ghcr тянутся анонимно, поэтому вход в
реестр нужен только для приватных; для проверки добавления реестра — адрес
`ghcr.io`, логин GitHub + PAT (`read:packages`).

| Образ | Порт | Память | Что это | Требует настройки |
|---|---|---|---|---|
| `ghcr.io/pocket-id/pocket-id:latest` | 1411 | 64 МБ | вход по passkey для своих сервисов | лёгкий, 1 порт — лучший первый тест ghcr |
| `ghcr.io/linkwarden/linkwarden:latest` | 3000 | 512 МБ | закладки с архивом страниц | нужна БД (Postgres) — тяжелее |
| `ghcr.io/mealie-recipes/mealie:latest` | 9000 | 256 МБ | рецепты и план меню | sqlite внутри тома `/app/data` |
| `ghcr.io/karakeep-app/karakeep:latest` | 3000 | 512 МБ | закладки с ИИ-тегами | нужна БД/хранилище |
| `ghcr.io/open-webui/open-webui:main` | 8080 | 512 МБ | веб-чат к ollama | указывает на ollama по URL |
| `ghcr.io/home-assistant/home-assistant:stable` | 8123 | 512 МБ | умный дом | том `/config` |
| `ghcr.io/paperless-ngx/paperless-ngx:latest` | 8000 | 1024 МБ | архив документов | стек из нескольких контейнеров |
| `ghcr.io/immich-app/immich-server:release` | 2283 | 1024 МБ | фото/видео как Google Photos | нужна БД + machine-learning |

Если нужен ровно один контейнер без БД и env — берите `pocket-id` (порт 1411) или
`home-assistant` (порт 8123): остальные ghcr-приложения либо тянут за собой
Postgres, либо требуют ссылок на соседей.

## Docker Hub: что реально требует авторизации

Публичных образов, которые Docker Hub помечает «только после входа», в каталоге
нет: любой публичный репозиторий тянется анонимно. Авторизация нужна в трёх
случаях (проверено по <https://docs.docker.com/docker-hub/usage/pulls/>, 21.12):

1. **Лимит анонимных загрузок** — 100 пуллов за 6 часов на IPv4 (или IPv6 /64);
   с бесплатным аккаунтом (Personal, вход выполнен) — 200; Pro/Team/Business —
   без лимита. Анонимный предел даёт `429 toomanyrequests`.
2. **Приватный репозиторий** — виден и тянется только с логином. Тест: создать
   приватный репозиторий в своём аккаунте Hub (например через `podman push` или
   `skopeo copy` с локальной машины) и тянуть его из Stead без входа (должен
   отказать) и с входом (должен скачаться).
3. **Пакеты организаций с ограничением доступа** (Image Access Management у
   Docker Business) — их анонимно не видно; примеров в публичном каталоге нет.

Практичный сценарий проверки без пуша: залогиниться в Docker Hub в
`Реестры` → `docker.io`, затем скачать заведомо существующий образ и убедиться,
что запрос уходит с токеном (в логах — не 429 и не `401`), а без входа тот же
образ после исчерпания лимита даёт понятную ошибку «лимит Docker Hub» с кнопкой
«Войти в Docker Hub».

## Сценарии проверки реестров (6 шагов)

Проверено `skopeo --no-creds` 21.12: `traefik/whoami:latest` и
`ghcr.io/pocket-id/pocket-id:latest` тянутся **без всякой авторизации** (на машине
учётных данных нет). А вот «B» и «D» — приватные, их в публичном каталоге не
найти: приватный репозиторий Docker Hub и приватный пакет ghcr видны только их
владельцу. Их надо создать — на этой машине есть `podman`, им и пушить.

| # | Реестр | Авторизация | Образ | Ожидание |
|---|---|---|---|---|
| 1 | Docker Hub | нет | `traefik/whoami:latest` (A) | скачивается |
| 2 | Docker Hub | нет | `docker.io/<hub-user>/stead-private:latest` (B) | **не** скачивается: 401/403, плашка «нужен вход» с кнопкой «Войти в Docker Hub» |
| 3 | Docker Hub | да (Pat + логин) | `docker.io/<hub-user>/stead-private:latest` (B) | скачивается |
| 4 | ghcr.io | нет | `ghcr.io/pocket-id/pocket-id:latest` (C) | скачивается |
| 5 | ghcr.io | нет | `ghcr.io/<gh-user>/stead-private:latest` (D) | **не** скачивается: 401/403, плашка «нужен вход» с кнопкой «Войти в реестр» |
| 6 | ghcr.io | да (GitHub-логин + PAT) | `ghcr.io/<gh-user>/stead-private:latest` (D) | скачивается |

### Как сделать B (приватный репозиторий Docker Hub)

1. hub.docker.com → Repositories → **Create repository** → имя `stead-private`,
   visibility **Private**.
2. В аккаунте: Account settings → Security → **New access token** с правами
   **Read & Write** (read-only токен приватный репозиторий не отдаст).
3. На машине:
   ```sh
   podman login docker.io -u <hub-user>            # пароль — access token
   podman pull docker.io/traefik/whoami:latest
   podman tag docker.io/traefik/whoami:latest docker.io/<hub-user>/stead-private:latest
   podman push docker.io/<hub-user>/stead-private:latest
   skopeo inspect --no-creds docker://docker.io/<hub-user>/stead-private:latest   # должно упасть
   ```
   Для проверки в Stead: логин = `<hub-user>`, пароль = access token.

### Как сделать D (приватный пакет ghcr.io)

1. GitHub → Settings → Developer settings → Personal access tokens → classic
   -> `write:packages`, `read:packages` (можно + `delete:packages`) или
   fine-grained с доступом Packages read/write.
2. На машине:
   ```sh
   echo $GH_PAT | podman login ghcr.io -u <gh-user> --password-stdin
   podman tag docker.io/traefik/whoami:latest ghcr.io/<gh-user>/stead-private:latest
   podman push ghcr.io/<gh-user>/stead-private:latest
   skopeo inspect --no-creds docker://ghcr.io/<gh-user>/stead-private:latest     # должно упасть
   ```
3. GitHub → профиль → Packages → пакет → Settings → Visibility: **Private** (у
   пользовательских пакетов обычно и так private, проверить и оставить).
   В Stead: адрес реестра `ghcr.io`, логин = `<gh-user>`, пароль = PAT.

### Что смотреть в Stead на шагах 2 и 5

- Плашка/экран ошибки объясняет причину (не «ошибка» вообще) и даёт кнопку
  «Войти в Docker Hub» / «Войти в реестр» с переходом в `s-registries` — по
  §1.18 ui-requirements.md.
- Секрет в UI и журналах только маской `••••1f2e`.
- После входа повторное скачивание того же образа проходит без пересоздания
  контейнера.

## Лёгкие и интересные образы (без X11/VNC/GPU, всё в браузере)

Отбор 21.12 по просьбе владельца: тяжёлые (kasmweb/doom, linuxserver/retroarch,
kasmweb/*, Xvfb+noVNC) исключены. Все ниже — `linux/arm64`, проверено
`skopeo --no-creds`; размер — сжатый образ arm64 из Docker Hub API (21.12).

### Код и терминал
| Образ | Размер | Порт | Память | Что это |
|---|---|---|---|---|
| `gitpod/openvscode-server:latest` | 190 МБ | 3000 | 384 МБ | VS Code в браузере (то, о чём говорил владелец); без X11 |
| `tsl0922/ttyd:latest` | 7 МБ | 7681 | 64 МБ | терминал в браузере, один бинарь на C |
| `corentinth/it-tools:latest` | 28 МБ | 8083 | 128 МБ | 80 инструментов разработчика (статика + nginx) |
| `mpepping/cyberchef:latest` | 116 МБ | 8084 | 128 МБ | CyberChef — кодировки, хэши |
| `sosedoff/pgweb:latest` | — | 8081 | 32 МБ | GUI к Postgres (Go) |
| `yuzutech/kroki:latest` | — | 8000 | 128 МБ | диаграммы из текста |
| `hugomods/hugo:exts` | — | 1313 | 128 МБ | статический сайт (Go) |

### Полезное на каждый день (Go/Rust/статика — самые лёгкие)
| Образ | Размер | Порт | Память | Что это |
|---|---|---|---|---|
| `traefik/whoami:latest` | 4 МБ | 80 | 8 МБ | отладочный HTTP |
| `sigoden/dufs:latest` | 2 МБ | 5000 | 16 МБ | файлы + загрузка, Rust |
| `axllent/mailpit:latest` | 14 МБ | 8025 | 24 МБ | мыло-ловушка |
| `arp242/goatcounter:latest` | 16 МБ | 8080 | 32 МБ | аналитика без cookies |
| `glanceapp/glance:latest` | 9 МБ | 8080 | 32 МБ | дашборд-стартовая |
| `miniflux/miniflux:latest` | 18 МБ | 8080 | 64 МБ | RSS-читалка (Go) |
| `amir20/dozzle:latest` | 28 МБ | 8080 | 16 МБ | логи контейнеров |
| `neosmemo/memos:stable` | 28 МБ | 5230 | 64 МБ | заметки |
| `danielszabo99/microbin:latest` | 48 МБ | 8080 | 16 МБ | pastebin (Rust) |
| `privatebin/nginx-fpm-alpine:latest` | 44 МБ | 8080 | 64 МБ | pastebin с шифрованием на клиенте |
| `vikunja/vikunja:latest` | 53 МБ | 3456 | 128 МБ | задачи |
| `searxng/searxng:latest` | 96 МБ | 8080 | 256 МБ | свой поиск |
| `vaultwarden/server:latest` | 97 МБ | 80 | 64 МБ | пароли (для passkey нужен TLS) |
| `openspeedtest/latest` | 108 МБ | 3000 | 32 МБ | спидтест |
| `stonith404/pingvin-share:latest` | 174 МБ | 3000 | 64 МБ | файлы по ссылке (WeTransfer) |
| `ghcr.io/pocket-id/pocket-id:latest` | — | 1411 | 32 МБ | passkey-вход |
| `ghcr.io/sipeed/picoclaw:latest` | — | 18800 | 20 МБ | ИИ-агент на Go (веб-лоаунчер) |
| `henrygd/beszel:latest` | — | 8090 | 128 МБ | мониторинг (Go) |
| `crazymax/diun:latest` | — | — | 16 МБ | следит за новыми тегами |

### Игры — только те, где считает браузер (без VNC)
- `linuxserver/emulatorjs:1.9.2` — «retroarch-web»-аналог: эмуляция идёт в JS
  Safari, гость отдаёт статику. **Проверено через Docker Hub API: arm64 есть,
  образ ~282 МБ.** Браузерная эмуляция, X11/VNC не нужен.
- `kasmweb/doom`, `linuxserver/retroarch`, любые `kasmweb/*` и `Xvfb+noVNC` —
  **исключены** как тяжёлые (VNC-стек + софтверный рендер).

## Ещё лёгкие образы (размеры — сжатый arm64 из Docker Hub API, 21.12)

### До 30 МБ — совсем крошки
| Образ | Размер | Порт | Что это |
|---|---|---|---|
| `dxflrs/garage:v1.1.0` | 9 МБ | 3900/3902 | S3-совместимое хранилище на Rust |
| `library/registry:2` | 9 МБ | 5000 | свой Docker-реестр |
| `listmonk/listmonk` | 13 МБ | 9000 | рассылки и подписчики (Go), нужна Postgres |
| `filebrowser/filebrowser` | 15 МБ | 80 | файлы по сети (том `/srv`) |
| `library/redis:7-alpine` | 16 МБ | 6379 | кэш/очереди |
| `valkey/valkey:8-alpine` | 17 МБ | 6379 | свободный форк Redis |
| `library/caddy:2-alpine` | 22 МБ | 80 | веб-сервер + авто-HTTPS + статика |
| `nginxdemos/hello` | 21 МБ | 80 | «порт живой?» — страница-hello |
| `library/nginx:alpine` | 27 МБ | 80 | статика |

### 30–130 МБ
| Образ | Размер | Порт | Что это |
|---|---|---|---|
| `rclone/rclone` | 30 МБ | — | монтирование/раздача (в т.ч. WebDAV/HTTP) |
| `portainer/portainer-ce` | 39 МБ | 9000 | Docker GUI (в группе) |
| `excalidraw/excalidraw` | 42 МБ | 80 | доска для схем |
| `nicolargo/glances` | 47 МБ | 61208 | системный монитор в браузере |
| `library/adminer` | 48 МБ | 8080 | GUI к БД |
| `linuxserver/librespeed` | 61 МБ | 80 | спидтест (лёгкая альтернатива openspeedtest) |
| `sosedoff/pgweb` | 63 МБ | 8081 | GUI к Postgres |
| `gitea/gitea` | 69 МБ | 3000 | свой git |
| `bellamy/wallos` | 72 МБ | 80 | трекер подписок |
| `library/mariadb:11` | 97 МБ | 3306 | база |
| `wallabag/wallabag` | 109 МБ | 80 | «прочитать позже» |
| `library/postgres:16-alpine` | 111 МБ | 5432 | база |
| `actualbudget/actual-server` | 116 МБ | 5006 | бюджет |
| `jgraph/drawio` | 124 МБ | 8080 | диаграммы |

### 130–360 МБ (ещё «влезает», но уже не крошка)
| Образ | Размер | Порт | Что это |
|---|---|---|---|
| `louislam/uptime-kuma` | 145 МБ | 3001 | мониторинг сервисов |
| `zadam/trilium` | 153 МБ | 8080 | иерархические заметки |
| `requarks/wiki:2` | 164 МБ | 3000 | вики (нужна БД) |
| `dbgate/dbgate` | 170 МБ | 3000 | GUI к SQL/NoSQL |
| `library/ghost:5-alpine` | 178 МБ | 2368 | блог |
| `linuxserver/emulatorjs` | 268 МБ | 3000 | ретро-игры в браузере (JS) |
| `chrislusf/seaweedfs` | 275 МБ | 9333 | S3/файловое хранилище |
| `netdata/netdata` | 352 МБ | 19999 | графики ресурсов |

### Отдельно — оффлайн-Википедия (ghcr.io, размер не измерял)
- `ghcr.io/kiwix/kiwix-tools:latest` — `linux/arm64` есть (проверено
  `skopeo`), отдаёт ZIM-архивы (Википедия, словари) через встроенный сервер.
  Образ в Docker Hub отсутствует, то есть ещё и тест своего реестра.

### Что точно не «лёгкое» (для ориентира)
Java/Python-тяжеловесы без нужды: `stirlingtools/stirling-pdf` 655 МБ,
`gotenberg/gotenberg` 617 МБ, `netdata` 352 МБ, `searxng` 96 МБ (но 256 МБ RAM);
всё с VNC/GPU — `kasmweb/*`, `linuxserver/retroarch`.

## Расширенный список приложений (все с linux/arm64, проверено skopeo)

### Базовое, «ставится за минуту» (без тома и env)
| Образ | Порт | Память | Что это |
|---|---|---|---|
| `traefik/whoami` | 8081 | 32 МБ | отладочный HTTP-ответ (заголовки, адрес) |
| `nginx:alpine` | 8082 | 64 МБ | статика / первая страница |
| `corentinth/it-tools` | 8083 | 128 МБ | 80 инструментов для разработчика |
| `mpepping/cyberchef` | 8084 | 128 МБ | CyberChef — кодировки, хэши |
| `excalidraw/excalidraw` | 8085 | 128 МБ | доска для рисования схем |
| `jgraph/drawio` | 8086 | 128 МБ | диаграммы мышкой |
| `stirlingtools/stirling-pdf` | 8087 | 512 МБ | PDF: склеить/разрезать/OCR |
| `openspeedtest/latest` | 8088 | 64 МБ | спидтест в браузере |
| `ghcr.io/...` см. выше | — | — | для проверки реестров |

### Дом и быт
| Образ | Порт | Память | Что даёт |
|---|---|---|---|
| `neosmemo/memos` | 8089 (5230) | 128 МБ | заметки (том `/var/opt/memos`) |
| `filebrowser/filebrowser` | 8090 | 128 МБ | файлы по сети (том `/srv`) |
| `sigoden/dufs` | 8091 | 32 МБ | файлы + загрузка, один бинарь |
| `drakkan/sftpgo` | 8092 | 64 МБ | SFTP/WebDAV/FTP с веб-админкой |
| `sissbruecker/linkding` | 8093 (9090) | 256 МБ | закладки |
| `freshrss/freshrss` | 8094 | 128 МБ | RSS |
| `actualbudget/actual-server` | 8095 (5006) | 128 МБ | бюджет |
| `bellamy/wallos` | 8096 | 64 МБ | трекер подписок |
| `vikunja/vikunja` | 8097 (3456) | 128 МБ | задачи |
| `johannesjo/super-productivity` | 8098 | 128 МБ | время/помодоро |
| `tomsquest/docker-radicale` | 8099 (5232) | 32 МБ | CalDAV/CardDAV для iPhone |
| `linuxserver/grocy` | 8100 | 128 МБ | продукты, сроки годности, дела |
| `wger/server` | 8101 (8000) | 256 МБ | тренировки и дневник питания |
| `linuxserver/babybuddy` | 8102 | 128 МБ | сон/кормление/подгузники |
| `ghcr.io/hay-kot/homebox` | 8103 (7745) | 128 МБ | инвентарь вещей, гарантии |
| `libretranslate/libretranslate` | 8104 (5000) | 512 МБ | перевод без внешних сервисов |
| `ghcr.io/navidrome/navidrome` | 8105 (4533) | 256 МБ | своя музыка на телефон |
| `gotson/komga` | 8106 (25600) | 512 МБ | комиксы/манга |
| `ghcr.io/diced/zipline` | 8107 (3000) | 128 МБ | быстро отдать файл по ссылке |

### Для айтишника и мониторинга
| Образ | Порт | Память | Что это |
|---|---|---|---|
| `amir20/dozzle` | 8108 | 64 МБ | логи контейнеров в браузере |
| `louislam/uptime-kuma` | 8109 (3001) | 256 МБ | мониторинг сервисов |
| `netdata/netdata` | 8110 | 512 МБ | графики ресурсов |
| `nicolargo/glances` | 8111 | 128 МБ | системный монитор в браузере |
| `crazymax/diun` | 8112 | 64 МБ | следит за новыми тегами образов |
| `ghcr.io/gethomepage/homepage` | 8113 | 64 МБ | дашборд-стартовая страница |
| `linuxserver/heimdall` | 8114 | 128 МБ | ещё один дашборд |
| `searxng/searxng` | 8115 | 128 МБ | свой поиск без слежки |
| `traefik:v3.1` | 8116 | 128 МБ | обратный прокси (нужен конфиг) |
| `portainer/portainer-ce` | 8117 (9000) | 256 МБ | GUI Docker (в группе!) |

### Разработка, данные, git
| Образ | Порт | Память | Что это |
|---|---|---|---|
| `codercom/code-server` | 8118 | 512 МБ | VS Code в браузере |
| `hoppscotch/hoppscotch` | 8119 (3000) | 256 МБ | API-клиент в браузере |
| `gitea/gitea` | 8120 (3000) | 256 МБ | свой git |
| `sosedoff/pgweb` | 8121 (8081) | 32 МБ | GUI к Postgres |
| `dbgate/dbgate` | 8122 | 128 МБ | GUI к SQL/NoSQL |
| `adminer` | 8123 | 64 МБ | самый простой GUI к БД |
| `postgres:16-alpine` | 8124 (5432) | 256 МБ | база (том) |
| `redis:7-alpine` | 8125 (6379) | 64 МБ | кэш/очереди |
| `mariadb:11` | 8126 (3306) | 256 МБ | база (том) |
| `getmeili/meilisearch` | 8127 (7700) | 256 МБ | поиск |
| `verdaccio/verdaccio` | 8128 (4873) | 128 МБ | свой npm-реестр |
| `registry:2` | 8129 (5000) | 128 МБ | свой Docker-реестр |
| `yuzutech/kroki` | 8130 (8000) | 128 МБ | диаграммы из текста |
| `gristlabs/grist` | 8131 (8484) | 512 МБ | таблицы с формулами |
| `nocodb/nocodb` | 8132 (8080) | 512 МБ | no-code база |
| `docmost/docmost` | 8133 (3000) | 512 МБ | вики с редактором |
| `outlinewiki/outline` | 8134 (3000) | 512 МБ | командная вики (нужна БД) |
| `zadam/trilium` | 8135 | 128 МБ | иерархические заметки |

### Хайп: ИИ и автоматизация
| Образ | Порт | Память | Что видно на экране |
|---|---|---|---|
| `ollama/ollama` | 8136 (11434) | 1024 МБ | токены/с |
| `onerahmet/openai-whisper-asr-webservice` | 8137 (9000) | 1024 МБ | расшифровка речи |
| `docker.n8n.io/n8nio/n8n` | 8138 (5678) | 256 МБ | автоматизация «если — то» |
| `flowiseai/flowise` | 8139 (3000) | 512 МБ | LLM-цепочки мышкой |
| `qdrant/qdrant` | 8140 (6333) | 512 МБ | векторная база |
| `chromadb/chroma` | 8141 (8000) | 512 МБ | векторная база |

### Игры, хакерское
| Образ | Порт | Память | Что это |
|---|---|---|---|
| `kasmweb/doom:1.16.0` | 8142 (6901, https) | 512 МБ | DOOM в браузере |
| `linuxserver/retroarch` | 8143 | 512 МБ | ретро-консоли |
| `itzg/minecraft-server` | 25565 | 1024 МБ | сервер 1–2 игроков |
| `factoriotools/factorio` | 34197/udp | 512 МБ | Factorio-сервер |
| `bkimminich/juice-shop` | 8144 (3000) | 512 МБ | OWASP-стенд с заданиями |
| `kalilinux/kali-rolling` | терминал | 512 МБ | Kali, тулзы через `apt` |
| `instrumentisto/nmap` | терминал | 64 МБ | сканы |
| `secsi/sqlmap` | терминал | 128 МБ | sqlmap |

Ни один из этих образов в Stead не запускался — это список к ручной проверке;
порты и лимиты — предложение, не замер.
