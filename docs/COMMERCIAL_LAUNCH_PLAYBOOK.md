# EasyPilot commercial launch playbook

**Status:** internal working plan for a controlled paid pilot. This is not a promise that the product is production-certified.

## 1. Sell a measurable outcome, not a feature list

EasyPilot currently combines document-to-workflow automation (Gemini, human approval, tasks) with business appointment/reservation booking. Do not launch as an all-purpose AI platform yet. Pick one initial customer segment and one repetitive workflow, then prove the result.

Suggested first segment:
- Appointment-led small businesses that need enquiries, booking capture and admin follow-up.
- A second segment can be clinics, but keep the initial workflow strictly administrative (appointment request and confirmation). Do not collect symptoms, diagnoses, prescriptions, medical reports or other health details in this booking MVP.

Positioning to test:
> EasyPilot helps small service businesses capture requests, manage bookings and turn repetitive admin work into reviewable workflows.

Avoid claims such as “fully autonomous”, “never misses a booking”, “medical AI”, “compliant”, “zero errors” or guaranteed cost savings until evidence exists.

## 2. First 30 days: design-partner pilot

### Week 1 — Customer discovery
- Interview 10 business owners/admin staff in one segment.
- Ask how enquiries arrive, who replies, how they check availability, what causes missed bookings, how cancellations are handled, and what software they already use.
- Record the current baseline: enquiries/week, average response time, booking conversion, no-show/cancellation rate, minutes of admin per booking, and errors.
- Do not ask for production customer or patient data during discovery.

### Week 2 — Configure two controlled demos
- Use one demo business profile and one demo service.
- Publish a test booking link and make test bookings from a separate browser/device.
- Verify over-capacity rejection, cancellation, payment status, customer email delivery and support escalation.
- Configure only test payment credentials first.
- Prepare a written scope, exclusions, data-flow map and customer acceptance checklist.

### Week 3 — Run a supervised pilot
- Start with one or two design partners.
- Keep a staff member reviewing all AI outputs and booking exceptions.
- Use test or synthetic data until security, privacy, retention, backups and operational controls have been reviewed.
- Log incidents and customer feedback. Do not silently edit or delete booking records to hide mistakes.

### Week 4 — Decide whether to continue
Review the measured baseline against the pilot:
- Time from enquiry to first response.
- Booking completion rate.
- Double-booking attempts rejected.
- Cancellation and reschedule handling time.
- Admin minutes saved.
- AI extraction correction rate and human-review rate.
- Email/payment reconciliation exceptions.
- Support requests per active business.

Continue only where the customer can point to a measurable benefit and is willing to pay for it.

## 3. Commercial packaging to test

Do not hard-code or advertise prices until discovery and service-cost calculation are complete. Test three offers with prospects:

| Offer | What is included | Pricing approach to test |
|---|---|---|
| Setup pilot | One service, one booking workflow, business profile, staff training | One-time setup fee |
| Managed booking | Booking link, booking dashboard, email/payment configuration, monthly support | Monthly subscription |
| AI operations add-on | One approved document/workflow automation with human review | Setup fee plus monthly usage/support |

Calculate the minimum sustainable price before quoting:
1. Hosting and database costs per account.
2. Gemini usage and file processing costs.
3. Payment provider and email costs.
4. Setup, support and incident-handling hours.
5. Taxes, accounting and compliance costs.
6. A margin for maintenance and product development.

Offer a fixed pilot scope and fixed review date. Avoid unlimited custom integrations in the first contract.

## 4. Sales process

### Qualification
Ask:
- How many enquiries/bookings do you process each week?
- Which step is most repetitive or error-prone?
- What happens when two people request the same slot?
- Who is allowed to confirm or cancel?
- Which data is collected, and is any of it health, financial or otherwise sensitive?
- What systems must EasyPilot integrate with?
- Who signs off on data handling and payments?

### Demo sequence
1. Show the business profile and service setup.
2. Open a public customer booking page.
3. Make a test booking.
4. Attempt a conflicting booking and show the capacity rejection.
5. Confirm/cancel a booking from the business dashboard.
6. Show the privacy notice acknowledgement and audit version.
7. Demonstrate a Gemini workflow with human approval, using synthetic documents.
8. Show the exception and support process rather than hiding failures.

### Short outreach message
> Hi [Name], I’m testing EasyPilot, a tool that helps [business type] handle booking requests and repetitive admin work. I’m looking for a small number of businesses to review one real workflow with test data. Would you be open to a 15-minute discussion about how you currently handle enquiries and bookings?

## 5. India payment-provider decision

- Razorpay Payment Links are documented for India and take amounts in currency subunits (for INR, paise). The current EasyPilot Razorpay adapter is limited to INR and uses server-side credentials plus signed webhooks.
- Stripe says new Stripe accounts in India are invite-only, with a focus on selected businesses and international expansion. Do not assume a new Indian business can activate Stripe immediately.
- Before enabling live payments, complete provider KYC, business verification, settlement checks, refund/cancellation policy review and end-to-end test-mode transactions.
- Never mark a booking paid from the browser redirect alone. Only a verified provider webhook or a trusted server-side payment-status lookup can change payment status.
- Reconcile delayed payments, duplicate webhooks, payments received after cancellation, partial payments and refunds manually until a full ledger/reconciliation workflow is implemented.

Sources:
- Stripe India account availability: https://support.stripe.com/questions/stripe-accounts-are-invite-only-in-india
- Razorpay Payment Links API: https://razorpay.com/docs/api/payment-links/
- Razorpay webhook validation and duplicate-event handling: https://razorpay.com/docs/webhooks/validate-test/

## 6. India privacy and operational readiness

The Digital Personal Data Protection Rules, 2025 and commencement notification use staged dates. The Gazette specifies a one-year commencement for Rule 4 and an eighteen-month commencement for Rules 3, 5–16, 22 and 23 from publication on 13 November 2025. The later eighteen-month date is 13 May 2027. Verify the current Gazette and obtain legal advice before deciding which obligations apply to the business, product and processing role.

EasyPilot should prepare now:
- Identify the legal business/controller responsible for each booking page.
- Publish a business-specific privacy notice and cancellation/terms page.
- Collect only data needed to fulfil the booking.
- Separate marketing consent from booking processing; do not reuse booking contact details for marketing without a separate valid basis.
- Document vendors: hosting, database, AI provider, email sender and payment gateway.
- Define retention and deletion processes.
- Provide a support/grievance contact and an incident-response owner.
- Review any cross-border processing and sensitive-data use with counsel.

Official source:
- Gazette of India, Digital Personal Data Protection Rules, 2025 (G.S.R. 846(E), 13 November 2025): https://egazette.gov.in/WriteReadData/2025/267650.pdf
- Commencement notification G.S.R. 843(E): https://egazette.gov.in/WriteReadData/2025/267647.pdf

## 7. Current exclusions — do not sell these as available

- Recurring availability calendars, staff rosters and multi-location resource scheduling.
- Calendar sync with Google or Microsoft.
- Customer self-cancellation/rescheduling links.
- Refund automation, settlement reconciliation and tax invoices.
- SMS/WhatsApp reminders.
- Multi-user business roles, staff permissions and audit trails for every administrative action.
- CAPTCHA and distributed rate limiting/WAF.
- Formal security audit, penetration test, uptime SLA or compliance certification.
- Fully managed data export/deletion workflows across all vendors.

Keep these exclusions visible in pilot agreements and proposals.
