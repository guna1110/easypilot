# EasyPilot Customer v4

This is the next revenue-focused layer after Product v3.

## Visual product sample

![EasyPilot conceptual product preview](docs/assets/easypilot-showcase.svg)

The graphic above is an illustrative workflow mockup, not a screenshot of a live customer account. It communicates the human-reviewed flow: document intake → AI analysis → review/edit suggestions → approve and create tasks. AI output should be checked by a person before operational use.


### Workflow diagram

The main workflow below is rendered directly by GitHub (rather than relying on the SVG preview):

```mermaid
flowchart TD
    A["Choose workflow template"] --> B{"Provide input"}
    B --> C["Upload PDF, DOCX, TXT, MD, CSV or JSON (max 8 MB)"]
    B --> D["Enter structured text"]
    C --> E["Run EasyPilot AI"]
    D --> E
    E --> F["Gemini analyzes input"]
    F --> G["Review extracted information"]
    G --> H{"Approve?"}
    H -->|No| I["Edit or correct suggestions"]
    I --> G
    H -->|Yes| J["Approve and create tasks"]
    J --> K["Track in Tasks"]
    J --> L["Review Records and History"]
```

For the expanded booking, support-ticket and workspace-persistence diagrams, see [the complete workflow guide](docs/EASYPILOT_WORKFLOWS.md).

## What it adds
- Customer workspace UI
- Optional Supabase email/password auth
- Cloud-ready run/task persistence using the signed-in user's token + RLS
- Local SQLite fallback when Supabase is not configured
- Real Gemini document analysis from the existing working engine
- Workflow templates and a cleaner prospect-demo experience

## Local run
1. Put the Gemini key in `gemini_key.txt`.
2. Optional cloud setup: put your Supabase project URL in `supabase_url.txt` and your Supabase publishable key in `supabase_publishable_key.txt`.
3. In this folder run:
   `py -m pip install -r requirements.txt`
4. Start:
   `py server.py`
5. Open:
   `http://localhost:3000`

## Supabase setup
1. Create a Supabase project.
2. Open SQL Editor.
3. Run the SQL files in order: `supabase_schema.sql`, `booking_schema.sql`, `booking_schema_v2.sql`, `booking_schema_v3.sql`, `booking_schema_v4.sql`, `support_schema_v1.sql`, `workspace_security_v1.sql`, `booking_schema_v5.sql`, `booking_rpc_server_only_v1.sql`, `product_feedback_v1.sql`, and `rpc_privilege_hardening_v1.sql`.
4. In Authentication, enable Email/password. On hosted projects, email confirmation is enabled by default; during local testing you may disable confirmation if you want immediate sign-in.
5. Copy the Project URL to `supabase_url.txt`.
6. Copy the Publishable key to `supabase_publishable_key.txt`.
7. Restart `py server.py`.
8. In EasyPilot, open Workspace -> Sign in / Create workspace.

Do NOT put a Supabase service-role key in the browser or in `supabase_publishable_key.txt`.

## First customer demo workflow
Invoice Intake -> demo_invoice.docx -> Run EasyPilot AI -> review -> Approve & Create Tasks -> Tasks -> History.

## Important production note
This is still an MVP. Do not use real confidential client documents until storage, access controls, retention, audit logging, backups, and deployment security are separately validated.


## Universal Booking Engine (V1)
The booking module supports workspace-managed appointments, reservations, events, rentals and consultations.
1. Run `booking_schema.sql` in Supabase SQL Editor after the original schema (or run the updated full `supabase_schema.sql` on a new project).
2. Sign in to EasyPilot, then open **Bookings**.
3. Add each bookable service/resource (for example, Consultation, Room 101, Table A or Rental Car 2). Set its capacity and price.
4. Create bookings with customer details, quantity and start/end times. Supabase checks overlapping bookings atomically against the resource capacity.
5. Confirm, complete or cancel bookings from the workspace.

V1 is a staff-managed booking system. The V2 migration adds public customer booking links, optional SMTP email, optional Stripe Checkout, payment webhooks and workspace booking analytics.

## Booking V2 setup
1. Run `booking_schema_v2.sql` after `booking_schema.sql` in Supabase SQL Editor.
2. Sign in to EasyPilot and open **Bookings**.
3. Enable a public booking page for a service, then copy its shareable link.
4. Customers can submit a booking request without a workspace account. Public requests start as **Pending**. The business confirms them from the workspace.
5. Optional email: set `SMTP_HOST`, `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD`, and `EMAIL_FROM`.
6. Optional Stripe: set `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, `SUPABASE_SECRET_KEY` (recommended; a legacy `SUPABASE_SERVICE_ROLE_KEY` is also accepted), and `PUBLIC_APP_URL`. Register `/api/stripe/webhook` as the Stripe webhook endpoint and subscribe to `checkout.session.completed`, `checkout.session.async_payment_succeeded`, `checkout.session.expired`, and `checkout.session.async_payment_failed`.
7. The service-role key is server-only. Never put it in a browser, text file served by the app, or GitHub.

Paid public bookings stay pending/unpaid until the signed Stripe webhook verifies payment. Without Stripe configuration, paid bookings are still accepted as pending for manual/offline payment and business confirmation. Without SMTP configuration, no email is sent. Calendar sync, SMS/WhatsApp reminders, CAPTCHA/advanced anti-abuse, refunds, tax invoicing and automated recurring availability are future work.

Use test customer data until the production privacy, data-retention, access, backups, rate-limiting and deployment checks are completed.


## Deployment checklist
- GitHub contains the application source and GitHub Actions CI checks. Never commit local credential files.
- For Render, create a Web Service from this repository and deploy the `main` branch after merging the release PR. The included `render.yaml` describes the service.
- Set `GEMINI_API_KEY`, `SUPABASE_URL`, and `SUPABASE_PUBLISHABLE_KEY` in Render.
- Set `PUBLIC_APP_URL` to the final HTTPS application URL.
- For paid bookings/webhooks, set Stripe test keys first and `SUPABASE_SECRET_KEY` (server-only) as a Render environment secret; register the Stripe endpoint at `/api/stripe/webhook`.
- For email, set SMTP credentials and sender identity in Render. Send a test booking after deployment.
- Run the three SQL migrations in order on the production Supabase project before accepting bookings.
- Use Stripe test mode and test customers before switching to live payments.

The public customer booking page is shared as `https://your-app/?book=<service-public-token>`. Only services with public booking enabled can be opened. Public submissions are pending until paid verification (when Stripe is configured) and/or the business confirms them.

