"""Invented fixtures only. No network, device or provider calls."""
import json
from pathlib import Path
import unittest

from canopy_brain.safety import PrivacyShield


class SecretTextTests(unittest.TestCase):
    def setUp(self):
        self.shield = PrivacyShield()

    def test_shared_contract(self):
        path = Path(__file__).resolve().parents[2] / "protocol" / "secret-text-v1.json"
        rows = json.loads(path.read_text(encoding="utf-8"))
        self.assertTrue(rows)
        for row in rows:
            with self.subTest(**row):
                text = row["text"]
                self.assertIn(row["recipient"], ("online", "local"))
                self.assertIn(row["expected"], ("kept", "withheld"))
                if row["kind"] == "screen_area":
                    result = self.shield.scrub_area(text, recipient=row["recipient"])
                else:
                    result = {"request": self.shield.scrub_request,
                              "control_name": self.shield.scrub_label}[row["kind"]](text)
                if row["expected"] == "kept":
                    self.assertEqual(result, (text, {}))
                else:
                    self.assertTrue(result[1])
                    if row["kind"] == "screen_area":
                        wrapped = "Public\n" + text + "\n\nEnd"
                        safe, _ = self.shield.scrub_area(wrapped, recipient=row["recipient"])
                        if row["recipient"] == "online":
                            self.assertEqual(safe, "")
                        else:
                            self.assertEqual(safe, "Public\n\nEnd" if not text.startswith("Two matches") else
                                             "Public\nTwo matches\n\nEnd")
                    elif row["kind"] == "control_name":
                        self.assertEqual(result[0], "")
                    else:
                        self.assertNotEqual(result[0], text)

    def test_ordinary_requests_survive(self):
        for text in ("the area code is 011", "open the PIN board note", "write code review at 1500",
                     "pin this note", "Zip code 700001", "open password settings", "reset my password",
                     "mera password badalna hai", "find the email about the verification code",
                     "open 1Password", "turn on two-factor login"):
            with self.subTest(text=text):
                self.assertEqual(self.shield.scrub_request(text), (text, {}))

    def test_values_block_without_losing_unrelated_instructions(self):
        for phrase, secret in (("password: sample", "sample"), ("client_secret=example", "example"),
                               ('password "blue horse 42"', "blue horse 42"), ("OTP 1234 56", "56"),
                               ("PIN 12-34", "12-34"), ("CVV 123", "123"), ("passcode hai demo", "demo"),
                               ("पासवर्ड है नमूना", "नमूना"), ("आपका कोड १२३४ है", "१२३४"),
                               ("123456 is your verification code", "123456")):
            with self.subTest(phrase=phrase):
                masked, counts = self.shield.scrub_request("before " + phrase + " then save")
                self.assertTrue(counts)
                self.assertNotIn(secret, masked)
                self.assertTrue(masked.startswith("before ") and masked.endswith(" then save"))
        self.assertTrue(self.shield.scrub_request("my password is blue horse 42")[1])
        self.assertEqual(self.shield.REQUEST_BLOCKED, "Your request seems to contain a password, code or card number, "
                         "so Canopy stopped. Please type it into the app yourself.")

    def test_punctuated_links_and_fragmented_labels(self):
        for link in ("is:", "is :", "hai:", "है:", "is="):
            text = f"my password {link} sample then save"
            self.assertEqual(self.shield.scrub_request(text)[0],
                             f"my password {link} [REDACTED_SECRET] then save")
        for value in ("123456 is your\nverification\ncode", "Pass\nword: secret123"):
            text = f"Public\n{value}\n\nEnd"
            for recipient in ("online", "unknown"):
                self.assertEqual(self.shield.scrub_area(text, recipient=recipient)[0], "")
            self.assertEqual(self.shield.scrub_area(text, recipient="local")[0], "Public\n\nEnd")

    def test_split_screen_secrets_with_surrounding_text_and_later_otp(self):
        cases = (
            ("Public\nPass\nword: secret123\n\nEnd", ("secret123",), "Public\n\nEnd"),
            ("123456 is your\nverification\ncode\n\nOTP: 9999", ("123456", "9999"), "\n"),
        )
        for text, secrets, local in cases:
            for recipient in ("online", "local"):
                safe, counts = self.shield.scrub_area(text, recipient=recipient)
                for secret in secrets:
                    with self.subTest(recipient=recipient, secret=secret):
                        self.assertNotIn(secret, safe)
                with self.subTest(recipient=recipient, text=text):
                    self.assertTrue(counts)
                    self.assertEqual(safe, local if recipient == "local" else "")

    def test_split_identifier_and_request_boundaries(self):
        for route in ("local", "online"):
            self.assertEqual(self.shield.scrub_area("sk-1234567890\nabcdefghijklmnop", recipient=route)[0], "")
        self.assertEqual(self.shield.scrub_request("reset my password\nthen open Notes"),
                         ("reset my password\nthen open Notes", {}))
        self.assertEqual(self.shield.scrub_request("type 4111 1111 1111 1111")[0], "type [REDACTED_CARD]")

    def test_short_controls(self):
        for label in ("PIN", "Verification code", "OTP", "Password", "कोड"):
            self.assertEqual(self.shield.scrub_label(label), (label, {}))
        for label in ("PIN 4821", "Verification code 123 456", "OTP: 1234", "Password: sample",
                      "123456 आपका कोड", "access_token=sample"):
            self.assertEqual(self.shield.scrub_label(label)[0], "")

    def test_pin_commands_depend_on_source(self):
        for text in ("PIN board", "pin this note"):
            self.assertEqual(self.shield.scrub_area(text)[0], "")
            self.assertEqual(self.shield.scrub_request(text), (text, {}))
            self.assertEqual(self.shield.scrub_label(text), (text, {}))

    def test_local_prompts_do_not_swallow_ordinary_page(self):
        for prompt in ("Password", "Forgot password?"):
            text = f"Account settings\n{prompt}\nManage your account\nSign out"
            self.assertEqual(self.shield.scrub_area(text)[0], "")
            self.assertEqual(self.shield.scrub_area(text, recipient="local")[0],
                             "Account settings\nManage your account\nSign out")
        for value in ("sample", "blue horse 42"):
            self.assertEqual(self.shield.scrub_area(f"Password\n{value}\n\nHelp", recipient="local")[0], "\nHelp")

    def test_area_recipient_and_boundaries(self):
        for value in ("Passwords\nexample", "Secret\nexample\nexample", "PIN: 4821", "client_secret: example",
                      "OTP\n12-34", "आपका कोड\n१२३४", "1234\naapka code", "CVV 123",
                      "sk-1234567890abcdefghijklmnop", "Card 4111-1111-1111-1111"):
            text = "before\n" + value + "\nafter\n\nkeep"
            with self.subTest(value=value):
                self.assertEqual(self.shield.scrub_area(text)[0], "")
                self.assertEqual(self.shield.scrub_area(text, recipient="unknown")[0], "")
                self.assertEqual(self.shield.scrub_area(text, recipient="local")[0], "before\n\nkeep")
        text = "Password\r\na\r\nb\r\nc\r\nd\r\ne\r\nkeep"
        self.assertEqual(self.shield.scrub_area(text, recipient="local")[0], "keep")
