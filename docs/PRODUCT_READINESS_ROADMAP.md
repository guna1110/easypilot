# EasyPilot Product Readiness Roadmap

## Current delivery order (payments last)

1. Customer support centre — FAQs, authenticated support tickets, private ticket history, staff reply/status fields.
2. Onboarding and activation — guided first-run checklist, sample workflow, workspace setup validation.
3. Reliability and operations — health checks, structured diagnostics, backup/restore test, error monitoring and incident runbooks.
4. Security and customer trust — tenant isolation verification, role-based access, CAPTCHA/distributed abuse controls, audit trail, export/deletion and retention controls.
5. Customer success — usage reporting, service status page, feedback collection, help documentation and support response targets.
6. Commercial launch — pricing/plan limits, payment ledger and reconciliation, refunds, tax/invoice workflow, then Razorpay/Stripe integration and live-mode verification.

## Customer support V1

- Signed-in users can submit support tickets and see only their own tickets.
- Ticket categories: account, billing, workflow, booking, bug, feature and general.
- Priorities: normal and high.
- Staff reply and status fields are reserved for trusted service-role support tooling; no public ticket mutation endpoint is exposed.
- FAQ content is informational and should be kept aligned with actual product behavior.

## Deployment notes

- Apply support_schema_v1.sql in Supabase after booking_schema_v4.sql.
- Deploy the branch only after CI passes and the pull request is reviewed.
- Payments remain disabled until the separate payment release checklist is completed.


CI validation includes a PostgreSQL smoke test confirming that authenticated customers cannot read another customer's support tickets.
