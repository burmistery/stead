# Решения

- DHI-записи определяются по `namespace == "dhi"` / `fullName.hasPrefix("dhi/")`; ссылка — `https://hub.docker.com/hardened-images/catalog/dhi/<repo>` (проверено: 200 для dhi/cilium, dhi/envoy, dhi/external-dns; `/r/dhi/...` — 404).
- Официальные образы: `/library/<name>` или одиночное имя → `/_/<name>`; обычные — `/r/<namespace>/<name>`; owner с точкой/двоеточием (ghcr.io, quay.io) — не Docker Hub, ссылку не строить.
- Путь всегда в нижнем регистре, чтобы `dhi/Cilium`/`dhi/ExternalDNS` из старого парсера не давали 404; правильные slug-имена `dhi/external-dns` и `dhi/envoy-gateway` возвращает `dev` в парсере (§2.39).
