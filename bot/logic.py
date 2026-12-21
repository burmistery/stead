"""Чистая логика Telegram-бота: меню, состояния, очередь заявок, support.json.

Модуль не обращается к сети и не импортирует HTTP-клиент Telegram: всё
тестируется офлайн. Работа с Telegram Bot API — в ``service.py``.
"""

from __future__ import annotations

import json
import os
import tempfile
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Collection, Mapping

# Пункты меню (ReplyKeyboardMarkup) и соответствующие виды заявок.
MENU_BUG = "Сообщить об ошибке"
MENU_IMPROVEMENT = "Предложить улучшение"
MENU_SUPPORT = "Поддержать автора"
MENU_LETTER = "Написать автору"

MENU_BUTTONS: tuple[str, ...] = (
    MENU_BUG,
    MENU_IMPROVEMENT,
    MENU_SUPPORT,
    MENU_LETTER,
)

KIND_BUG = "bug"
KIND_IMPROVEMENT = "improvement"
KIND_LETTER = "letter"
KIND_STARS = "stars"

MENU_TO_KIND: dict[str, str] = {
    MENU_BUG: KIND_BUG,
    MENU_IMPROVEMENT: KIND_IMPROVEMENT,
    MENU_LETTER: KIND_LETTER,
}

KIND_TITLES: dict[str, str] = {
    KIND_BUG: MENU_BUG,
    KIND_IMPROVEMENT: MENU_IMPROVEMENT,
    KIND_LETTER: MENU_LETTER,
    KIND_STARS: "Поддержка звёздами",
}

KIND_PROMPTS: dict[str, str] = {
    KIND_BUG: "Опишите ошибку одним сообщением. Чтобы отменить, отправьте /cancel.",
    KIND_IMPROVEMENT: (
        "Опишите, что хотите улучшить, одним сообщением. "
        "Чтобы отменить, отправьте /cancel."
    ),
    KIND_LETTER: (
        "Напишите сообщение автору одним сообщением. "
        "Чтобы отменить, отправьте /cancel."
    ),
}

KIND_CONFIRMATIONS: dict[str, tuple[str, str]] = {
    # (владелец уже получил заявку, заявка поставлена в очередь до привязки владельца)
    KIND_BUG: (
        "Спасибо! Заявка отправлена автору.",
        "Спасибо! Заявка принята — передадим её автору.",
    ),
    KIND_IMPROVEMENT: (
        "Спасибо! Предложение отправлено автору.",
        "Спасибо! Предложение принято — передадим его автору.",
    ),
    KIND_LETTER: (
        "Спасибо! Сообщение отправлено автору.",
        "Спасибо! Сообщение принято — передадим его автору.",
    ),
}

GREETING_TEXT = (
    "Здравствуйте! Это бот Stead. Выберите действие в меню ниже.\n"
    "Отменить ввод можно командой /cancel."
)
OWNER_WELCOME_TEMPLATE = (
    "Здравствуйте! Это бот Stead. Чат владельца привязан "
    "(chat_id: {chat_id}). Заявки пользователей будут приходить сюда.\n"
    "Выберите действие в меню ниже."
)
UNKNOWN_TEXT = "Выберите действие в меню ниже. Отменить ввод — /cancel."
CANCEL_TEXT = "Отменено. Выберите действие в меню ниже."
NOTHING_TO_CANCEL_TEXT = "Сейчас нечего отменять. Выберите действие в меню ниже."
TEXT_ONLY_TEXT = "Пожалуйста, пришлите текстовое сообщение. Отменить ввод — /cancel."
SUPPORT_NOT_CONFIGURED_TEXT = (
    "Способы поддержки пока не настроены. Автор скоро добавит реквизиты — "
    "загляните позже."
)
SUPPORT_SEND_ERROR_TEXT = (
    "Не удалось отправить способы поддержки. Попробуйте ещё раз позже."
)
STARS_CURRENCY = "XTR"
STARS_PAYLOAD_PREFIX = "stead:stars:"
MIN_STARS_AMOUNT = 1
MAX_STARS_AMOUNT = 10000
MAX_STARS_AMOUNTS = 12
DEFAULT_STARS_AMOUNTS = (50, 100, 250, 500, 1000)
DEFAULT_STARS_TITLE = "Поддержать Stead звёздами"
DEFAULT_STARS_DESCRIPTION = "Спасибо за поддержку разработки Stead!"
STARS_THANKS_TEMPLATE = "Спасибо за поддержку! Получено {amount} ⭐ (Telegram Stars)."
STARS_UNAVAILABLE_TEXT = "Оплата звёздами сейчас недоступна."
STARS_SEND_ERROR_TEXT = "Не удалось открыть оплату. Попробуйте ещё раз позже."


