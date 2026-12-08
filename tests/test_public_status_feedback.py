import unittest
from unittest.mock import patch

import server


class PublicStatusTests(unittest.TestCase):
    def test_status_reports_database_operational_without_exposing_config(self):
        with patch.object(server, "SUPABASE_URL", "https://project.example"), \
             patch.object(server, "SUPABASE_KEY", "publishable-key"), \
             patch.object(server, "API_KEY", "gemini-key"), \
             patch.object(server, "EMAIL_CONFIGURED", True), \
             patch.object(server, "supa_public", return_value=None) as public_call:
            result=server.public_service_status()
        self.assertEqual(result["status"], "operational")
        self.assertEqual(result["checks"]["database"], "operational")
        self.assertEqual(result["checks"]["ai_credentials"], "configured")
        self.assertEqual(result["checks"]["email_delivery"], "configured")
        self.assertIn("p_public_token", public_call.call_args.args[1])
        serialized=str(result)
        self.assertNotIn("gemini-key",serialized)
        self.assertNotIn("publishable-key",serialized)

    def test_status_reports_database_not_configured(self):
        with patch.object(server, "SUPABASE_URL", ""), \
             patch.object(server, "SUPABASE_KEY", ""):
            result=server.public_service_status()
        self.assertEqual(result["status"], "degraded")
        self.assertEqual(result["checks"]["database"], "not_configured")

    def test_status_reports_database_degraded_when_probe_fails(self):
        with patch.object(server, "SUPABASE_URL", "https://project.example"), \
             patch.object(server, "SUPABASE_KEY", "publishable-key"), \
             patch.object(server, "supa_public", side_effect=RuntimeError("network failure")):
            result=server.public_service_status()
        self.assertEqual(result["status"], "degraded")
        self.assertEqual(result["checks"]["database"], "degraded")


class ProductFeedbackTests(unittest.TestCase):
    def test_create_feedback_saves_validated_payload(self):
        expected={"id":15,"feedback_type":"feature","rating":5,"message":"Please add calendar integration."}
        with patch.object(server, "supa", return_value=[expected]) as call:
            result=server.create_product_feedback({
                "feedback_type":"feature","rating":"5",
                "message":"Please add calendar integration."
            },"user-token")
        self.assertEqual(result,expected)
        self.assertEqual(call.call_args.args[0],"ep_product_feedback?select=id,feedback_type,rating,message,status,created_at")
        self.assertEqual(call.call_args.args[3],{
            "feedback_type":"feature","rating":5,
            "message":"Please add calendar integration."
        })

    def test_feedback_rejects_short_message_and_invalid_rating(self):
        with self.assertRaisesRegex(ValueError,"10–2,000"):
            server.create_product_feedback({"message":"Too short"},"user-token")
        with self.assertRaisesRegex(ValueError,"rating from 1 to 5"):
            server.create_product_feedback({"message":"A sufficiently long message","rating":6},"user-token")


if __name__ == "__main__":
    unittest.main()