## V2 integration availability
Public booking, email and Stripe are optional. The app shows whether email and Stripe are configured. Without SMTP, email isn't sent. Without Stripe and a server-side Supabase secret/service-role key, paid public bookings remain pending for manual payment; no automatic online charge occurs. Booking analytics reports paid revenue separately by currency, so different currencies are not added together.

Production caveats: this release is an MVP, not a fully audited multi-tenant booking SaaS. Before a public launch with real customer traffic, configure CAPTCHA/bot protection and rate limits, review privacy notices and retention, enable backups, set custom domain/HTTPS, verify email deliverability, and perform an independent security review. It does not implement refunds, tax invoices, calendar sync, SMS/WhatsApp notifications, recurring availability calendars or customer self-cancellation.


## Commercial pilot readiness (V3)
1. Run `booking_schema_v3.sql` after V2 in Supabase SQL Editor.
2. In **Bookings → Business profile**, enter the real business name, support contact, website, HTTPS privacy notice URL, HTTPS terms/cancellation URL, and a privacy-notice version such as `v1`.
3. A public booking page cannot be enabled until a business name and privacy notice URL are saved. Customers must tick the privacy acknowledgement; the selected privacy-notice version and timestamp are stored with the booking.
4. Configure payment provider:
   - **India pilot:** Razorpay is supported through Payment Links. Set `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET`, `RAZORPAY_WEBHOOK_SECRET`, and `SUPABASE_SECRET_KEY` on the server. Set `PAYMENT_PROVIDER=razorpay` or leave it as `auto`.
   - **Stripe:** retain the existing integration by setting `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, and the server-only Supabase secret. Stripe India is invite-only for new accounts; use only if your business has an activated account.
   - **Manual:** set `PAYMENT_PROVIDER=manual`; paid bookings remain pending for offline payment and business confirmation.
5. Razorpay webhook URL: `https://YOUR_DOMAIN/api/razorpay/webhook`. Set the same webhook secret in Render and Razorpay Dashboard. Subscribe to `payment_link.paid`, `payment_link.expired`, and `payment_link.cancelled`.
6. Stripe webhook URL remains `https://YOUR_DOMAIN/api/stripe/webhook`.
7. Configure SMTP with `SMTP_HOST`, `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD`, and `EMAIL_FROM` to enable booking emails.

### V3 protections
- Same-process request throttling for public booking lookups, public booking submissions and AI analysis; request-size limits; baseline security headers; query strings are excluded from access logs.
- Signed Stripe and Razorpay webhook verification plus a database-backed webhook inbox that suppresses duplicate deliveries and permits retries after failures.
- Payments received after a booking was cancelled are flagged for manual reconciliation rather than reopening the slot automatically.

Important: the built-in rate limiter is per application process and is not a substitute for a distributed limiter/WAF when horizontally scaling. Public routes still need CAPTCHA/bot defence before large-scale traffic.

### Commercial launch templates and controls
See `docs/COMMERCIAL_LAUNCH_PLAYBOOK.md`, `docs/PRIVACY_NOTICE_TEMPLATE.md`, `docs/TERMS_TEMPLATE.md`, and `docs/SECURITY_RELEASE_CHECKLIST.md`. These are working templates, not legal advice or a certification. Replace every placeholder and obtain professional review before customer launch.


## V4 payment reliability
Run `booking_schema_v4.sql` after V3. Payment webhooks verify the provider signature, then perform event de-duplication and booking/payment state transition in one PostgreSQL transaction. Customer payment emails are written to a durable outbox and delivered by a background worker with retry/backoff. Monitor failed notifications and reconcile manually if the email service remains unavailable.


## Customer Support V1

The Help & Support area provides product FAQs and authenticated support tickets. Customers can submit a request, review its status, and read a reply when the support team adds one. Ticket reads are isolated with Supabase row-level security; support staff changes must be made through trusted service-role tooling, not a public browser endpoint.

Apply `support_schema_v1.sql` after `booking_schema_v4.sql` before using the support ticket feature. Payments remain scheduled for the final commercial-readiness stage.

## Staff support inbox configuration

The staff inbox is hidden from ordinary customer accounts. To authorize support agents, set these server-side Render environment variables:

- `SUPPORT_ADMIN_EMAILS`: comma-separated list of exact, verified Supabase account email addresses allowed to use the staff inbox.
- `SUPABASE_SECRET_KEY`: a Supabase secret key for server-side database access, or use the legacy `SUPABASE_SERVICE_ROLE_KEY` variable.

Never put either value in frontend code, a public repository file, or a customer-facing setup form. The server validates the signed-in user's identity against Supabase Auth and the email allowlist before every staff operation. The staff inbox reads and updates tickets with the server credential; customers continue to read only their own tickets under row-level security.

After setting the variables in Render, redeploy the service. Use the authorized Supabase account to sign in; the **Staff Inbox** navigation item appears only when the server confirms access. If the staff credential or allowlist is missing, staff operations remain unavailable and customer ticket access is unaffected.
