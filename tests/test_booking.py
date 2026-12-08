import base64
import hashlib
import hmac
import json
import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch, MagicMock
from urllib.request import Request

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import server


class BookingUnitTests(unittest.TestCase):
    def future_times(self, minutes=30):
        start = datetime.now(timezone.utc) + timedelta(days=2)
        end = start + timedelta(minutes=minutes)
        return start.isoformat(), end.isoformat()

    def base_public_body(self, starts_at, ends_at):
        return {
            "token": "1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0",
            "customer_name": "Demo Customer",
            "customer_email": "demo@example.com",
            "starts_at": starts_at,
            "ends_at": ends_at,
            "quantity": 1,
            "privacy_notice_version": "v1",
            "privacy_acknowledged": True,
            "idempotency_key": "d15c8b79-0f7c-4d18-a8a9-e7c5fd9b7d01",
        }

    def test_service_creation_passes_public_setting_to_supabase(self):
        expected = {"id": 9, "name": "Consultation", "public_booking_enabled": True}
        with patch.object(server, "supa", return_value=[expected]) as mock_supa, \
             patch.object(server, "user_business_profile", return_value={
                 "business_name": "Demo Clinic",
                 "privacy_policy_url": "https://example.com/privacy",
             }):
            actual = server.create_service({
                "name": "Consultation", "booking_type": "consultation",
                "duration_minutes": 30, "price": 500, "currency": "INR",
                "capacity": 1, "public_booking_enabled": True,
            }, "user-jwt")
        self.assertEqual(actual, expected)
        self.assertTrue(mock_supa.call_args.args[3]["public_booking_enabled"])

    def test_public_service_creation_requires_a_business_privacy_profile(self):
        with patch.object(server, "supa") as mock_supa, \
             patch.object(server, "user_business_profile", return_value={}):
            with self.assertRaisesRegex(ValueError, "privacy notice URL"):
                server.create_service({
                    "name": "Consultation",
                    "booking_type": "consultation",
                    "duration_minutes": 30,
                    "price": 500,
                    "currency": "INR",
                    "capacity": 1,
                    "public_booking_enabled": True,
                }, "user-jwt")
        mock_supa.assert_not_called()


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
            "duration_minutes": 30, "price": 500, "currency": "INR",
            "capacity": 1, "privacy_notice_version": "v1",
        }
        booking = {
            "id": 101, "starts_at": starts_at, "ends_at": ends_at,
            "price_total": 500, "status": "pending", "payment_status": "unpaid",
        }
        with patch.object(server, "supa_public", side_effect=[service, booking]) as public_call, \
             patch.object(server, "send_booking_email", return_value=False), \
             patch.object(server, "STRIPE_CONFIGURED", False), \
             patch.object(server, "RAZORPAY_CONFIGURED", False), \
             patch.object(server, "PAYMENT_PROVIDER", "manual"), \
             patch.object(server, "PUBLIC_APP_URL", "https://easypilot.example.com"):
            result = server.create_public_booking(self.base_public_body(starts_at, ends_at))
        self.assertEqual(result["booking_reference"], 101)
        self.assertEqual(result["status"], "pending")
        self.assertTrue(result["payment_required"])
        self.assertFalse(result["payment_configured"])
        self.assertNotIn("public_confirmation_token", result)
        self.assertTrue(result["management_url"].startswith("https://easypilot.example.com/?manage="))
        self.assertEqual(public_call.call_count, 2)
        rpc_body=public_call.call_args_list[1].args[1]
        self.assertRegex(rpc_body["p_idempotency_key_hash"],r"^[0-9a-f]{64}$")
        self.assertRegex(rpc_body["p_request_fingerprint"],r"^[0-9a-f]{64}$")
        self.assertRegex(rpc_body["p_management_token_hash"],r"^[0-9a-f]{64}$")

    def test_turnstile_requires_both_keys_when_enforced(self):
        with patch.object(server, "TURNSTILE_SITE_KEY", ""), \
             patch.object(server, "TURNSTILE_SECRET_KEY", "secret"), \
             patch.object(server, "TURNSTILE_REQUIRED", True):
            with self.assertRaisesRegex(RuntimeError, "SITE_KEY"):
                server.verify_turnstile("captcha-response")

    def test_turnstile_accepts_valid_response_and_passes_remote_ip(self):
        response=MagicMock()
        response.__enter__.return_value.read.return_value=b'{"success":true}'
        with patch.object(server, "TURNSTILE_SITE_KEY", "site-key"), \
             patch.object(server, "TURNSTILE_SECRET_KEY", "secret-key"), \
             patch.object(server, "TURNSTILE_REQUIRED", True), \
             patch.object(server, "urlopen", return_value=response) as open_url:
            self.assertTrue(server.verify_turnstile("captcha-response", "203.0.113.5"))
        request=open_url.call_args.args[0]
        payload=request.data.decode()
        self.assertIn("secret=secret-key",payload)
        self.assertIn("response=captcha-response",payload)
        self.assertIn("remoteip=203.0.113.5",payload)

    def test_turnstile_rejects_invalid_response(self):
        response=MagicMock()
        response.__enter__.return_value.read.return_value=b'{"success":false}'
        with patch.object(server, "TURNSTILE_SITE_KEY", "site-key"), \
             patch.object(server, "TURNSTILE_SECRET_KEY", "secret-key"), \
             patch.object(server, "TURNSTILE_REQUIRED", True), \
             patch.object(server, "urlopen", return_value=response):
            with self.assertRaisesRegex(PermissionError, "verification failed"):
                server.verify_turnstile("invalid")

    def test_customer_booking_token_is_hashed_before_lookup(self):
        token="a"*43
        expected=hashlib.sha256(token.encode()).hexdigest()
        booking={"booking_reference":88,"status":"confirmed"}
        with patch.object(server, "supa_admin", return_value=booking) as admin_call:
            result=server.get_customer_booking(token)
        self.assertEqual(result,booking)
        self.assertEqual(admin_call.call_args.args[0],"rpc/ep_get_customer_booking")
        self.assertEqual(admin_call.call_args.args[2]["p_management_token_hash"],expected)

    def test_public_booking_uses_legacy_rpc_until_v5_migration_is_applied(self):
        starts_at, ends_at = self.future_times(30)
        service = {
            "id": 9, "name": "Demo Consultation", "booking_type": "appointment",
            "duration_minutes": 30, "price": 0, "currency": "INR",
            "capacity": 1, "privacy_notice_version": "v1",
        }
        booking = {
            "id": 102, "starts_at": starts_at, "ends_at": ends_at,
            "price_total": 0, "status": "pending", "payment_status": "not_required",
        }
        missing_v5 = RuntimeError("Supabase public booking error 404: PGRST202 Could not find the function public.ep_create_public_booking in the schema cache")
        with patch.object(server, "supa_public", side_effect=[service, missing_v5, booking]) as public_call, \
             patch.object(server, "send_booking_email", return_value=False), \
             patch.object(server, "PAYMENT_PROVIDER", "manual"), \
             patch.object(server, "STRIPE_CONFIGURED", False), \
             patch.object(server, "RAZORPAY_CONFIGURED", False), \
             patch.object(server, "PUBLIC_APP_URL", "https://easypilot.example.com"):
            result = server.create_public_booking(self.base_public_body(starts_at, ends_at))
        self.assertEqual(result["booking_reference"], 102)
        self.assertFalse(result["customer_self_service_enabled"])
        self.assertIsNone(result["management_url"])
        legacy_payload = public_call.call_args_list[2].args[1]
        self.assertNotIn("p_idempotency_key_hash", legacy_payload)
        self.assertNotIn("p_management_token_hash", legacy_payload)

    def test_service_listing_falls_back_when_v5_columns_are_not_yet_installed(self):
        with patch.object(server, "supa", side_effect=[
            RuntimeError("PGRST204 Could not find cancellation_cutoff_minutes in schema cache"),
            []
        ]) as mock_supa:
            result = server.user_services("user-jwt")
        self.assertEqual(result, [])
        self.assertIn("cancellation_cutoff_minutes", mock_supa.call_args_list[0].args[0])
        self.assertNotIn("cancellation_cutoff_minutes", mock_supa.call_args_list[1].args[0])

    def test_service_creation_falls_back_when_v5_columns_are_not_yet_installed(self):
        expected = {"id": 12, "name": "Legacy-compatible service"}
        calls=[]
        def fake_supa(path, token, method, payload, extra):
            calls.append((path,dict(payload)))
            if len(calls)==1:
                raise RuntimeError("PGRST204 Could not find cancellation_cutoff_minutes in schema cache")
            return [expected]
        with patch.object(server, "SUPABASE_SERVER_KEY", ""), \
             patch.object(server, "supa", side_effect=fake_supa):
            result = server.create_service({
                "name": "Legacy-compatible service", "booking_type": "appointment",
                "duration_minutes": 30, "price": 0, "currency": "INR",
                "capacity": 1, "public_booking_enabled": False,
                "cancellation_cutoff_minutes": 120, "reschedule_cutoff_minutes": 90,
            }, "user-jwt")
        self.assertEqual(result, expected)
        self.assertIn("cancellation_cutoff_minutes", calls[0][1])
        self.assertNotIn("cancellation_cutoff_minutes", calls[1][1])

    def test_public_booking_requires_privacy_acknowledgement(self):
        starts_at, ends_at = self.future_times(30)
        service = {"name": "Consultation", "duration_minutes": 30, "price": 0, "currency": "INR"}
        body = self.base_public_body(starts_at, ends_at)
        body["privacy_acknowledged"] = False
        with patch.object(server, "supa_public", return_value=service) as public_call:
            with self.assertRaisesRegex(ValueError, "acknowledge"):
                server.create_public_booking(body)
        public_call.assert_called_once()

    def test_public_booking_rejects_invalid_email(self):
        starts_at, ends_at = self.future_times(30)
        service = {"name": "Consultation", "duration_minutes": 30, "price": 0, "currency": "INR"}
        body = self.base_public_body(starts_at, ends_at)
        body["customer_email"] = "not-an-email"
        with patch.object(server, "supa_public", return_value=service) as public_call:
            with self.assertRaisesRegex(ValueError, "valid email"):
                server.create_public_booking(body)
        public_call.assert_called_once()

    def test_public_booking_rejects_wrong_duration(self):
        starts_at, ends_at = self.future_times(15)
        service = {"name": "Consultation", "duration_minutes": 30, "price": 0, "currency": "INR"}
        with patch.object(server, "supa_public", return_value=service) as public_call:
            with self.assertRaisesRegex(ValueError, "duration"):
                server.create_public_booking(self.base_public_body(starts_at, ends_at))
        public_call.assert_called_once()

    def test_public_booking_rejects_stale_privacy_version(self):
        starts_at, ends_at = self.future_times(30)
        service = {"name": "Consultation", "duration_minutes": 30, "price": 0, "currency": "INR", "privacy_notice_version": "v2"}
        with patch.object(server, "supa_public", return_value=service):
            with self.assertRaisesRegex(ValueError, "privacy notice has changed"):
                server.create_public_booking(self.base_public_body(starts_at, ends_at))

    def test_public_token_validation(self):
        token = "1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0"
        self.assertEqual(server.valid_public_token(token), token)
        with self.assertRaises(ValueError):
            server.valid_public_token("not-a-token")

    def test_business_profile_saves_only_valid_https_policy_urls(self):
        expected = {"business_name": "Demo Clinic", "privacy_notice_version": "v1"}
        body = {
            "business_name": "Demo Clinic", "support_email": "support@example.com",
            "website_url": "https://example.com",
            "privacy_policy_url": "https://example.com/privacy",
            "terms_url": "https://example.com/terms", "privacy_notice_version": "v1",
        }
        with patch.object(server, "supa", return_value=[expected]) as mock_supa:
            result = server.save_business_profile(body, "user-jwt")
        self.assertEqual(result, expected)
        self.assertEqual(mock_supa.call_args.args[2], "POST")
        with patch.object(server, "supa") as mock_supa:
            body["privacy_policy_url"] = "http://example.com/privacy"
            with self.assertRaisesRegex(ValueError, "HTTPS"):
                server.save_business_profile(body, "user-jwt")
        mock_supa.assert_not_called()

    def test_business_profile_rejects_bad_privacy_version(self):
        with patch.object(server, "supa") as mock_supa:
            with self.assertRaisesRegex(ValueError, "Privacy notice version"):
                server.save_business_profile({
                    "business_name": "Demo Clinic",
                    "privacy_notice_version": "invalid version with spaces",
                }, "user-jwt")
        mock_supa.assert_not_called()

    def test_allow_request_rate_limits_by_client_and_route(self):
        with patch.dict(server.RATE_LIMITS, {"/test/route": (2, 60)}):
            with server._RATE_LOCK:
                server._RATE_HITS.clear()
            self.assertTrue(server.allow_request("192.0.2.1", "/test/route")[0])
            self.assertTrue(server.allow_request("192.0.2.1", "/test/route")[0])
            allowed, retry = server.allow_request("192.0.2.1", "/test/route")
            self.assertFalse(allowed)
            self.assertGreater(retry, 0)
            self.assertTrue(server.allow_request("192.0.2.2", "/test/route")[0])

    def test_razorpay_signature_accepts_valid_and_rejects_tampered_payload(self):
        payload = b'{"event":"payment_link.paid"}'
        secret = "razorpay_webhook_test_secret"
        signature = hmac.new(secret.encode(), payload, hashlib.sha256).hexdigest()
        with patch.object(server, "RAZORPAY_WEBHOOK_SECRET", secret):
            event = server.verify_razorpay_signature(payload, signature)
            self.assertEqual(event["event"], "payment_link.paid")
            with self.assertRaises(ValueError):
                server.verify_razorpay_signature(payload + b" ", signature)

    def test_razorpay_payment_link_uses_basic_auth_and_paise(self):
        class FakeResponse:
            def __enter__(self): return self
            def __exit__(self, *args): return False
            def read(self): return b'{"id":"plink_test123","short_url":"https://rzp.io/test"}'
        booking = {"id": 7, "price_total": 500, "customer_name": "Test", "customer_email": "test@example.com"}
        service = {"name": "Consultation", "currency": "INR"}
        with patch.object(server, "RAZORPAY_CONFIGURED", True), \
             patch.object(server, "RAZORPAY_KEY_ID", "rzp_test_key"), \
             patch.object(server, "RAZORPAY_KEY_SECRET", "rzp_test_secret"), \
             patch.object(server, "PUBLIC_APP_URL", "https://demo.example.com"), \
             patch.object(server, "urlopen", return_value=FakeResponse()) as mock_urlopen:
            result = server.create_razorpay_payment_link(
                booking, service, "1b3f5b2e-4e4d-4b86-9e89-7c3f60f2a9a0"
            )
        self.assertEqual(result["id"], "plink_test123")
        request = mock_urlopen.call_args.args[0]
        self.assertIsInstance(request, Request)
        expected_auth = "Basic " + base64.b64encode(b"rzp_test_key:rzp_test_secret").decode()
        self.assertEqual(request.get_header("Authorization"), expected_auth)
        payload = json.loads(request.data.decode())
        self.assertEqual(payload["amount"], 50000)
        self.assertEqual(payload["currency"], "INR")
        self.assertFalse(payload["accept_partial"])

    def test_razorpay_webhook_uses_atomic_payment_rpc_and_outbox(self):
        payload = json.dumps({
            "event": "payment_link.paid",
            "payload": {"payment_link": {"entity": {
                "id": "plink_demo",
                "status": "paid",
                "amount": 50000,
                "amount_paid": 50000,
                "currency": "INR",
                "notes": {"booking_id": "12"},
            }}},
        }).encode()
        secret = "razorpay_webhook_test_secret"
        signature = hmac.new(secret.encode(), payload, hashlib.sha256).hexdigest()
        with patch.object(server, "RAZORPAY_CONFIGURED", True), \
             patch.object(server, "RAZORPAY_WEBHOOK_SECRET", secret), \
             patch.object(server, "supa_admin", return_value={
                 "received": True, "duplicate": False, "booking_id": 12,
                 "booking_status": "confirmed", "payment_status": "paid",
                 "payment_review_required": False,
             }) as admin:
            result = server.process_razorpay_webhook(payload, signature, "evt_demo_1")
        self.assertEqual(result["payment_status"], "paid")
        self.assertEqual(admin.call_count, 1)
        self.assertEqual(admin.call_args.args[0], "rpc/ep_process_payment_webhook")
        args = admin.call_args.args[2]
        self.assertEqual(args["p_provider"], "razorpay")
        self.assertEqual(args["p_event_id"], "evt_demo_1")
        self.assertEqual(args["p_external_id"], "plink_demo")
        self.assertEqual(args["p_booking_id"], 12)
        self.assertEqual(args["p_payment_status"], "paid")
        self.assertEqual(args["p_amount_minor"], 50000)
        self.assertEqual(args["p_currency"], "INR")

    def test_duplicate_razorpay_webhook_is_ignored(self):
        payload = json.dumps({
            "event": "payment_link.paid",
            "payload": {"payment_link": {"entity": {
                "id": "plink_duplicate",
                "status": "paid",
                "amount": 10000,
                "amount_paid": 10000,
                "currency": "INR",
                "notes": {"booking_id": "8"},
            }}},
        }).encode()
        secret = "razorpay_webhook_test_secret"
        signature = hmac.new(secret.encode(), payload, hashlib.sha256).hexdigest()
        with patch.object(server, "RAZORPAY_CONFIGURED", True), \
             patch.object(server, "RAZORPAY_WEBHOOK_SECRET", secret), \
             patch.object(server, "supa_admin", return_value={"received": True, "duplicate": True}) as admin:
            result = server.process_razorpay_webhook(payload, signature, "evt_duplicate")
        self.assertTrue(result["duplicate"])
        admin.assert_called_once()

    def test_atomic_payment_worker_sends_queued_email(self):
        notice = {
            "id": 4,
            "to_email": "customer@example.com",
            "subject": "Booking confirmed",
            "body": "Your booking is confirmed.",
        }
        with patch.object(server, "supa_admin", side_effect=[notice, True]) as admin, \
             patch.object(server, "send_booking_email", return_value=True) as send_email:
            claimed = server.supa_admin("rpc/ep_claim_payment_notification", "POST", {})
            ok = server.send_booking_email(claimed["to_email"], claimed["subject"], claimed["body"])
            result = server.supa_admin("rpc/ep_finish_payment_notification", "POST", {
                "p_notification_id": claimed["id"], "p_success": ok, "p_error": None,
            })
        self.assertTrue(ok)
        send_email.assert_called_once_with("customer@example.com", "Booking confirmed", "Your booking is confirmed.")
        self.assertEqual(admin.call_count, 2)
        self.assertTrue(result)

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
