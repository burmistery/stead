"""Сервис Telegram-бота @stead_app: конфиг, long polling и обработка заявок.

Сеть — только стандартная библиотека (urllib). В тестах используется
подменённый API, реальные запросы к api.telegram.org не выполняются.
"""

from __future__ import annotations

import json
import logging
import os
import signal
import sys
import time
import urllib.error
import urllib.request
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Mapping

from .logic import (
    BotState,
    CANCEL_TEXT,
    GREETING_TEXT,
    KIND_CONFIRMATIONS,
    KIND_PROMPTS,
    KIND_TITLES,
    MENU_SUPPORT,
    MENU_TO_KIND,
    NOTHING_TO_CANCEL_TEXT,
    OWNER_WELCOME_TEMPLATE,
    SUPPORT_NOT_CONFIGURED_TEXT,
    SUPPORT_SEND_ERROR_TEXT,
    STARS_CURRENCY,
    STARS_PAYLOAD_PREFIX,
    STARS_SEND_ERROR_TEXT,
    STARS_THANKS_TEMPLATE,
    STARS_UNAVAILABLE_TEXT,
    TEXT_ONLY_TEXT,
    UNKNOWN_TEXT,
    PROCESSED_PAYMENTS_LIMIT,
    StateError,
    SupportConfig,
    SupportConfigError,
    format_confirmation,
    format_owner_application,
    format_support_message,
    is_owner_start,
    menu_keyboard,
    normalize_username,
    parse_command,
    parse_support_config,
    parse_support_stars_payload,
    resolve_qr_path,
    split_message,
    support_inline_keyboard,
)
from .logic import MENU_BUTTONS  # noqa: F401  (реэкспорт для тестов/интеграции)

logger = logging.getLogger("stead_bot")

DEFAULT_OWNER_USERNAME = "burmistery"
DEFAULT_API_BASE = "https://api.telegram.org"
DEFAULT_POLL_TIMEOUT = 25
SUPPORT_FILE_NAME = "support.json"
STATE_FILE_NAME = "state.json"


class BotConfigError(Exception):
    """Ошибка конфигурации из окружения (без секретов в тексте)."""


class TelegramError(Exception):
    """Ошибка Telegram Bot API без URL/токена в тексте."""

    def __init__(
        self,
        method: str,
        description: str,
        status: int | None = None,
    ) -> None:
        super().__init__(description)
        self.method = method
        self.description = description
        self.status = status


def _redact(text: str, token: str) -> str:
    if token:
        return text.replace(token, "<token>")
    return text


def _parse_positive_int(
    value: str,
    name: str,
    default: int,
    minimum: int = 1,
    maximum: int = 120,
) -> int:
    raw = value.strip()
    if not raw:
        return default
    try:
        parsed = int(raw)
    except ValueError:
        raise BotConfigError(f"{name} должен быть целым числом") from None
    if parsed < minimum or parsed > maximum:
        raise BotConfigError(f"{name} должен быть числом от {minimum} до {maximum}")
    return parsed


