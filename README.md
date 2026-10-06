# EasyPilot Customer v4

This is the next revenue-focused layer after Product v3.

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
3. Run `supabase_schema.sql`.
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
