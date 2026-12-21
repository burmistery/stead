import json
import tempfile
import unittest
from pathlib import Path

from bot.logic import (
    BotState,
    MENU_BUG,
    MENU_IMPROVEMENT,
    MENU_LETTER,
    MENU_SUPPORT,
    StateError,
    menu_keyboard,
)
from bot.service import (
    BotConfig,
    BotConfigError,
    BotService,
    TelegramError,
    check_config,
)


def message(chat_id, user_id, username, text):
    sender = {"id": user_id, "first_name": "Иван", "username": username}
    return {"message": {"chat": {"id": chat_id}, "from": sender, "text": text}}


class FakeAPI:
    def __init__(self):
        self.messages = []
        self.photos = []
        self.fail_chat = None

    def send_message(self, chat_id, text, reply_markup=None):
        if self.fail_chat == chat_id:
            raise TelegramError("sendMessage", "сеть недоступна")
        self.messages.append({"chat_id": chat_id, "text": text, "reply_markup": reply_markup})
        return {"message_id": len(self.messages)}

    def send_photo(self, chat_id, photo_path, caption=None):
        if self.fail_chat == chat_id:
            raise TelegramError("sendPhoto", "сеть недоступна")
        self.photos.append({"chat_id": chat_id, "path": photo_path, "caption": caption})
        return {"message_id": len(self.photos)}

    def text_for(self, chat_id):
        return [item["text"] for item in self.messages if item["chat_id"] == chat_id]


class ServiceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.state_path = self.root / "state.json"
        self.support_path = self.root / "support.json"
        self.api = FakeAPI()
        self.config = BotConfig(
            token="test-token-not-real",
            owner_username="burmistery",
            owner_chat_id=None,
            support_path=self.support_path,
            state_path=self.state_path,
            poll_timeout=1,
            api_base="http://127.0.0.1:9",
        )
        self.service = self._make_service()

    def tearDown(self):
        self.tmp.cleanup()

    def _make_service(self):
        return BotService(self.api, self.config, BotState.load(self.state_path))

    def test_start_shows_menu_and_cancel_resets_awaiting(self):
        self.service.handle_update(message(10, 10, "user1", "/start"))
        self.assertEqual(len(self.api.messages), 1)
        sent = self.api.messages[0]
        self.assertEqual(sent["chat_id"], 10)
        self.assertIn("бот Stead", sent["text"])
        keyboard = sent["reply_markup"]
        labels = [row[0]["text"] for row in keyboard["keyboard"]]
        self.assertEqual(labels, [MENU_BUG, MENU_IMPROVEMENT, MENU_SUPPORT, MENU_LETTER])

        self.service.handle_update(message(10, 10, "user1", MENU_BUG))
        self.assertIn("/cancel", self.api.text_for(10)[-1])
        self.service.handle_update(message(10, 10, "user1", "мой текст"))
        self.assertEqual(len(self.service.state.queue), 1)
        self.assertIsNone(self.service.state.get_awaiting(10))

        self.service.handle_update(message(20, 20, "user2", MENU_LETTER))
        self.service.handle_update(message(20, 20, "user2", "/cancel"))
        self.assertIn("Отменено", self.api.text_for(20)[-1])
        self.service.handle_update(message(20, 20, "user2", "не должно стать заявкой"))
        self.assertEqual(len(self.service.state.queue), 1)
        self.service.handle_update(message(20, 20, "user2", "/cancel"))
        self.assertIn("нечего отменять", self.api.text_for(20)[-1])

    def test_application_queued_when_owner_unknown_then_delivered_after_owner_start(self):
        self.service.handle_update(message(10, 10, "user1", MENU_BUG))
        self.service.handle_update(message(10, 10, "user1", "Не запускается контейнер"))
        self.assertEqual(len(self.service.state.queue), 1)
        self.assertEqual(self.service.state.queue[0].kind, "bug")
        self.assertEqual(self.service.state.queue[0].username, "user1")
        self.assertIn("принята", self.api.text_for(10)[-1])
        persisted = json.loads(self.state_path.read_text(encoding="utf-8"))
        self.assertEqual(len(persisted["queue"]), 1)

        # Чужой /start не привязывает владельца и не досылает очередь.
        self.service.handle_update(message(30, 30, "stranger", "/start"))
        self.assertIsNone(self.service.state.owner_chat_id)
        self.assertEqual(len(self.service.state.queue), 1)
        self.assertEqual(self.api.text_for(30)[-1], self.api.text_for(30)[-1])

        # Владелец пишет /start — chat_id запоминается, очередь уходит ему.
        self.service.handle_update(message(999, 999, "Burmistery", "/start"))
        self.assertEqual(self.service.state.owner_chat_id, 999)
        owner_texts = self.api.text_for(999)
        self.assertTrue(any("chat_id: 999" in text for text in owner_texts))
        self.assertEqual(len(self.service.state.queue), 0)
        forwarded = [text for text in owner_texts if text.startswith("Новая заявка:")]
        self.assertEqual(len(forwarded), 1)
        self.assertIn("Сообщить об ошибке", forwarded[0])
        self.assertIn("@user1", forwarded[0])
        self.assertIn("id 10", forwarded[0])
        self.assertIn("Не запускается контейнер", forwarded[0])
        persisted = json.loads(self.state_path.read_text(encoding="utf-8"))
        self.assertEqual(persisted["owner_chat_id"], 999)
        self.assertEqual(persisted["queue"], [])

    def test_application_forwarded_immediately_when_owner_chat_id_from_env(self):
        config = BotConfig(
            token="test-token-not-real",
            owner_username="burmistery",
            owner_chat_id=777,
            support_path=self.support_path,
            state_path=self.state_path,
            poll_timeout=1,
            api_base="http://127.0.0.1:9",
        )
        service = BotService(self.api, config, BotState())
        service.handle_update(message(10, 10, "user1", MENU_IMPROVEMENT))
        service.handle_update(message(10, 10, "user1", "Добавить тёмную тему"))
        self.assertEqual(len(service.state.queue), 0)
        self.assertIn("отправлено автору", self.api.text_for(10)[-1])
        forwarded = [item for item in self.api.messages if item["chat_id"] == 777]
        self.assertEqual(len(forwarded), 1)
        self.assertIn("Предложить улучшение", forwarded[0]["text"])
        self.assertIn("Добавить тёмную тему", forwarded[0]["text"])
        self.assertIsNone(forwarded[0]["reply_markup"])

    def test_failed_owner_delivery_keeps_application_in_queue(self):
        self.service.handle_update(message(10, 10, "user1", MENU_BUG))
        self.service.handle_update(message(10, 10, "user1", "Заявка"))
        self.service.state.owner_chat_id = 999
        self.service.state.save(self.state_path)
        self.api.fail_chat = 999
        self.assertEqual(self.service.flush_queue(), 0)
        self.assertEqual(len(self.service.state.queue), 1)
        self.api.fail_chat = None
        self.service.handle_update(message(999, 999, "burmistery", "/start"))
        self.assertEqual(len(self.service.state.queue), 0)
        forwarded = [item for item in self.api.messages if item["chat_id"] == 999]
        self.assertTrue(any("Заявка" in item["text"] for item in forwarded))

    def test_support_missing_config_gives_clear_answer(self):
        self.service.handle_update(message(10, 10, "user1", MENU_SUPPORT))
        reply = self.api.text_for(10)[-1]
        self.assertIn("не настроены", reply)
        self.assertEqual(self.api.photos, [])
        self.assertEqual(self.service.state.queue, [])
        self.assertIsNotNone(self.api.messages[-1]["reply_markup"])

    def test_support_valid_config_and_qr_photo(self):
        qr = self.root / "qr-sbp.png"
        qr.write_bytes(b"\x89PNG\r\n\x1a\nfake")
        self.support_path.write_text(
            json.dumps(
                {
                    "title": "Поддержать автора",
                    "intro": "Спасибо!",
                    "methods": [
                        {"name": "СБП", "details": "Перевод по номеру", "qr_file": "qr-sbp.png"},
                        {"name": "Boosty", "url": "https://boosty.to/example"},
                    ],
                    "footer": "Спасибо за поддержку!",
                    "payments": {"enabled": False, "provider": ""},
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
        self.service.handle_update(message(10, 10, "user1", MENU_SUPPORT))
        reply = self.api.text_for(10)[-1]
        self.assertIn("Перевод по номеру", reply)
        self.assertIn("QR-код: отдельным сообщением ниже.", reply)
        self.assertIn("https://boosty.to/example", reply)
        self.assertEqual(len(self.api.photos), 1)
        self.assertEqual(self.api.photos[0]["path"], qr)
        self.assertIn("СБП", self.api.photos[0]["caption"])

    def test_support_invalid_config_does_not_crash(self):
        self.support_path.write_text("{bad json", encoding="utf-8")
        self.service.handle_update(message(10, 10, "user1", MENU_SUPPORT))
        self.assertIn("не настроены", self.api.text_for(10)[-1])
        self.assertEqual(self.api.photos, [])

    def test_unknown_text_and_commands_show_menu_hint(self):
        self.service.handle_update(message(10, 10, "user1", "просто текст"))
        self.assertIn("Выберите действие", self.api.text_for(10)[-1])
        self.service.handle_update(message(10, 10, "user1", "/unknown"))
        self.assertIn("Выберите действие", self.api.text_for(10)[-1])
        self.assertEqual(self.service.state.queue, [])

    def test_bot_messages_and_non_text_are_ignored_or_answered(self):
        self.service.handle_update({"message": {"chat": {"id": 10}, "from": {"id": 1, "is_bot": True}, "text": MENU_SUPPORT}})
        self.assertEqual(self.api.messages, [])
        self.service.handle_update({"message": {"chat": {"id": 10}, "from": {"id": 1, "first_name": "A"}, "sticker": {}}})
        self.assertIn("текстовое", self.api.text_for(10)[-1])

    def test_long_application_is_split_for_telegram_limit(self):
        config = BotConfig(
            token="test-token-not-real",
            owner_username="burmistery",
            owner_chat_id=777,
            support_path=self.support_path,
            state_path=self.state_path,
            poll_timeout=1,
            api_base="http://127.0.0.1:9",
        )
        service = BotService(self.api, config, BotState())
        service.handle_update(message(10, 10, "user1", MENU_BUG))
        service.handle_update(message(10, 10, "user1", "а" * 9000))
        owner_messages = [item for item in self.api.messages if item["chat_id"] == 777]
        self.assertGreater(len(owner_messages), 2)
        self.assertTrue(all(len(item["text"]) <= 4000 for item in owner_messages))
        self.assertEqual(service.state.queue, [])


class ConfigTests(unittest.TestCase):
    def test_config_from_env_and_defaults(self):
        config = BotConfig.from_env(
            {
                "STEAD_BOT_TOKEN": " 123:abc ",
                "STEAD_BOT_OWNER_CHAT_ID": "999",
            },
            base_dir="/tmp/steady-bot-test",
        )
        self.assertEqual(config.token, "123:abc")
        self.assertNotIn("123:abc", repr(config))
        self.assertEqual(config.owner_username, "burmistery")
        self.assertEqual(config.owner_chat_id, 999)
        self.assertEqual(config.support_path, Path("/tmp/steady-bot-test/support.json"))
        self.assertEqual(config.state_path, Path("/tmp/steady-bot-test/state.json"))

    def test_config_from_env_validates_values(self):
        with self.assertRaises(BotConfigError):
            BotConfig.from_env({})
        with self.assertRaises(BotConfigError):
            BotConfig.from_env({"STEAD_BOT_TOKEN": "x", "STEAD_BOT_OWNER_CHAT_ID": "abc"})
        with self.assertRaises(BotConfigError):
            BotConfig.from_env({"STEAD_BOT_TOKEN": "x y"})
        with self.assertRaises(BotConfigError):
            BotConfig.from_env({"STEAD_BOT_TOKEN": "x", "STEAD_BOT_POLL_TIMEOUT": "0"})
        config = BotConfig.from_env(
            {
                "STEAD_BOT_TOKEN": "x",
                "STEAD_BOT_OWNER_USERNAME": "",
                "STEAD_BOT_SUPPORT_FILE": "/etc/stead-bot/support.json",
                "STEAD_BOT_STATE_FILE": "/var/lib/stead-bot/state.json",
            }
        )
        self.assertIsNone(config.owner_username)
        self.assertEqual(config.support_path, Path("/etc/stead-bot/support.json"))
        self.assertEqual(config.state_path, Path("/var/lib/stead-bot/state.json"))

    def test_check_config_offline_without_token_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            support = root / "support.json"
            support.write_text(
                json.dumps({"methods": [{"name": "СБП", "details": "номер"}]}, ensure_ascii=False),
                encoding="utf-8",
            )
            config = BotConfig.from_env(
                {
                    "STEAD_BOT_TOKEN": "dummy-token-for-test",
                    "STEAD_BOT_SUPPORT_FILE": str(support),
                    "STEAD_BOT_STATE_FILE": str(root / "state.json"),
                }
            )
            import io
            from contextlib import redirect_stdout, redirect_stderr

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = check_config(config)
            self.assertEqual(code, 0)
            self.assertNotIn("dummy-token-for-test", out.getvalue() + err.getvalue())
            self.assertIn("способов=1", out.getvalue())


if __name__ == "__main__":
    unittest.main()