@dataclass
class BotConfig:
    token: str = field(repr=False)
    owner_username: str | None = DEFAULT_OWNER_USERNAME
    owner_chat_id: int | None = None
    support_path: Path = field(default_factory=lambda: Path(__file__).resolve().parent / SUPPORT_FILE_NAME)
    state_path: Path = field(default_factory=lambda: Path(__file__).resolve().parent / STATE_FILE_NAME)
    poll_timeout: int = DEFAULT_POLL_TIMEOUT
    api_base: str = DEFAULT_API_BASE

    @classmethod
    def from_env(
        cls,
        environ: Mapping[str, str] | None = None,
        base_dir: str | os.PathLike[str] | None = None,
    ) -> "BotConfig":
        env = os.environ if environ is None else environ
        token = (env.get("STEAD_BOT_TOKEN") or "").strip()
        if not token:
            raise BotConfigError(
                "Не задан STEAD_BOT_TOKEN. Токен берётся только из окружения "
                "(на VPS — /etc/stead-bot/env, не из репозитория)."
            )
        if any(ch.isspace() for ch in token):
            raise BotConfigError("STEAD_BOT_TOKEN содержит пробелы или переводы строк")

        if "STEAD_BOT_OWNER_USERNAME" in env:
            owner_username = normalize_username(env.get("STEAD_BOT_OWNER_USERNAME"))
        else:
            owner_username = DEFAULT_OWNER_USERNAME

        owner_chat_raw = (env.get("STEAD_BOT_OWNER_CHAT_ID") or "").strip()
        owner_chat_id: int | None = None
        if owner_chat_raw:
            try:
                owner_chat_id = int(owner_chat_raw)
            except ValueError:
                raise BotConfigError(
                    "STEAD_BOT_OWNER_CHAT_ID должен быть целым числом"
                ) from None
            if owner_chat_id == 0:
                raise BotConfigError("STEAD_BOT_OWNER_CHAT_ID не может быть 0")

        directory = Path(base_dir) if base_dir is not None else Path(__file__).resolve().parent
        support_value = (env.get("STEAD_BOT_SUPPORT_FILE") or "").strip()
        state_value = (env.get("STEAD_BOT_STATE_FILE") or "").strip()
        support_path = (
            Path(support_value).expanduser()
            if support_value
            else directory / SUPPORT_FILE_NAME
        )
        state_path = (
            Path(state_value).expanduser()
            if state_value
            else directory / STATE_FILE_NAME
        )

        poll_timeout = _parse_positive_int(
            env.get("STEAD_BOT_POLL_TIMEOUT") or "",
            "STEAD_BOT_POLL_TIMEOUT",
            DEFAULT_POLL_TIMEOUT,
            minimum=1,
            maximum=60,
        )
        api_base = (env.get("STEAD_BOT_API_BASE") or DEFAULT_API_BASE).strip().rstrip("/")
        if not (api_base.startswith("https://") or api_base.startswith("http://")):
            raise BotConfigError("STEAD_BOT_API_BASE должен начинаться с http:// или https://")

        return cls(
            token=token,
            owner_username=owner_username,
            owner_chat_id=owner_chat_id,
            support_path=support_path,
            state_path=state_path,
            poll_timeout=poll_timeout,
            api_base=api_base,
        )


