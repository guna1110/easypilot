# EasyPilot Staff Support Guide

## Enable staff access

1. In Render, add `SUPPORT_ADMIN_EMAILS` with comma-separated, verified Supabase account email addresses.
2. Add `SUPABASE_SECRET_KEY` (preferred) or the legacy `SUPABASE_SERVICE_ROLE_KEY` as a server-side secret.
3. Save the environment variables and wait for the Render deploy to finish.
4. Sign in to EasyPilot with one of the exact email addresses in the allowlist. The Staff Inbox navigation item appears only after the server validates the account.

Do not put server credentials in GitHub, browser JavaScript, support tickets, or customer-visible settings. Do not share the secret key with support agents; they only need their own Supabase sign-in.

## Work a ticket

- Search by subject, message text, category, or customer account ID.
- Filter by open, in progress, waiting for customer, resolved, or closed.
- Open a ticket to read the customer's message and account ID.
- Write a reply and select the next status, then choose **Send reply & update ticket**.
- The customer sees the reply and latest status in Help & Support after refreshing their ticket history.
- When SMTP is configured, EasyPilot also attempts an email notification to the ticket owner's verified Supabase Auth email. A failed/missing SMTP delivery does not discard the saved reply; ticket history remains authoritative.

A status-only update is supported. An empty reply is never saved as a customer response.

## Access and privacy

- The server checks the bearer session with Supabase Auth and compares the verified email with `SUPPORT_ADMIN_EMAILS` on every staff request.
- Staff database reads and writes use a server-only Supabase secret/service-role credential.
- Customers continue to read only tickets whose `user_id` matches their authenticated account through row-level security.
- Signing out clears the staff inbox from the current browser view. Server-side authorization remains mandatory regardless of what the browser displays.

## Operational notes

The inbox currently loads the latest 200 tickets. Search and status filtering are applied to that loaded set. Replies are stored on the ticket record; automated email notifications are not part of this release. Payments remain intentionally deferred.
