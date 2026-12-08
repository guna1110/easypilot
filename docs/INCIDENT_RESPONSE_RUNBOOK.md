# EasyPilot incident response and recovery runbook

## Scope and ownership

Use this runbook for suspected account compromise, cross-workspace data exposure, unexpected booking changes, AI workflow errors, service outage, database loss, payment-webhook exceptions or leaked credentials.

Before any real customer pilot, the business owner must fill in and approve:

- Incident commander: name and direct contact.
- Technical operator: name and direct contact.
- Customer communications owner: name and direct contact.
- Privacy/legal escalation contact: name and direct contact.
- Supabase project and support URL.
- Render service and dashboard URL.
- External monitoring/alert destination.
- Backup retention period, last verified backup and restore-test date.
- Recovery Point Objective (RPO) and Recovery Time Objective (RTO), based on the actual Supabase plan and a completed restore exercise.

Do not advertise an RPO, RTO or uptime SLA before these values are agreed and tested.

## Severity guide

- **P0 — Critical:** suspected cross-tenant exposure, leaked Supabase/Gemini/payment credentials, unauthorized administrative access, or destructive data loss.
- **P1 — High:** public booking or sign-in unavailable, bookings materially corrupted, payment state inconsistent, or broad email delivery failure.
- **P2 — Moderate:** isolated customer workflow failure, support inbox issue, or non-critical feature outage.
- **P3 — Low:** UI defect or documentation issue without data/security impact.

## First response

1. Record the UTC discovery time, reporter, affected service, symptoms and evidence. Use the incident log template below.
2. Assign an incident commander and technical operator. Preserve evidence before changing or deleting records.
3. If compromise is suspected, restrict the affected endpoint/service or disable public booking while investigating.
4. Rotate the affected credential at its provider (Supabase, Gemini, SMTP, Razorpay/Stripe); update Render server-only variables and redeploy. Never paste credentials into issue comments, logs or chat.
5. Review Render application/deploy logs and Supabase Auth/database logs. Avoid copying customer message bodies, booking tokens, API keys or unnecessary personal data into the incident record.
6. Determine what data, tenant(s), systems and time window may be affected. Preserve relevant log/export snapshots in an access-controlled location.

## Containment and recovery

- **Cross-tenant access:** disable affected member access, revoke compromised sessions/invitations, preserve audit entries, apply a corrected RLS migration in staging first, and run the cross-tenant SQL tests before restoring access.
- **Credential leakage:** rotate the provider credential, revoke the old key/session, check Git history and Render environment history, review suspicious API/Auth activity, and verify the new secret is server-side only.
- **Booking corruption:** stop new public booking submissions if capacity or status correctness is uncertain. Export affected booking rows, compare provider/email evidence, then restore consistent booking state through an approved operator action. Do not edit records to hide an incident.
- **Database loss:** use the provider's documented backup/PITR process only after confirming the selected project's plan and backup point. Restore to a separate non-production project first, validate schema migrations and sample records, then approve production cutover. This runbook does not claim a restore drill has been completed.
- **AI output issue:** disable the affected workflow/template, preserve synthetic examples and error details, review human approvals, and notify affected operators. Do not use AI output as an autonomous legal, medical, financial or safety decision.

## Customer and privacy communications

The incident commander and the affected business decide notification obligations with qualified legal/privacy advice. Determine affected people, data categories, likely consequences, containment, support route and required authority notices. Do not promise that data was deleted from backups or third-party processors until verified.

Use factual, time-stamped updates. Do not speculate about cause or scope before evidence supports it.

## Closure criteria

- Root cause and affected scope documented.
- Credentials rotated where necessary.
- Cross-tenant or booking integrity tests rerun.
- Recovery and customer communications recorded.
- Follow-up actions assigned to named owners with due dates.
- Runbook and security checklist updated.
- A retrospective completed for P0/P1 incidents.

## Incident log template

| Field | Entry |
|---|---|
| Incident ID | |
| Severity | |
| Discovered at (UTC) | |
| Reported by | |
| Incident commander | |
| Affected service / tenant(s) | |
| Suspected data categories | |
| First containment action | |
| Credential rotations | |
| Evidence location | |
| Customer/authority notification decision | |
| Recovery time (UTC) | |
| Root cause | |
| Follow-up owner and due date | |

## Operational limits

- The current Render web service uses the Free plan and a single application instance. Do not assume multi-instance HA or a guaranteed uptime SLA.
- Shared Postgres throttling requires the workspace security migration on the production database and a working server-only Supabase key.
- Turnstile requires production keys in Render.
- Privacy requests are recorded, but full deletion and backup/vendor expiry are manual until separately automated.
- Supabase backup availability and recovery options depend on the project plan and must be checked in that project's dashboard.
