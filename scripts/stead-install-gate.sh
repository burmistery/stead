#!/usr/bin/env bash
# Гейт сборки .ipa и установки на iPhone для агентов dev и frontend.
#
# Запускать только через него:
#   ./scripts/stead-install-gate.sh                  — проверить очередь (0 — IDLE, 1 — BUSY)
#   ./scripts/stead-install-gate.sh --run make install
#   ./scripts/stead-install-gate.sh --run make ipa
#
# IDLE выставляется, когда одновременно:
#   - нет queued-сообщений/поручений в очередях профилей dev и frontend;
#   - нет незакрытых доставок между агентами в обоих профилях;
#   - нет незакоммиченных правок кода (App/Sources/Stead, Sources/SteadCore, guest/agent, .packages);
#   - не идёт другая сборка/установка (xtool/swift-build/make ipa/make install).
# С --run команда выполняется под общим lock, чтобы два агента не собирали/не ставили ipa одновременно.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

reasons=()

dirty="$(git status --porcelain -- App/Sources/Stead Sources/SteadCore guest/agent .packages 2>/dev/null || true)"
if [ -n "$dirty" ]; then
    reasons+=("есть незакоммиченные правки кода — сначала закончите и закоммитьте: $(printf '%s' "$dirty" | head -3 | tr '\n' '; ')")
fi

running="$(ps -eo pid=,comm=,args= | awk '
    $2 ~ /^(bash|sh|zsh|grep|awk|ps)$/ { next }
    $0 ~ /(^|[[:space:]\/])make([[:space:]][^[:space:]]+)*[[:space:]](ipa|install)([[:space:]]|$)|xtool dev build|swift-build|swift-frontend/ { print }
' || true)"
if [ -n "$running" ]; then
    reasons+=("уже идёт сборка/установка: $(printf '%s' "$running" | head -2 | tr '\n' '; ')")
fi

while IFS= read -r line; do
    [ -n "$line" ] && reasons+=("$line")
done < <(python3 - "$HOME/.hermes/profiles" <<'PY'
import glob
import json
import os
import sqlite3
import sys

profiles_root = sys.argv[1]
for profile in ("dev", "frontend"):
    root = os.path.join(profiles_root, profile)
    db = os.path.join(root, "state.db")
    if os.path.exists(db):
        try:
            con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
            rows = con.execute(
                "select admission_id, intent, payload_json from session_admissions "
                "where status = 'queued' order by seq"
            ).fetchall()
            con.close()
        except Exception:
            rows = []
        for admission_id, intent, payload in rows:
            try:
                data = json.loads(payload or "{}")
            except Exception:
                data = {}
            automation = data.get("local_automation_v1") or {}
            # Служебные уведомления о завершении фонового процесса не считаем
            # работой в очереди; пользовательские и агентские сообщения — да.
            if automation.get("display_kind") == "process_complete":
                continue
            text = str(data.get("text") or automation.get("display_text") or "")[:120]
            print(f"{profile}: в очереди сообщение/поручение ({intent}, {admission_id[:8]}): {text}")
    receipts = os.path.join(root, "runtime", "bot_live_delivery", "*.json")
    for path in glob.glob(receipts):
        try:
            with open(path, encoding="utf-8") as handle:
                receipt = json.load(handle)
        except Exception:
            continue
        status = receipt.get("status")
        if status in ("queued", "claimed", "canonical", "pending"):
            author = (receipt.get("author") or {}).get("name") or (receipt.get("author") or {}).get("id") or "?"
            print(f"{profile}: незакрытая доставка от {author} (status={status}, {os.path.basename(path)[:24]})")
PY
)

if [ "${#reasons[@]}" -gt 0 ]; then
    echo "СТАТУС: BUSY — сборку ipa и установку на iPhone сейчас не запускать:"
    for reason in "${reasons[@]}"; do
        echo "  - $reason"
    done
    echo "Доделайте работу/дождитесь второго агента; затем повторите проверку."
    exit 1
fi

if [ "${1:-}" = "--run" ]; then
    shift
    if [ "$#" -eq 0 ]; then
        echo "Использование: $0 --run <команда...>" >&2
        exit 2
    fi
    lock="${HOME}/.hermes/profiles/.stead-install.lock"
    exec 9>"$lock"
    if ! flock -n 9; then
        echo "СТАТУС: BUSY — другая сборка/установка уже выполняется (lock $lock)"
        exit 1
    fi
    echo "СТАТУС: IDLE — запускаю: $*"
    exec "$@"
fi

if [ "$#" -gt 0 ]; then
    echo "Использование: $0 [--run <команда...>]" >&2
    exit 2
fi
echo "СТАТУС: IDLE — очереди dev/frontend пусты, незакоммиченных правок кода нет; можно собирать ipa и ставить на iPhone."
exit 0