def normalize_username(value: str | None) -> str | None:
    """Приводит username к виду без @ и в нижнем регистре."""
    if value is None:
        return None
    cleaned = value.strip().lstrip("@").lower()
    return cleaned or None


def menu_keyboard() -> dict[str, Any]:
    return {
        "keyboard": [[{"text": label}] for label in MENU_BUTTONS],
        "resize_keyboard": True,
        "is_persistent": True,
    }


def parse_command(text: str) -> str | None:
    """Возвращает команду в виде ``/start`` (без @бот) или None."""
    stripped = text.strip()
    if not stripped.startswith("/"):
        return None
    head = stripped.split(maxsplit=1)[0]
    return head.split("@", 1)[0].lower()


def is_owner_start(message: Mapping[str, Any], owner_username: str | None) -> bool:
    owner = normalize_username(owner_username)
    if owner is None:
        return False
    if parse_command(str(message.get("text") or "")) != "/start":
        return False
    sender = message.get("from")
    if not isinstance(sender, Mapping):
        return False
    return normalize_username(sender.get("username")) == owner


def _as_int(value: Any) -> int | None:
    if isinstance(value, bool):
        return None
    return value if isinstance(value, int) else None


@dataclass
class Application:
    """Заявка пользователя. Хранится в очереди до доставки владельцу."""

    id: str
    kind: str
    chat_id: int
    user_id: int | None
    username: str | None
    display_name: str
    text: str
    created_at: str

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "kind": self.kind,
            "chat_id": self.chat_id,
            "user_id": self.user_id,
            "username": self.username,
            "display_name": self.display_name,
            "text": self.text,
            "created_at": self.created_at,
        }

    @classmethod
    def from_dict(cls, data: Any) -> "Application":
        if not isinstance(data, dict):
            raise StateError("Запись очереди должна быть объектом")
        kind = data.get("kind")
        if kind not in KIND_TITLES:
            raise StateError("Неизвестный вид заявки в очереди")
        chat_id = _as_int(data.get("chat_id"))
        if chat_id is None:
            raise StateError("В записи очереди нет chat_id")
        text = data.get("text")
        if not isinstance(text, str) or not text.strip():
            raise StateError("В записи очереди нет текста")
        entry_id = data.get("id")
        if not isinstance(entry_id, str) or not entry_id:
            raise StateError("В записи очереди нет id")
        user_id = data.get("user_id")
        if user_id is not None and _as_int(user_id) is None:
            raise StateError("Некорректный user_id в очереди")
        username = data.get("username")
        if username is not None and not isinstance(username, str):
            raise StateError("Некорректный username в очереди")
        display_name = data.get("display_name")
        if not isinstance(display_name, str):
            raise StateError("Некорректное имя в очереди")
        created_at = data.get("created_at")
        if not isinstance(created_at, str):
            raise StateError("Некорректное время заявки в очереди")
        return cls(
            id=entry_id,
            kind=kind,
            chat_id=chat_id,
            user_id=user_id,
            username=username,
            display_name=display_name,
            text=text,
            created_at=created_at,
        )


