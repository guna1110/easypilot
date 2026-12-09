# EasyPilot product workflows

This guide describes the current EasyPilot v4 product paths documented in the repository. It is a workflow reference, not a claim that every optional integration is configured in every deployment.

## 1. AI document workflow

The Run Workflow screen lets a workspace user choose a workflow template (for example, **Invoice Intake**), provide a supported document or structured text, and start AI analysis.

```mermaid
flowchart TD
    A["Open AI Workflows"] --> B["Choose a template"]
    B --> C{"Choose input method"}
    C --> D["Upload PDF, DOCX, TXT, MD, CSV or JSON"]
    C --> E["Enter structured test text"]
    D --> F["Validate file type and size (up to 8 MB)"]
    E --> G["Run EasyPilot AI"]
    F -->|Valid| G
    F -->|Invalid| H["Correct the file and try again"]
    H --> C
    G --> I["Gemini analyzes the input"]
    I --> J["Review extracted information and proposed actions"]
    J --> K{"Ready to approve?"}
    K -->|No| L["Edit or correct the information"]
    L --> J
    K -->|Yes| M["Approve and create tasks"]
    M --> N["Track work in Tasks"]
    M --> O["Review saved Records and History"]
```

### What each stage means

1. **Choose a template.** Select a configured workflow such as Invoice Intake.
2. **Provide input.** Upload a supported file (PDF, DOCX, TXT, MD, CSV or JSON, maximum 8 MB) or enter structured text.
3. **Run AI analysis.** EasyPilot uses its Gemini document-analysis integration to process the input.
4. **Review the result.** A person checks the extracted information, corrects inaccurate fields and reviews suggested actions.
5. **Approve and create tasks.** Only after review should the output be approved for task creation.
6. **Track the work.** Use Tasks, Records and History to follow up and inspect previous runs.

**Human review is a required operating practice.** Do not treat generated values as verified facts or let unreviewed AI output trigger financial, legal, medical or other high-impact decisions.

## 2. Booking workflow

EasyPilot's booking module supports workspace-managed appointments, reservations, events, rentals and consultations. A business configures a service or resource, capacity and price before staff manage bookings.

```mermaid
flowchart TD
    A["Workspace staff configures business profile"] --> B["Create a service or resource"]
    B --> C["Set capacity and price"]
    C --> D{"How is the booking received?"}
    D --> E["Staff creates a booking in the workspace"]
    D --> F["Customer submits a public booking request link (when enabled)"]
    E --> G["Check availability and capacity"]
    F --> G
    G --> H{"Capacity available?"}
    H -->|No| I["Reject the conflicting / over-capacity request"]
    H -->|Yes| J["Save booking"]
    J --> K["Business reviews and confirms, completes or cancels"]
    K --> L["Booking dashboard and analytics"]
    J -. "Optional: payment provider configured" .-> M["Payment provider checkout"]
    M --> N["Verify signed provider webhook"]
    N --> O["Update payment state"]
    J -. "Optional: SMTP configured" .-> P["Send booking email"]
```

Public booking links are optional and must be enabled for a service. Public customer requests begin as **Pending** and require business action. Payments are optional; when configured, payment state is updated through verified server-side provider events, not merely from a browser redirect. Email delivery requires SMTP configuration.

## 3. Customer support workflow

The Help & Support area includes product FAQs and authenticated support tickets. Customers can submit a ticket, check its status and read a response. Ticket access is isolated using Supabase row-level security.

```mermaid
flowchart TD
    A["Customer opens Help & Support"] --> B["Read product FAQs"]
    B --> C{"Need more help?"}
    C -->|No| D["Return to workspace"]
    C -->|Yes| E["Sign in and submit a support ticket"]
    E --> F["Ticket is stored with user-scoped access"]
    F --> G["Support team reviews through trusted staff-side tooling"]
    G --> H["Support team adds a reply or status update"]
    H --> I["Customer checks ticket status and reply"]
```

## 4. Workspace data and configuration

- **Cloud workspace:** Supabase authentication and database persistence are available when the project is configured. Row-level security controls access to workspace data.
- **Local fallback:** the app can use local SQLite when Supabase is not configured.
- **AI provider:** Gemini analysis requires a valid server-side Gemini API key.
- **Email:** SMTP settings are required before booking or support-related email delivery can be relied on.
- **Payments:** Razorpay or Stripe configuration is optional and uses server-side secrets and verified webhooks. Never expose provider secrets or Supabase service-role credentials in browser code, public files or GitHub.

## 5. Current scope and limitations

- This is an MVP and controlled-pilot product, not a fully audited multi-tenant SaaS.
- Calendar sync, SMS/WhatsApp reminders, automated recurring availability, tax invoices and refund handling are not represented as completed features.
- Public-facing workflows require rate limits, bot protection, privacy/retention review, backups, monitoring and an independent security review before scaling.
- Use synthetic or test data until the relevant security and privacy controls have been validated.