class TelegramAPI:
    """Минимальный клиент Telegram Bot API (long polling, отправка сообщений)."""

    def __init__(
        self,
        token: str,
        api_base: str = DEFAULT_API_BASE,
        request_timeout: float = 40.0,
    ) -> None:
        self._token = token
        self._api_base = api_base.rstrip("/")
        self._request_timeout = request_timeout

    def _call(
        self,
        method: str,
        payload: dict[str, Any] | None = None,
        files: dict[str, tuple[str, bytes, str]] | None = None,
        timeout: float | None = None,
    ) -> Any:
        url = f"{self._api_base}/bot{self._token}/{method}"
        params = payload or {}
        headers: dict[str, str] = {}
        body: bytes
        if files:
            boundary = f"----steadbot{uuid.uuid4().hex}"
            parts: list[bytes] = []
            for key, value in params.items():
                if value is None:
                    continue
                parts.append(
                    (
                        f"--{boundary}\r\n"
                        f'Content-Disposition: form-data; name="{key}"\r\n\r\n'
                        f"{value}\r\n"
                    ).encode("utf-8")
                )
            for field_name, (filename, content, content_type) in files.items():
                parts.append(
                    (
                        f"--{boundary}\r\n"
                        f'Content-Disposition: form-data; name="{field_name}"; '
                        f'filename="{filename}"\r\n'
                        f"Content-Type: {content_type}\r\n\r\n"
                    ).encode("utf-8")
                )
                parts.append(content)
                parts.append(b"\r\n")
            parts.append(f"--{boundary}--\r\n".encode("utf-8"))
            body = b"".join(parts)
            headers["Content-Type"] = f"multipart/form-data; boundary={boundary}"
        else:
            body = json.dumps(params, ensure_ascii=False).encode("utf-8")
            headers["Content-Type"] = "application/json; charset=utf-8"

        request = urllib.request.Request(url, data=body, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(
                request, timeout=timeout or self._request_timeout
            ) as response:
                raw = response.read()
        except urllib.error.HTTPError as error:
            description = f"HTTP {error.code}"
            try:
                error_body = error.read().decode("utf-8", "replace")
                parsed_error = json.loads(error_body)
                if isinstance(parsed_error, dict) and parsed_error.get("description"):
                    description = str(parsed_error["description"])
            except Exception:
                pass
            raise TelegramError(
                method, _redact(description, self._token), error.code
            ) from None
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            reason = getattr(error, "reason", error)
            raise TelegramError(
                method, _redact(str(reason), self._token)
            ) from None

        try:
            parsed = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise TelegramError(method, "некорректный ответ Telegram API") from None
        if not isinstance(parsed, dict) or not parsed.get("ok"):
            description = "Telegram API вернул ошибку"
            if isinstance(parsed, dict) and parsed.get("description"):
                description = str(parsed["description"])
            raise TelegramError(
                method, _redact(description, self._token)
            ) from None
        return parsed.get("result")

    def get_updates(
        self,
        offset: int | None = None,
        timeout: int = DEFAULT_POLL_TIMEOUT,
    ) -> list[dict[str, Any]]:
        payload: dict[str, Any] = {"timeout": timeout}
        if offset is not None:
            payload["offset"] = offset
        result = self._call("getUpdates", payload, timeout=timeout + 15)
        if not isinstance(result, list):
            raise TelegramError("getUpdates", "ответ Telegram API не список")
        return [item for item in result if isinstance(item, dict)]

    def send_message(
        self,
        chat_id: int,
        text: str,
        reply_markup: dict[str, Any] | None = None,
    ) -> Any:
        payload: dict[str, Any] = {
            "chat_id": chat_id,
            "text": text,
            "disable_web_page_preview": True,
        }
        if reply_markup is not None:
            payload["reply_markup"] = reply_markup
        return self._call("sendMessage", payload)

    def answer_callback_query(
        self,
        callback_query_id: str,
        text: str | None = None,
        show_alert: bool = False,
    ) -> Any:
        payload: dict[str, Any] = {"callback_query_id": callback_query_id}
        if text:
            payload["text"] = text
            payload["show_alert"] = show_alert
        return self._call("answerCallbackQuery", payload)

    def answer_pre_checkout_query(
        self,
        pre_checkout_query_id: str,
        ok: bool,
        error_message: str | None = None,
    ) -> Any:
        payload: dict[str, Any] = {
            "pre_checkout_query_id": pre_checkout_query_id,
            "ok": ok,
        }
        if error_message:
            payload["error_message"] = error_message
        return self._call("answerPreCheckoutQuery", payload)

    def send_invoice(
        self,
        chat_id: int,
        title: str,
        description: str,
        payload: str,
        currency: str,
        prices: list[dict[str, Any]],
        provider_token: str = "",
    ) -> Any:
        return self._call(
            "sendInvoice",
            {
                "chat_id": chat_id,
                "title": title,
                "description": description,
                "payload": payload,
                "provider_token": provider_token,
                "currency": currency,
                "prices": prices,
            },
        )

    def send_photo(
        self,
        chat_id: int,
        photo_path: Path,
        caption: str | None = None,
    ) -> Any:
        try:
            content = photo_path.read_bytes()
        except OSError:
            raise TelegramError("sendPhoto", "не удалось прочитать QR-файл") from None
        suffix = photo_path.suffix.lower()
        content_type = "image/jpeg" if suffix in (".jpg", ".jpeg") else "image/png"
        payload: dict[str, Any] = {"chat_id": chat_id}
        if caption:
            payload["caption"] = caption
        return self._call(
            "sendPhoto",
            payload,
            files={"photo": (photo_path.name, content, content_type)},
            timeout=60,
        )


class BotService:
    """Обработка сообщений и доставка заявок владельцу."""

    def __init__(
        self,
        api: Any,
        config: BotConfig,
        state: BotState,
    ) -> None:
        self.api = api
        self.config = config
        self.state = state

    @property
    def owner_chat_id(self) -> int | None:
        if self.config.owner_chat_id is not None:
            return self.config.owner_chat_id
        return self.state.owner_chat_id

    def _save_state(self) -> None:
        try:
            self.state.save(self.config.state_path)
        except StateError as error:
            logger.error("%s", error)
            raise

    def _send_text(
        self,
        chat_id: int,
        text: str,
        reply_markup: dict[str, Any] | None = None,
    ) -> None:
        chunks = split_message(text)
        for index, chunk in enumerate(chunks):
            markup = reply_markup if index == 0 else None
            self.api.send_message(chat_id, chunk, reply_markup=markup)

    def _send_menu(self, chat_id: int, text: str) -> None:
        self._send_text(chat_id, text, reply_markup=menu_keyboard())

    def _load_support(self) -> SupportConfig | None:
        path = self.config.support_path
        if not path.exists():
            logger.warning(
                "support.json не найден (%s): поддержка ответит «не настроены»", path
            )
            return None
        try:
            raw = path.read_text(encoding="utf-8")
            data = json.loads(raw)
            return parse_support_config(data)
        except (OSError, json.JSONDecodeError, SupportConfigError) as error:
            logger.warning("support.json не загружен (%s): %s", path, error)
            return None

    def _handle_support(self, chat_id: int) -> None:
        support = self._load_support()
        if support is None:
            self._send_menu(chat_id, SUPPORT_NOT_CONFIGURED_TEXT)
            return
        base_dir = self.config.support_path.parent
        qr_paths: list[tuple[str, Path]] = []
        for method in support.methods:
            if not method.qr_file:
                continue
            path = resolve_qr_path(base_dir, method.qr_file)
            if path is None:
                logger.warning(
                    "QR-файл для способа «%s» не найден: %s", method.name, method.qr_file
                )
                continue
            qr_paths.append((method.name, path))
        attached_names = {name for name, _ in qr_paths}
        inline_keyboard = support_inline_keyboard(support)
        reply_markup = inline_keyboard if inline_keyboard is not None else menu_keyboard()
        try:
            self._send_text(
                chat_id,
                format_support_message(support, qr_attached_names=attached_names),
                reply_markup=reply_markup,
            )
        except TelegramError as error:
            logger.warning("Не удалось отправить способы поддержки: %s", error)
            try:
                self._send_menu(chat_id, SUPPORT_SEND_ERROR_TEXT)
            except TelegramError as fallback_error:
                logger.warning("Не удалось отправить сообщение об ошибке: %s", fallback_error)
            return
        for name, path in qr_paths:
            try:
                self.api.send_photo(chat_id, path, caption=f"QR-код: {name}")
            except TelegramError as error:
                logger.warning("Не удалось отправить QR-код «%s»: %s", name, error)

    def _answer_callback(
        self,
        callback_id: str,
        text: str | None = None,
        show_alert: bool = False,
    ) -> None:
        try:
            self.api.answer_callback_query(callback_id, text=text, show_alert=show_alert)
        except TelegramError as error:
            logger.warning("Не удалось ответить на нажатие кнопки: %s", error)

    def _handle_callback_query(self, callback: Mapping[str, Any]) -> None:
        callback_id = callback.get("id")
        if not isinstance(callback_id, str) or not callback_id:
            return
        sender = callback.get("from")
        if isinstance(sender, dict) and sender.get("is_bot"):
            return
        amount = parse_support_stars_payload(callback.get("data"))
        if amount is None:
            # Кнопка от старого сообщения или чужой payload — просто закрываем
            # ожидание нажатия, ничего не отправляя и не падая.
            self._answer_callback(callback_id)
            return
        support = self._load_support()
        if (
            support is None
            or support.stars is None
            or not support.stars.enabled
            or amount not in support.stars.amounts
        ):
            self._answer_callback(callback_id, text=STARS_UNAVAILABLE_TEXT)
            return
        message = callback.get("message")
        chat = message.get("chat") if isinstance(message, dict) else None
        chat_id = chat.get("id") if isinstance(chat, dict) else None
        if isinstance(chat_id, bool) or not isinstance(chat_id, int):
            self._answer_callback(callback_id, text=STARS_UNAVAILABLE_TEXT)
            return
        payload = f"{STARS_PAYLOAD_PREFIX}{amount}"
        try:
            self.api.send_invoice(
                chat_id,
                title=support.stars.title,
                description=support.stars.description,
                payload=payload,
                currency=STARS_CURRENCY,
                prices=[{"label": support.stars.title, "amount": amount}],
                provider_token="",
            )
        except TelegramError as error:
            logger.warning("Не удалось отправить счёт Stars: %s", error)
            self._answer_callback(callback_id, text=STARS_SEND_ERROR_TEXT)
            return
        self._answer_callback(callback_id)

    def _handle_pre_checkout_query(self, query: Mapping[str, Any]) -> None:
        query_id = query.get("id")
        if not isinstance(query_id, str) or not query_id:
            return
        amount = parse_support_stars_payload(query.get("invoice_payload"))
        total = query.get("total_amount")
        currency = query.get("currency")
        valid = (
            currency == STARS_CURRENCY
            and amount is not None
            and isinstance(total, int)
            and not isinstance(total, bool)
            and total == amount
        )
        if valid:
            support = self._load_support()
            valid = bool(
                support is not None
                and support.stars is not None
                and support.stars.enabled
                and amount in support.stars.amounts
            )
        try:
            self.api.answer_pre_checkout_query(
                query_id,
                ok=valid,
                error_message=None if valid else STARS_UNAVAILABLE_TEXT,
            )
        except TelegramError as error:
            logger.warning("Не удалось ответить на pre_checkout_query: %s", error)

    def _handle_successful_payment(
        self, message: Mapping[str, Any], payment: Mapping[str, Any]
    ) -> None:
        payload = payment.get("invoice_payload")
        amount = parse_support_stars_payload(payload)
        total = payment.get("total_amount")
        currency = payment.get("currency")
        charge_id = payment.get("telegram_payment_charge_id")
        if (
            amount is None
            or currency != STARS_CURRENCY
            or isinstance(total, bool)
            or not isinstance(total, int)
            or total != amount
            or not isinstance(charge_id, str)
            or not charge_id
        ):
            logger.warning(
                "Неизвестный платёж Stars проигнорирован: payload=%r, currency=%r, amount=%r",
                payload,
                currency,
                total,
            )
            return
        if charge_id in self.state.processed_payments:
            logger.info("Повторное уведомление об оплате Stars %s проигнорировано", charge_id)
            return
        try:
            self.state.enqueue_stars_payment(
                message,
                amount=amount,
                charge_id=charge_id,
                payload=str(payload),
            )
        except ValueError as error:
            logger.warning("Не удалось сохранить уведомление об оплате Stars: %s", error)
            return
        self.state.processed_payments.append(charge_id)
        if len(self.state.processed_payments) > PROCESSED_PAYMENTS_LIMIT:
            self.state.processed_payments = self.state.processed_payments[-PROCESSED_PAYMENTS_LIMIT:]
        self._save_state()
        chat = message.get("chat") or {}
        chat_id = chat.get("id") if isinstance(chat, dict) else None
        if isinstance(chat_id, int) and not isinstance(chat_id, bool):
            try:
                self._send_menu(chat_id, STARS_THANKS_TEMPLATE.format(amount=amount))
            except TelegramError as error:
                logger.warning("Не удалось поблагодарить за оплату Stars: %s", error)
        self.flush_queue()

    def flush_queue(self) -> int:
        """Досылает очередь заявок владельцу; при сбое оставляет запись в очереди."""
        owner = self.owner_chat_id
        if owner is None:
            return 0
        sent = 0
        while self.state.queue:
            entry = self.state.queue[0]
            try:
                self._send_text(owner, format_owner_application(entry))
            except TelegramError as error:
                logger.warning("Не удалось отправить заявку владельцу: %s", error)
                break
            self.state.queue.pop(0)
            self._save_state()
            sent += 1
        return sent

    def handle_update(self, update: Mapping[str, Any]) -> None:
        callback = update.get("callback_query")
        if isinstance(callback, dict):
            self._handle_callback_query(callback)
            return
        pre_checkout = update.get("pre_checkout_query")
        if isinstance(pre_checkout, dict):
            self._handle_pre_checkout_query(pre_checkout)
            return
        message = update.get("message")
        if not isinstance(message, dict):
            return
        sender = message.get("from") or {}
        if isinstance(sender, dict) and sender.get("is_bot"):
            return
        self.handle_message(message)

    def handle_message(self, message: Mapping[str, Any]) -> None:
        chat = message.get("chat") or {}
        chat_id = chat.get("id") if isinstance(chat, dict) else None
        if isinstance(chat_id, bool) or not isinstance(chat_id, int):
            return
        text = str(message.get("text") or "").strip()
        sender_raw = message.get("from")
        sender: dict[str, Any] = sender_raw if isinstance(sender_raw, dict) else {}
        payment = message.get("successful_payment")
        if isinstance(payment, dict):
            self._handle_successful_payment(message, payment)
            return
        is_owner = is_owner_start(
            {"text": text, "from": sender}, self.config.owner_username
        ) or (
            self.config.owner_username is not None
            and normalize_username(sender.get("username"))
            == normalize_username(self.config.owner_username)
        )

        command = parse_command(text)
        if command == "/start":
            self.state.pop_awaiting(chat_id)
            if is_owner:
                self.state.owner_chat_id = chat_id
                self._save_state()
                self._send_menu(
                    chat_id, OWNER_WELCOME_TEMPLATE.format(chat_id=chat_id)
                )
                self.flush_queue()
            else:
                self._save_state()
                self._send_menu(chat_id, GREETING_TEXT)
            return

        if command == "/cancel":
            had = self.state.pop_awaiting(chat_id)
            if had is not None:
                self._save_state()
            self._send_menu(chat_id, CANCEL_TEXT if had else NOTHING_TO_CANCEL_TEXT)
            return

        if not text:
            self._send_menu(chat_id, TEXT_ONLY_TEXT)
            return

        if command is not None:
            self._send_menu(chat_id, UNKNOWN_TEXT)
            return

        if text in MENU_TO_KIND:
            kind = MENU_TO_KIND[text]
            pending = self.state.pop_awaiting(chat_id)
            self.state.set_awaiting(chat_id, kind)
            self._save_state()
            self._send_menu(chat_id, KIND_PROMPTS[kind])
            return

        if text == MENU_SUPPORT:
            had = self.state.pop_awaiting(chat_id)
            if had is not None:
                self._save_state()
            self._handle_support(chat_id)
            return

        kind = self.state.get_awaiting(chat_id)
        if kind is not None:
            entry = self.state.enqueue(message, kind)
            self.state.pop_awaiting(chat_id)
            self._save_state()
            self.flush_queue()
            notified = all(item.id != entry.id for item in self.state.queue)
            self._send_menu(
                chat_id, format_confirmation(kind, owner_notified=notified)
            )
            return

        self._send_menu(chat_id, UNKNOWN_TEXT)


def check_config(config: BotConfig) -> int:
    """Проверка конфигурации без обращения к сети (для VPS-диагностики)."""
    try:
        state = BotState.load(config.state_path)
    except StateError as error:
        print(f"Ошибка состояния: {error}", file=sys.stderr)
        return 1
    owner = config.owner_chat_id if config.owner_chat_id is not None else state.owner_chat_id
    print(
        "Конфиг в порядке: "
        f"владелец username={config.owner_username or '—'}, "
        f"chat_id={owner if owner is not None else 'ещё не известен'}, "
        f"очередь={len(state.queue)}, "
        f"состояние={config.state_path}"
    )
    path = config.support_path
    if not path.exists():
        print(f"support.json не найден ({path}) — бот ответит «не настроены»")
        return 0
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        support = parse_support_config(data)
    except (OSError, json.JSONDecodeError, SupportConfigError) as error:
        print(f"support.json не прошёл проверку: {error}", file=sys.stderr)
        return 1
    qr_ready = 0
    qr_missing = 0
    for method in support.methods:
        if not method.qr_file:
            continue
        if resolve_qr_path(path.parent, method.qr_file) is not None:
            qr_ready += 1
        else:
            qr_missing += 1
    print(
        f"support.json: способов={len(support.methods)}, "
        f"QR-файлов готово={qr_ready}, не найдено={qr_missing}"
    )
    if support.payments and support.payments.enabled:
        print("Внимание: payments.enabled=true, но автоматический приём платежей не подключён")
    if support.stars is None:
        print("Telegram Stars: не настроены (секции stars нет)")
    elif support.stars.enabled:
        amounts = ", ".join(str(value) for value in support.stars.amounts)
        print(f"Telegram Stars: включены, суммы: {amounts}, заголовок: {support.stars.title}")
    else:
        print("Telegram Stars: выключены")
    return 0


def run_polling(
    api: Any,
    service: BotService,
    poll_timeout: int,
    stop: Callable[[], bool] | None = None,
) -> int:
    """Цикл long polling. Возвращает код выхода."""
    offset: int | None = None
    backoff = 1.0
    should_stop = stop or (lambda: False)
    while not should_stop():
        try:
            updates = api.get_updates(offset=offset, timeout=poll_timeout)
        except TelegramError as error:
            if error.status in (401, 404):
                logger.error(
                    "Telegram отклонил токен (%s). Перевыпустите токен в BotFather "
                    "и обновите STEAD_BOT_TOKEN в /etc/stead-bot/env.",
                    error.description,
                )
                return 1
            logger.warning("Опрос Telegram не удался: %s", error)
            if _sleep(backoff, should_stop):
                break
            backoff = min(backoff * 2, 30.0)
            continue
        except Exception as error:  # noqa: BLE001 — цикл не должен падать молча
            logger.warning("Неожиданная ошибка опроса Telegram: %s", error)
            if _sleep(backoff, should_stop):
                break
            backoff = min(backoff * 2, 30.0)
            continue
        backoff = 1.0
        if not updates:
            if _sleep(0.3, should_stop):
                break
            continue
        for update in updates:
            update_id = update.get("update_id")
            if isinstance(update_id, int) and not isinstance(update_id, bool):
                offset = update_id + 1
            try:
                service.handle_update(update)
            except Exception as error:  # noqa: BLE001
                logger.error(
                    "Ошибка обработки обновления: %s",
                    _redact(str(error), service.config.token),
                )
            if service.state.queue and service.owner_chat_id is not None:
                try:
                    service.flush_queue()
                except Exception as error:  # noqa: BLE001
                    logger.error(
                        "Ошибка досылки очереди: %s",
                        _redact(str(error), service.config.token),
                    )
    logger.info("Бот остановлен")
    return 0


def _sleep(seconds: float, stop: Callable[[], bool]) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if stop():
            return True
        time.sleep(min(0.2, max(0.0, deadline - time.monotonic())))
    return stop()


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
    )
    try:
        config = BotConfig.from_env()
    except BotConfigError as error:
        logger.error("%s", error)
        return 2
    if "--check-config" in args:
        return check_config(config)
    try:
        state = BotState.load(config.state_path)
    except StateError as error:
        logger.error("%s", error)
        return 2
    api = TelegramAPI(config.token, api_base=config.api_base)
    service = BotService(api=api, config=config, state=state)
    logger.info(
        "Бот запущен: владелец=%s, chat_id владельца=%s, очередь=%d",
        config.owner_username or "—",
        service.owner_chat_id if service.owner_chat_id is not None else "не известен",
        len(state.queue),
    )
    try:
        service.flush_queue()
    except StateError as error:
        logger.error("%s", error)
        return 1

    stop = False

    def _request_stop(_signum: int, _frame: Any) -> None:
        nonlocal stop
        stop = True

    for signum in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(signum, _request_stop)
        except (ValueError, OSError):
            pass
    return run_polling(api, service, config.poll_timeout, stop=lambda: stop)