@dataclass
class BotState:
    """Состояние бота: chat_id владельца, ожидаемый ввод и очередь заявок."""

    owner_chat_id: int | None = None
    awaiting: dict[str, str] = field(default_factory=dict)
    queue: list[Application] = field(default_factory=list)
    processed_payments: list[str] = field(default_factory=list)

    def to_dict(self) -> dict[str, Any]:
        return {
            "version": STATE_VERSION,
            "owner_chat_id": self.owner_chat_id,
            "awaiting": dict(self.awaiting),
            "queue": [entry.to_dict() for entry in self.queue],
            "processed_payments": list(self.processed_payments),
        }

    @classmethod
    def from_dict(cls, data: Any) -> "BotState":
        if not isinstance(data, dict):
            raise StateError("Файл состояния должен содержать JSON-объект")
        version = data.get("version")
        if version != STATE_VERSION:
            raise StateError("Неподдерживаемая версия файла состояния")
        owner_chat_id = data.get("owner_chat_id")
        if owner_chat_id is not None and _as_int(owner_chat_id) is None:
            raise StateError("Некорректный owner_chat_id в файле состояния")
        awaiting_raw = data.get("awaiting", {})
        if not isinstance(awaiting_raw, dict):
            raise StateError("Некорректное поле awaiting в файле состояния")
        awaiting: dict[str, str] = {}
        for key, kind in awaiting_raw.items():
            if not isinstance(key, str) or not key:
                raise StateError("Некорректный ключ awaiting в файле состояния")
            if kind not in KIND_TITLES:
                raise StateError("Неизвестный вид заявки в awaiting")
            awaiting[key] = kind
        queue_raw = data.get("queue", [])
        if not isinstance(queue_raw, list):
            raise StateError("Некорректное поле queue в файле состояния")
        queue = [Application.from_dict(item) for item in queue_raw]
        processed_raw = data.get("processed_payments", [])
        if not isinstance(processed_raw, list) or any(
            not isinstance(item, str) or not item for item in processed_raw
        ):
            raise StateError("Некорректное поле processed_payments в файле состояния")
        return cls(
            owner_chat_id=owner_chat_id,
            awaiting=awaiting,
            queue=queue,
            processed_payments=list(processed_raw[-PROCESSED_PAYMENTS_LIMIT:]),
        )

    @classmethod
    def load(cls, path: str | os.PathLike[str]) -> "BotState":
        file_path = Path(path)
        if not file_path.exists():
            return cls()
        try:
            raw = file_path.read_text(encoding="utf-8")
        except OSError as error:
            raise StateError(f"Не удалось прочитать файл состояния: {error}") from None
        try:
            data = json.loads(raw)
        except json.JSONDecodeError as error:
            raise StateError(f"Файл состояния повреждён: {error}") from None
        return cls.from_dict(data)

    def save(self, path: str | os.PathLike[str]) -> None:
        file_path = Path(path)
        try:
            file_path.parent.mkdir(parents=True, exist_ok=True)
            payload = json.dumps(self.to_dict(), ensure_ascii=False, indent=2) + "\n"
            fd, temp_name = tempfile.mkstemp(
                prefix=f".{file_path.name}.", suffix=".tmp", dir=str(file_path.parent)
            )
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    handle.write(payload)
                    handle.flush()
                    os.fsync(handle.fileno())
                os.replace(temp_name, file_path)
            except BaseException:
                try:
                    os.unlink(temp_name)
                except OSError:
                    pass
                raise
        except OSError as error:
            raise StateError(f"Не удалось сохранить файл состояния: {error}") from None

    def get_awaiting(self, chat_id: int) -> str | None:
        return self.awaiting.get(str(chat_id))

    def set_awaiting(self, chat_id: int, kind: str) -> None:
        if kind not in KIND_TITLES:
            raise ValueError(f"Неизвестный вид заявки: {kind}")
        self.awaiting[str(chat_id)] = kind

    def pop_awaiting(self, chat_id: int) -> str | None:
        return self.awaiting.pop(str(chat_id), None)

    def enqueue(
        self,
        message: Mapping[str, Any],
        kind: str,
        now: datetime | None = None,
        entry_id: str | None = None,
    ) -> Application:
        if kind not in KIND_TITLES:
            raise ValueError(f"Неизвестный вид заявки: {kind}")
        sender = message.get("from") or {}
        chat = message.get("chat") or {}
        chat_id = _as_int(chat.get("id"))
        if chat_id is None:
            raise ValueError("В сообщении нет chat.id")
        user_id = _as_int(sender.get("id"))
        username = normalize_username(sender.get("username"))
        first_name = str(sender.get("first_name") or "").strip()
        last_name = str(sender.get("last_name") or "").strip()
        display_name = " ".join(part for part in (first_name, last_name) if part)
        if not display_name:
            display_name = "Без имени"
        text = str(message.get("text") or "").strip()
        if not text:
            raise ValueError("Пустой текст заявки")
        created = now or datetime.now(timezone.utc)
        entry = Application(
            id=entry_id or uuid.uuid4().hex,
            kind=kind,
            chat_id=chat_id,
            user_id=user_id,
            username=username,
            display_name=display_name,
            text=text,
            created_at=created.isoformat(timespec="seconds"),
        )
        self.queue.append(entry)
        return entry

    def enqueue_stars_payment(
        self,
        message: Mapping[str, Any],
        amount: int,
        charge_id: str,
        payload: str,
        now: datetime | None = None,
        entry_id: str | None = None,
    ) -> Application:
        """Уведомление владельцу об оплате Stars (в ту же очередь, что заявки)."""
        sender = message.get("from") or {}
        chat = message.get("chat") or {}
        chat_id = _as_int(chat.get("id")) if isinstance(chat, Mapping) else None
        if chat_id is None:
            raise ValueError("В сообщении нет chat.id")
        user_id = _as_int(sender.get("id")) if isinstance(sender, Mapping) else None
        username = normalize_username(sender.get("username")) if isinstance(sender, Mapping) else None
        first_name = str(sender.get("first_name") or "").strip() if isinstance(sender, Mapping) else ""
        last_name = str(sender.get("last_name") or "").strip() if isinstance(sender, Mapping) else ""
        display_name = " ".join(part for part in (first_name, last_name) if part)
        if not display_name:
            display_name = "Без имени"
        created = now or datetime.now(timezone.utc)
        entry = Application(
            id=entry_id or uuid.uuid4().hex,
            kind=KIND_STARS,
            chat_id=chat_id,
            user_id=user_id,
            username=username,
            display_name=display_name,
            text=f"Сумма Stars: {amount} ⭐\ncharge_id: {charge_id}\npayload: {payload}",
            created_at=created.isoformat(timespec="seconds"),
        )
        self.queue.append(entry)
        return entry

    def pop_queue_head(self) -> Application | None:
        if not self.queue:
            return None
        return self.queue.pop(0)


