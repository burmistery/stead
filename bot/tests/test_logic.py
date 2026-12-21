import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from bot.logic import (
    BotState,
    KIND_BUG,
    KIND_LETTER,
    KIND_PROMPTS,
    KIND_TITLES,
    MENU_BUG,
    MENU_BUTTONS,
    MENU_IMPROVEMENT,
    MENU_LETTER,
    MENU_SUPPORT,
    MENU_TO_KIND,
    StateError,
    SupportConfigError,
    format_confirmation,
    format_owner_application,
    format_support_message,
    is_owner_start,
    menu_keyboard,
    normalize_username,
    parse_command,
    parse_support_config,
    resolve_qr_path,
    split_message,
)


def sample_message(chat_id=100, user_id=200, username="user1", text="Привет"):
    sender = {"id": user_id, "first_name": "Иван", "username": username}
    return {"chat": {"id": chat_id}, "from": sender, "text": text}


class LogicTests(unittest.TestCase):
    def test_menu_has_all_four_items_and_keyboard(self):
        self.assertEqual(
            MENU_BUTTONS,
            (MENU_BUG, MENU_IMPROVEMENT, MENU_SUPPORT, MENU_LETTER),
        )
        self.assertEqual(MENU_SUPPORT, "Поддержать автора")
        keyboard = menu_keyboard()
        labels = [row[0]["text"] for row in keyboard["keyboard"]]
        self.assertEqual(labels, list(MENU_BUTTONS))
        self.assertTrue(keyboard["resize_keyboard"])
        self.assertEqual(
            set(MENU_TO_KIND),
            {MENU_BUG, MENU_IMPROVEMENT, MENU_LETTER},
        )
        for kind in (KIND_BUG, MENU_TO_KIND[MENU_IMPROVEMENT], KIND_LETTER):
            self.assertIn(kind, KIND_TITLES)
            self.assertIn(kind, KIND_PROMPTS)
            self.assertIn("/cancel", KIND_PROMPTS[kind])
            sent = format_confirmation(kind, owner_notified=True)
            queued = format_confirmation(kind, owner_notified=False)
            self.assertTrue(sent)
            self.assertTrue(queued)
            self.assertNotEqual(sent, queued)

    def test_commands_and_username(self):
        self.assertEqual(parse_command("/start"), "/start")
        self.assertEqual(parse_command("/start@stead_app"), "/start")
        self.assertEqual(parse_command("  /CANCEL "), "/cancel")
        self.assertIsNone(parse_command("Сообщить об ошибке"))
        self.assertIsNone(parse_command("текст /start"))
        self.assertEqual(normalize_username(" @Burmistery "), "burmistery")
        self.assertIsNone(normalize_username("@"))
        self.assertIsNone(normalize_username(None))

    def test_owner_start_detection(self):
        msg = sample_message(username="Burmistery", text="/start")
        self.assertTrue(is_owner_start(msg, "burmistery"))
        self.assertFalse(is_owner_start(msg, "other"))
        self.assertFalse(is_owner_start(sample_message(username="burmistery", text="/help"), "burmistery"))
        self.assertFalse(is_owner_start(sample_message(username="other", text="/start"), "burmistery"))
        self.assertFalse(is_owner_start(msg, None))

    def test_enqueue_awaiting_and_persistence(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "state.json"
            state = BotState()
            state.set_awaiting(100, KIND_BUG)
            entry = state.enqueue(
                sample_message(chat_id=100, user_id=200, username="user1", text="  Упал запуск  "),
                KIND_BUG,
                now=datetime(2026, 12, 21, 12, 0, tzinfo=timezone.utc),
                entry_id="e1",
            )
            self.assertEqual(entry.text, "Упал запуск")
            self.assertEqual(entry.created_at, "2026-12-21T12:00:00+00:00")
            state.pop_awaiting(100)
            state.owner_chat_id = 999
            state.save(path)
            loaded = BotState.load(path)
            self.assertEqual(loaded.owner_chat_id, 999)
            self.assertEqual(loaded.awaiting, {})
            self.assertEqual(len(loaded.queue), 1)
            self.assertEqual(loaded.queue[0].id, "e1")
            self.assertEqual(loaded.queue[0].username, "user1")
            self.assertEqual(loaded.queue[0].user_id, 200)
            self.assertEqual(loaded.queue[0].text, "Упал запуск")
            self.assertEqual(loaded.pop_queue_head().id, "e1")
            self.assertIsNone(loaded.pop_queue_head())

    def test_enqueue_rejects_bad_input(self):
        state = BotState()
        with self.assertRaises(ValueError):
            state.enqueue(sample_message(text="   "), KIND_BUG)
        with self.assertRaises(ValueError):
            state.enqueue({"chat": {"id": 1}, "from": {}, "text": "x"}, "unknown")

    def test_state_validation_rejects_corrupt_or_unknown_format(self):
        with self.assertRaises(StateError):
            BotState.from_dict({"version": 2, "owner_chat_id": None, "awaiting": {}, "queue": []})
        with self.assertRaises(StateError):
            BotState.from_dict({"version": 1, "owner_chat_id": "999", "awaiting": {}, "queue": []})
        with self.assertRaises(StateError):
            BotState.from_dict({"version": 1, "owner_chat_id": None, "awaiting": {"1": "bad"}, "queue": []})
        with self.assertRaises(StateError):
            BotState.from_dict({"version": 1, "owner_chat_id": None, "awaiting": {}, "queue": [{"id": "x"}]})
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "state.json"
            path.write_text("{not json", encoding="utf-8")
            with self.assertRaises(StateError):
                BotState.load(path)

    def test_state_without_file_starts_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = BotState.load(Path(tmp) / "missing.json")
            self.assertIsNone(state.owner_chat_id)
            self.assertEqual(state.queue, [])
            self.assertEqual(state.awaiting, {})

    def test_owner_application_and_confirmation_text(self):
        state = BotState()
        entry = state.enqueue(
            sample_message(chat_id=100, user_id=200, username="user1", text="Ошибка при запуске\nподробности"),
            KIND_BUG,
        )
        text = format_owner_application(entry)
        self.assertIn("Новая заявка: Сообщить об ошибке", text)
        self.assertIn("@user1", text)
        self.assertIn("id 200", text)
        self.assertIn("Ошибка при запуске", text)
        no_username = state.enqueue(
            {"chat": {"id": 101}, "from": {"id": 201, "first_name": "Анна", "last_name": "Петрова"}, "text": "Привет"},
            KIND_LETTER,
        )
        text2 = format_owner_application(no_username)
        self.assertIn("Анна Петрова", text2)
        self.assertIn("id 201", text2)
        self.assertIn("Написать автору", text2)

    def test_split_message_respects_limit_and_preserves_text(self):
        text = "строка\n" * 2000 + "конец"
        chunks = split_message(text, limit=1000)
        self.assertGreater(len(chunks), 1)
        self.assertTrue(all(0 < len(chunk) <= 1000 for chunk in chunks))
        self.assertEqual("".join(chunks), text)
        self.assertEqual(split_message("коротко", limit=1000), ["коротко"])
        with self.assertRaises(ValueError):
            split_message("x", limit=0)

    def test_parse_support_config_valid_and_payments_placeholder(self):
        data = {
            "title": "Поддержать",
            "intro": "Спасибо!",
            "methods": [
                {"name": "СБП", "details": "Перевод по номеру", "qr_file": "qr.png", "note": "Быстро"},
                {"name": "Boosty", "url": "https://boosty.to/example", "details": "Подписка"},
            ],
            "footer": "Спасибо за поддержку",
            "payments": {"enabled": False, "provider": "", "provider_token_env": "", "note": "заготовка"},
        }
        config = parse_support_config(data)
        self.assertEqual(config.title, "Поддержать")
        self.assertEqual(len(config.methods), 2)
        self.assertEqual(config.methods[0].name, "СБП")
        self.assertEqual(config.methods[0].qr_file, "qr.png")
        self.assertEqual(config.methods[1].url, "https://boosty.to/example")
        self.assertIsNotNone(config.payments)
        self.assertFalse(config.payments.enabled)
        message = format_support_message(config, qr_attached_names={"СБП"})
        self.assertIn("Поддержать", message)
        self.assertIn("СБП", message)
        self.assertIn("Перевод по номеру", message)
        self.assertIn("QR-код: отдельным сообщением ниже.", message)
        self.assertIn("https://boosty.to/example", message)
        self.assertIn("Спасибо за поддержку", message)
        no_qr = format_support_message(config)
        self.assertNotIn("QR-код:", no_qr)

    def test_example_support_config_is_valid(self):
        path = Path(__file__).resolve().parents[1] / "support.example.json"
        config = parse_support_config(json.loads(path.read_text(encoding="utf-8")))
        self.assertEqual(len(config.methods), 3)

    def test_parse_support_config_rejects_invalid(self):
        with self.assertRaises(SupportConfigError):
            parse_support_config([])
        with self.assertRaises(SupportConfigError):
            parse_support_config({"methods": []})
        with self.assertRaises(SupportConfigError):
            parse_support_config({"methods": [{"name": "СБП"}]})
        with self.assertRaises(SupportConfigError):
            parse_support_config({"methods": [{"name": "СБП", "url": "ftp://example"}]})
        with self.assertRaises(SupportConfigError):
            parse_support_config({"methods": [{"name": "СБП", "details": 123}]})
        with self.assertRaises(SupportConfigError):
            parse_support_config({"methods": [{"name": "СБП", "details": "x"}], "payments": {"enabled": "yes"}})

    def test_resolve_qr_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "qr.png").write_bytes(b"png")
            self.assertEqual(resolve_qr_path(root, "qr.png"), root / "qr.png")
            self.assertIsNone(resolve_qr_path(root, "missing.png"))
            self.assertIsNone(resolve_qr_path(root, "../qr.png"))


if __name__ == "__main__":
    unittest.main()
