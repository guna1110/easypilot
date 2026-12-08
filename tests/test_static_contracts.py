import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class StaticContractTests(unittest.TestCase):
    def test_booking_migrations_contain_capacity_and_rls_guards(self):
        v1 = (ROOT / "booking_schema.sql").read_text(encoding="utf-8")
        v2 = (ROOT / "booking_schema_v2.sql").read_text(encoding="utf-8")
        v3 = (ROOT / "booking_schema_v3.sql").read_text(encoding="utf-8")
        v4 = (ROOT / "booking_schema_v4.sql").read_text(encoding="utf-8")
        self.assertIn("for update", v1.lower())
        self.assertIn("starts_at < p_ends_at", v1)
        self.assertIn("ends_at > p_starts_at", v1)
        self.assertIn("enable row level security", v1.lower())
        self.assertIn("public_booking_enabled", v2)
        self.assertIn("payment_status", v2)
        self.assertIn("for update", v2.lower())
        self.assertIn("to anon, authenticated", v2.lower())
        self.assertIn("to authenticated", v2.lower())
        self.assertIn("ep_business_profiles", v3)
        self.assertIn("privacy_acknowledged_at", v3)
        self.assertIn("p_privacy_acknowledged", v3)
        self.assertIn("ep_webhook_events", v3)
        self.assertIn("ep_claim_webhook_event", v3)
        self.assertIn("processing_status='failed'", v3)
        self.assertIn("ep_process_payment_webhook", v4)
        self.assertIn("ep_payment_notifications", v4)
        self.assertIn("for update skip locked", v4.lower())
        self.assertIn("ep_claim_payment_notification", v4)
        self.assertIn("ep_finish_payment_notification", v4)

    def test_frontend_has_customer_booking_and_analytics_views(self):
        html = (ROOT / "index.html").read_text(encoding="utf-8")
        self.assertIn('id="publicBookingPage"', html)
        self.assertIn('id="bookingMetricRevenue"', html)
        self.assertIn("async function submitPublicBooking()", html)
        self.assertIn("copyBookingLink", html)
        self.assertIn("stripe_configured", html)
        self.assertIn("razorpay_configured", html)
        self.assertIn('id="publicPrivacyAck"', html)
        self.assertIn('id="businessPrivacyUrl"', html)
        self.assertIn("saveBusinessProfile", html)
        self.assertIn("publicPrivacyVersion", html)
        self.assertIn('data-view="bookings"', html)

    def test_no_duplicate_bookings_navigation_item(self):
        html = (ROOT / "index.html").read_text(encoding="utf-8")
        nav_start = html.index('<nav class="nav">')
        nav_end = html.index("</nav>", nav_start)
        nav = html[nav_start:nav_end]
        self.assertEqual(nav.count('data-view="bookings"'), 1)

    def test_inline_javascript_syntax(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("Node.js is not installed.")
        html = (ROOT / "index.html").read_text(encoding="utf-8")
        start = html.index("<script>") + len("<script>")
        end = html.index("</script>", start)
        script = html[start:end]
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as f:
            f.write(script)
            name = f.name
        try:
            result = subprocess.run([node, "--check", name], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
        finally:
            Path(name).unlink(missing_ok=True)

    def test_no_secret_files_are_tracked(self):
        ignore = (ROOT / ".gitignore").read_text(encoding="utf-8")
        for filename in ("gemini_key.txt", "supabase_url.txt", "supabase_publishable_key.txt", ".env", "razorpay_key_secret.txt"):
            self.assertIn(filename, ignore)


if __name__ == "__main__":
    unittest.main()