STATE_VERSION = 1
PROCESSED_PAYMENTS_LIMIT = 200


class StateError(Exception):
    """Ошибка чтения/записи JSON-состояния."""


def format_owner_application(entry: Application) -> str:
    """Текст заявки для владельца: username/id отправителя и текст."""
    sender = f"@{entry.username}" if entry.username else entry.display_name
    details: list[str] = []
    if entry.user_id is not None:
        details.append(f"id {entry.user_id}")
    details.append(f"чат {entry.chat_id}")
    title = KIND_TITLES.get(entry.kind, entry.kind)
    if entry.kind == KIND_STARS:
        return (
            f"Оплата Stars: {title}\n"
            f"От: {sender} ({', '.join(details)})\n"
            f"\n"
            f"{entry.text}"
        )
    return (
        f"Новая заявка: {title}\n"
        f"От: {sender} ({', '.join(details)})\n"
        f"\n"
        f"Текст:\n"
        f"{entry.text}"
    )


def format_confirmation(kind: str, owner_notified: bool) -> str:
    sent, queued = KIND_CONFIRMATIONS.get(
        kind,
        (
            "Спасибо! Заявка отправлена автору.",
            "Спасибо! Заявка принята — передадим её автору.",
        ),
    )
    return sent if owner_notified else queued


