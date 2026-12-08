# EasyPilot guided onboarding

Use this checklist when setting up a new workspace or preparing a first customer pilot.

1. **Connect the cloud workspace.** Confirm the Supabase Project URL and publishable key are configured on the server, then open Workspace and verify cloud mode.
2. **Sign in.** Create or sign in to the intended Supabase Auth account. Keep service-role/secret keys server-side only.
3. **Run a workflow.** Open Invoice Intake, load the built-in sample, run the AI analysis, review extracted fields and risk flags, then approve only after checking the output.
4. **Set up bookings if needed.** Create a service/resource, set duration, capacity and price, then complete the business profile and privacy notice before enabling a public booking link.
5. **Review customer support.** Confirm the Help & Support form is visible to signed-in customers. Staff inbox access is separately controlled by the verified email allowlist and the server-only Supabase secret key.

## Checklist behavior

- The dashboard displays a guided checklist with direct links to the relevant workspace areas.
- Cloud connection, sign-in and an approved workflow are detected automatically.
- Booking and support review steps can be checked off manually.
- Manual checklist progress is stored only in the current browser. It is not business data and is not synced between devices or accounts.

## Pilot safety

Use test records until tenant isolation, access controls, retention, backup/restore and incident-response checks are complete. Do not upload confidential customer files or enable live payment collection as part of onboarding. Payments remain the final release stage.
