# EasyPilot: deploy to Render

## 1. Create GitHub repository
Create a repository named `easypilot` and upload the contents of this folder to the repository root.
Do NOT upload `gemini_key.txt`, `supabase_url.txt`, `supabase_publishable_key.txt`, `.env`, or any `*.db` file.

## 2. Create Render Web Service
Render Dashboard -> New -> Web Service -> select the GitHub `easypilot` repository.
Build command: `pip install -r requirements.txt`
Start command: `python server.py`
Health check path: `/api/health`

## 3. Add environment variables in Render
GEMINI_API_KEY = your Gemini API key
GEMINI_MODEL = gemini-3.5-flash-lite
SUPABASE_URL = your Supabase Project URL
SUPABASE_PUBLISHABLE_KEY = your Supabase publishable key
PORT = 10000 (Render normally provides PORT; leaving this unset is also fine)

## 4. Supabase URL configuration after Render gives you the public URL
Supabase Dashboard -> Authentication -> URL Configuration.
Set Site URL to your final Render URL, for example `https://easypilot.onrender.com`.
Add the same URL to Redirect URLs when using email confirmation / OAuth.

## 5. First public test
Open the Render URL -> Workspace -> Create account -> Run Workflow -> Invoice Intake.
Use a non-sensitive demo document.

## Security
Use only Supabase publishable key in client configuration. Keep Gemini and any secret/service-role keys server-side. Do not upload secret files to GitHub.