def split_message(text: str, limit: int = 4000) -> list[str]:
    """Режет длинный текст на части не длиннее limit (лимит Telegram 4096)."""
    if limit < 1:
        raise ValueError("limit должен быть положительным")
    if len(text) <= limit:
        return [text]
    chunks: list[str] = []
    remaining = text
    while len(remaining) > limit:
        window = remaining[:limit]
        cut = window.rfind("\n")
        if cut < max(1, limit // 2):
            cut = limit
        if cut <= 0:
            cut = limit
        chunks.append(remaining[:cut])
        remaining = remaining[cut:]
    if remaining:
        chunks.append(remaining)
    return chunks


class SupportConfigError(Exception):
    """Ошибка разбора support.json."""


@dataclass
class SupportMethod:
    name: str
    details: str = ""
    url: str = ""
    qr_file: str = ""
    note: str = ""


@dataclass
class SupportPayments:
    """Заготовка для Telegram Payments; бот её пока не использует."""

    enabled: bool = False
    provider: str = ""
    provider_token_env: str = ""
    note: str = ""


@dataclass
class SupportStars:
    """Необязательная оплата Telegram Stars (XTR)."""

    enabled: bool = False
    amounts: list[int] = field(default_factory=lambda: list(DEFAULT_STARS_AMOUNTS))
    title: str = DEFAULT_STARS_TITLE
    description: str = DEFAULT_STARS_DESCRIPTION


@dataclass
class SupportConfig:
    title: str
    intro: str
    methods: list[SupportMethod]
    footer: str = ""
    payments: SupportPayments | None = None
    stars: SupportStars | None = None


def _optional_string(data: Mapping[str, Any], key: str) -> str:
    value = data.get(key, "")
    if value is None:
        return ""
    if not isinstance(value, str):
        raise SupportConfigError(f"Поле «{key}» должно быть строкой")
    return value.strip()


def _parse_stars(raw: Any) -> SupportStars:
    if not isinstance(raw, dict):
        raise SupportConfigError("Поле stars должно быть объектом")
    enabled = raw.get("enabled", False)
    if not isinstance(enabled, bool):
        raise SupportConfigError("Поле stars.enabled должно быть true/false")
    amounts_raw = raw.get("amounts")
    if amounts_raw is None:
        amounts = list(DEFAULT_STARS_AMOUNTS)
    else:
        if not isinstance(amounts_raw, list):
            raise SupportConfigError("Поле stars.amounts должно быть списком целых чисел")
        if not amounts_raw:
            raise SupportConfigError("Поле stars.amounts не может быть пустым")
        if len(amounts_raw) > MAX_STARS_AMOUNTS:
            raise SupportConfigError(f"В stars.amounts не больше {MAX_STARS_AMOUNTS} сумм")
        amounts = []
        for value in amounts_raw:
            if isinstance(value, bool) or not isinstance(value, int):
                raise SupportConfigError("Суммы stars.amounts должны быть целыми числами")
            if value < MIN_STARS_AMOUNT or value > MAX_STARS_AMOUNT:
                raise SupportConfigError(
                    f"Сумма Stars должна быть от {MIN_STARS_AMOUNT} до {MAX_STARS_AMOUNT}"
                )
            if value in amounts:
                raise SupportConfigError(f"Сумма Stars {value} указана дважды")
            amounts.append(value)
    title = _optional_string(raw, "title") or DEFAULT_STARS_TITLE
    description = _optional_string(raw, "description") or DEFAULT_STARS_DESCRIPTION
    if len(title) > 32:
        raise SupportConfigError("Поле stars.title должно быть не длиннее 32 символов")
    if len(description) > 255:
        raise SupportConfigError("Поле stars.description должно быть не длиннее 255 символов")
    return SupportStars(enabled=enabled, amounts=amounts, title=title, description=description)


def parse_support_config(data: Any) -> SupportConfig:
    if not isinstance(data, dict):
        raise SupportConfigError("support.json должен содержать JSON-объект")
    title = _optional_string(data, "title") or "Поддержать автора"
    intro = _optional_string(data, "intro")
    footer = _optional_string(data, "footer")
    methods_raw = data.get("methods")
    if not isinstance(methods_raw, list) or not methods_raw:
        raise SupportConfigError("В support.json нет списка methods")
    methods: list[SupportMethod] = []
    for index, item in enumerate(methods_raw, 1):
        if not isinstance(item, dict):
            raise SupportConfigError(f"Способ №{index} должен быть объектом")
        name = _optional_string(item, "name")
        if not name:
            raise SupportConfigError(f"У способа №{index} нет name")
        details = _optional_string(item, "details")
        url = _optional_string(item, "url")
        qr_file = _optional_string(item, "qr_file")
        note = _optional_string(item, "note")
        if url and not (url.startswith("https://") or url.startswith("http://")):
            raise SupportConfigError(
                f"Ссылка способа «{name}» должна начинаться с http:// или https://"
            )
        if not (details or url or qr_file or note):
            raise SupportConfigError(
                f"У способа «{name}» нет ни текста, ни ссылки, ни QR-файла"
            )
        methods.append(
            SupportMethod(
                name=name,
                details=details,
                url=url,
                qr_file=qr_file,
                note=note,
            )
        )
    payments: SupportPayments | None = None
    if "payments" in data and data.get("payments") is not None:
        payments_raw = data.get("payments")
        if not isinstance(payments_raw, dict):
            raise SupportConfigError("Поле payments должно быть объектом")
        enabled = payments_raw.get("enabled", False)
        if not isinstance(enabled, bool):
            raise SupportConfigError("Поле payments.enabled должно быть true/false")
        payments = SupportPayments(
            enabled=enabled,
            provider=_optional_string(payments_raw, "provider"),
            provider_token_env=_optional_string(payments_raw, "provider_token_env"),
            note=_optional_string(payments_raw, "note"),
        )
    stars: SupportStars | None = None
    if "stars" in data and data.get("stars") is not None:
        stars = _parse_stars(data.get("stars"))
    return SupportConfig(
        title=title,
        intro=intro,
        methods=methods,
        footer=footer,
        payments=payments,
        stars=stars,
    )


def resolve_qr_path(base_dir: str | os.PathLike[str], qr_file: str) -> Path | None:
    """Путь к существующему QR-файлу относительно каталога support.json."""
    candidate = Path(qr_file)
    full = candidate if candidate.is_absolute() else Path(base_dir) / candidate
    try:
        return full if full.is_file() else None
    except OSError:
        return None


def support_stars_payload(amount: int) -> str:
    if isinstance(amount, bool) or not isinstance(amount, int):
        raise ValueError("Сумма Stars должна быть целым числом")
    if amount < MIN_STARS_AMOUNT or amount > MAX_STARS_AMOUNT:
        raise ValueError(f"Сумма Stars должна быть от {MIN_STARS_AMOUNT} до {MAX_STARS_AMOUNT}")
    return f"{STARS_PAYLOAD_PREFIX}{amount}"


def parse_support_stars_payload(payload: Any) -> int | None:
    if not isinstance(payload, str) or not payload.startswith(STARS_PAYLOAD_PREFIX):
        return None
    tail = payload[len(STARS_PAYLOAD_PREFIX):]
    if not tail.isdigit():
        return None
    amount = int(tail)
    if amount < MIN_STARS_AMOUNT or amount > MAX_STARS_AMOUNT:
        return None
    if str(amount) != tail:
        return None
    return amount


def support_inline_keyboard(config: SupportConfig) -> dict[str, Any] | None:
    """Inline-кнопки: «Открыть <способ>» для url и суммы Stars."""
    rows: list[list[dict[str, Any]]] = []
    for method in config.methods:
        if method.url:
            rows.append([{"text": f"Открыть {method.name}", "url": method.url}])
    if config.stars and config.stars.enabled:
        buttons = [
            {"text": f"{amount} ⭐", "callback_data": support_stars_payload(amount)}
            for amount in config.stars.amounts
        ]
        for index in range(0, len(buttons), 3):
            rows.append(buttons[index:index + 3])
    if not rows:
        return None
    return {"inline_keyboard": rows}


def format_support_message(
    config: SupportConfig,
    qr_attached_names: Collection[str] | None = None,
) -> str:
    attached = set(qr_attached_names or ())
    lines: list[str] = [config.title]
    if config.intro:
        lines.extend(["", config.intro])
    for index, method in enumerate(config.methods, 1):
        lines.extend(["", f"{index}. {method.name}"])
        if method.details:
            lines.append(method.details)
        if method.url:
            lines.append(method.url)
        if method.name in attached:
            lines.append("QR-код: отдельным сообщением ниже.")
        if method.note:
            lines.append(method.note)
    if config.stars and config.stars.enabled:
        lines.extend(["", "Поддержать звёздами Telegram: выберите сумму кнопкой ниже."])
    if config.footer:
        lines.extend(["", config.footer])
    return "\n".join(lines)
