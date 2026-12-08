import hashlib
import hmac
import json
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import server


class BookingUnitTests(unittest.TestCase):
    def future_times(self, minutes=30):
        start = datetime.now(timezone.utc) + timedelta(days=2)
        end = start + timedelta(minutes=minutes)
        return start.isoformat(), end.isoformat()

    def test_service_creation_passes_public_setting_to_supabase(self):
        expected = {"id": 9, "name": "Consultation", "public_booking_enabled": True}
        with patch.object(server, "supa", return_value=[expected]) as mock_supa:
            actual = server.create_service({
                "name": "Consultation",
                "booking_type": "consultation",
                "duration_minutes": 30,
                "price": 500,
                "currency": "INR",
                "capacity": 1,
                "public_booking_enabled": True,
            }, "user-jwt")
        self.assertEqual(actual, expected)
        self.assertTrue(mock_supa.call_args.args[3]["public_booking_enabled"])

    def test_service_rejects_invalid_currency_before_database_write(self):
        with patch.object(server, "supa") as mock_supa:
            with self.assertRaises(ValueError):
                server.create_service({"name": "Room", "currency": "RUPEES"}, "user-jwt")
        mock_supa.assert_not_called()

    def test_datetime_requires_explicit_timezone(self):
        with self.assertRaises(ValueError):
            server.normalize_booking_datetime("2026-12-15T10:00", "Start")
        normalized = server.normalize_booking_datetime("2026-12-15T10:00:00+05:30", "Start")
        self.assertTrue(normalized.endswith("+00:00"))

    def test_public_booking_creates_pending_request_and_sends_no_secret_to_customer(self):
        starts_at, ends_at = self.future_times(30)
        service = {
            "id": 9, "name": "Demo Consultation", "booking_type": "appointment",
            "duration_minutes": 30, "price": 500, "currency": "INR", "capacity": 1,
        }
        booking = {
            "id": 101, "starts_at": starts_at, "ends_at": ends_at,
            "price_total": 500, "status": "pending", "payment_status": "unpaid",
        }
        with patch.object(server, "supa_public", side_effect=[service, booking]) as public_call, \
             patch.object(server, "send_booking_email", return_value=False), \
             patch.object(server, "STRIPE_CONFIGURED", False):
            result = server.create_public_booking({
                "token": "1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0",
                "customer_name": "Demo Customer",
                "customer_email": "demo@example.com",
                "starts_at": starts_at,
                "ends_at": ends_at,
                "quantity": 1,
            })
        self.assertEqual(result["booking_reference"], 101)
        self.assertEqual(result["status"], "pending")
        self.assertTrue(result["payment_required"])
        self.assertFalse(result["payment_configured"])
        self.assertNotIn("public_confirmation_token", result)
        self.assertEqual(public_call.call_count, 2)

    def test_public_booking_rejects_invalid_email(self):
        starts_at, ends_at = self.future_times(30)
        service = {"name": "Consultation", "duration_minutes": 30, "price": 0, "currency": "INR"}
        with patch.object(server, "supa_public", return_value=service) as public_call:
            with self.assertRaises(ValueError):
                server.create_public_booking({
                    "token": "1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0",
                    "customer_name": "Demo",
                    "customer_email": "not-an-email",
                    "starts_at": starts_at,
                    "ends_at": ends_at,
                    "quantity": 1,
                })
        public_call.assert_called_once()

    def test_public_booking_rejects_wrong_duration(self):
        starts_at, ends_at = self.future_times(15)
        service = {"name": "Consultation", "duration_minutes": 30, "price": 0, "currency": "INR"}
        with patch.object(server, "supa_public", return_value=service) as public_call:
            with self.assertRaises(ValueError):
                server.create_public_booking({
                    "token": "1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0",
                    "customer_name": "Demo",
                    "customer_email": "demo@example.com",
                    "starts_at": starts_at,
                    "ends_at": ends_at,
                    "quantity": 1,
                })
        public_call.assert_called_once()

    def test_public_token_validation(self):
        self.assertEqual(
            server.valid_public_token("1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0"),
            "1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0",
        )
        with self.assertRaises(ValueError):
            server.valid_public_token("not-a-token")

    def test_stripe_signature_accepts_valid_and_rejects_tampered_payload(self):
        payload = json.dumps({"type": "checkout.session.completed"}).encode()
        timestamp = int(server.time.time())
        secret = "whsec_test_only"
        digest = hmac.new(secret.encode(), str(timestamp).encode() + b"." + payload, hashlib.sha256).hexdigest()
        header = f"t={timestamp},v1={digest}"
        with patch.object(server, "STRIPE_WEBHOOK_SECRET", secret):
            event = server.verify_stripe_signature(payload, header)
            self.assertEqual(event["type"], "checkout.session.completed")
            with self.assertRaises(ValueError):
                server.verify_stripe_signature(payload + b" ", header)

    def test_stripe_signature_rejects_stale_timestamp(self):
        payload = b'{"type":"noop"}'
        timestamp = int(server.time.time()) - 600
        secret = "whsec_test_only"
        digest = hmac.new(secret.encode(), str(timestamp).encode() + b"." + payload, hashlib.sha256).hexdigest()
        with patch.object(server, "STRIPE_WEBHOOK_SECRET", secret):
            with self.assertRaises(ValueError):
                server.verify_stripe_signature(payload, f"t={timestamp},v1={digest}")

    def test_stripe_minor_units(self):
        self.assertEqual(server._stripe_minor_amount(500, "INR"), 50000)
        self.assertEqual(server._stripe_minor_amount(500, "JPY"), 500)
        with self.assertRaises(ValueError):
            server._stripe_minor_amount(0, "INR")

    def test_booking_analytics_uses_authenticated_rpc(self):
        with patch.object(server, "supa", return_value={"total": 3}) as mock_supa:
            result = server.booking_analytics("user-jwt")
        self.assertEqual(result, {"total": 3})
        self.assertEqual(mock_supa.call_args.args[:3], ("rpc/ep_booking_analytics", "user-jwt", "POST"))


if __name__ == "__main__":
    unittest.main()
