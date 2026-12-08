import base64
import json
import hashlib
import hmac
import math
import os
import re
import secrets
import smtplib
import sqlite3
import threading
import time
import uuid
from datetime import datetime, timezone
from email.message import EmailMessage
from urllib.parse import parse_qs, urlencode, urlsplit
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from urllib.request import Request, urlopen
from urllib.error import HTTPError, URLError

HOST = os.environ.get('HOST', '0.0.0.0')
PORT = int(os.environ.get('PORT', '3000'))
MODEL = os.environ.get('GEMINI_MODEL', 'gemini-3.5-flash-lite')
ROOT = os.path.dirname(os.path.abspath(__file__))
KEY_FILE = os.path.join(ROOT, 'gemini_key.txt')
SUPA_URL_FILE = os.path.join(ROOT, 'supabase_url.txt')
SUPA_KEY_FILE = os.path.join(ROOT, 'supabase_publishable_key.txt')
MAX_FILE_BYTES = 8 * 1024 * 1024
DB_FILE = os.path.join(ROOT, 'easypilot.db')

TEMPLATES = [
    {'id':'invoice_intake','name':'Invoice Intake','description':'Extract invoice fields, flag missing/uncertain values, and create finance review tasks.','fields':['Invoice number','Invoice date','Vendor','Total amount','Due date'],'vertical':'Finance'},
    {'id':'customer_request','name':'Customer Request','description':'Turn an incoming customer request into a structured case and actionable task list.','fields':['Customer','Request','Problem','Desired outcome'],'vertical':'Operations'},
    {'id':'contract_intake','name':'Contract Intake','description':'Summarize a contract, extract key dates/parties, and route items requiring human review.','fields':['Parties','Effective date','Renewal date','Key obligations'],'vertical':'Legal'},
    {'id':'candidate_intake','name':'Candidate Intake','description':'Extract candidate information from a CV and create recruiting follow-up tasks.','fields':['Candidate name','Role','Experience','Skills','Location'],'vertical':'HR'}
]

def read_secret(path):
    env_map = {KEY_FILE: 'GEMINI_API_KEY', SUPA_URL_FILE: 'SUPABASE_URL', SUPA_KEY_FILE: 'SUPABASE_PUBLISHABLE_KEY'}
    env = os.environ.get(env_map.get(path, ''), '').strip()
    if env:
        return env
    try:
        with open(path, 'r', encoding='utf-8') as f:
            v = f.read().strip()
            return '' if v.startswith('PASTE_') else v
    except FileNotFoundError:
        return ''

API_KEY = read_secret(KEY_FILE)
SUPABASE_URL = read_secret(SUPA_URL_FILE).rstrip('/')
SUPABASE_KEY = read_secret(SUPA_KEY_FILE)
SUPABASE_SERVER_KEY = (os.environ.get('SUPABASE_SECRET_KEY', '') or os.environ.get('SUPABASE_SERVICE_ROLE_KEY', '')).strip()
PUBLIC_APP_URL = os.environ.get('PUBLIC_APP_URL', '').strip().rstrip('/')
SMTP_HOST = os.environ.get('SMTP_HOST', '').strip()
SMTP_PORT = int(os.environ.get('SMTP_PORT', '587'))
SMTP_USERNAME = os.environ.get('SMTP_USERNAME', '').strip()
SMTP_PASSWORD = os.environ.get('SMTP_PASSWORD', '').strip()
EMAIL_FROM = os.environ.get('EMAIL_FROM', SMTP_USERNAME).strip()
SMTP_USE_TLS = os.environ.get('SMTP_USE_TLS', 'true').lower() not in {'0','false','no'}
EMAIL_CONFIGURED = bool(SMTP_HOST and EMAIL_FROM and SMTP_USERNAME and SMTP_PASSWORD)
STRIPE_SECRET_KEY = os.environ.get('STRIPE_SECRET_KEY', '').strip()
STRIPE_WEBHOOK_SECRET = os.environ.get('STRIPE_WEBHOOK_SECRET', '').strip()
STRIPE_CONFIGURED = bool(STRIPE_SECRET_KEY and STRIPE_WEBHOOK_SECRET and SUPABASE_SERVER_KEY)
RAZORPAY_KEY_ID = os.environ.get('RAZORPAY_KEY_ID', '').strip()
RAZORPAY_KEY_SECRET = os.environ.get('RAZORPAY_KEY_SECRET', '').strip()
RAZORPAY_WEBHOOK_SECRET = os.environ.get('RAZORPAY_WEBHOOK_SECRET', '').strip()
TURNSTILE_SECRET_KEY = os.environ.get('TURNSTILE_SECRET_KEY', '').strip()
TURNSTILE_SITE_KEY = os.environ.get('TURNSTILE_SITE_KEY', '').strip()
TURNSTILE_REQUIRED = os.environ.get('TURNSTILE_REQUIRED', 'false').lower() in {'1','true','yes'}
RAZORPAY_CONFIGURED = bool(RAZORPAY_KEY_ID and RAZORPAY_KEY_SECRET and RAZORPAY_WEBHOOK_SECRET and SUPABASE_SERVER_KEY)
PAYMENT_PROVIDER = os.environ.get('PAYMENT_PROVIDER', 'auto').strip().lower()
MAX_REQUEST_BODY_BYTES = 12 * 1024 * 1024
RATE_LIMIT_WINDOW_SECONDS = int(os.environ.get('RATE_LIMIT_WINDOW_SECONDS', '600'))
RATE_LIMIT_PUBLIC_BOOKINGS = int(os.environ.get('RATE_LIMIT_PUBLIC_BOOKINGS', '8'))
RATE_LIMIT_ANALYSIS = int(os.environ.get('RATE_LIMIT_ANALYSIS', '10'))
RATE_LIMIT_PUBLIC_LOOKUPS = int(os.environ.get('RATE_LIMIT_PUBLIC_LOOKUPS', '60'))
_RATE_LOCK = threading.Lock()
_RATE_HITS = {}


def db_conn():
    conn = sqlite3.connect(DB_FILE)
    conn.row_factory = sqlite3.Row
    return conn


def init_db():
    conn = db_conn()
    conn.executescript('''
    CREATE TABLE IF NOT EXISTS runs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at TEXT NOT NULL,
        filename TEXT NOT NULL,
        category TEXT,
        customer TEXT,
        confidence REAL,
        status TEXT NOT NULL,
        summary TEXT,
        result_json TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS tasks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        run_id INTEGER NOT NULL,
        task TEXT NOT NULL,
        priority TEXT,
        owner TEXT,
        done INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        FOREIGN KEY(run_id) REFERENCES runs(id) ON DELETE CASCADE
    );
    ''')
    conn.commit(); conn.close()

init_db()

def row_dict(r): return dict(r) if r else None

def local_runs():
    conn = db_conn(); rows = conn.execute('SELECT id, created_at AS time, filename AS file, category, customer, confidence, status, summary FROM runs ORDER BY id DESC LIMIT 100').fetchall(); conn.close(); return [row_dict(r) for r in rows]

def local_tasks():
    conn = db_conn(); rows = conn.execute('SELECT id, run_id, task, priority, owner, done, created_at FROM tasks ORDER BY id DESC LIMIT 200').fetchall(); conn.close(); return [row_dict(r) for r in rows]

def local_approve(result, filename):
    now = datetime.utcnow().isoformat()+'Z'; conn = db_conn()
    cur = conn.execute('INSERT INTO runs(created_at,filename,category,customer,confidence,status,summary,result_json) VALUES(?,?,?,?,?,?,?,?)', (now,filename,result.get('category',''),result.get('customer',''),float(result.get('overall_confidence',0) or 0),'Approved',result.get('summary',''),json.dumps(result,ensure_ascii=False)))
    run_id = cur.lastrowid
    for t in result.get('tasks',[]):
        conn.execute('INSERT INTO tasks(run_id,task,priority,owner,done,created_at) VALUES(?,?,?,?,0,?)',(run_id,str(t.get('task','')),str(t.get('priority','Medium')),str(t.get('owner','Operations')),now))
    conn.commit(); conn.close(); return run_id

def local_toggle(task_id):
    conn=db_conn(); row=conn.execute('SELECT done FROM tasks WHERE id=?',(task_id,)).fetchone()
    if not row: conn.close(); raise RuntimeError('Task not found.')
    new=0 if row['done'] else 1; conn.execute('UPDATE tasks SET done=? WHERE id=?',(new,task_id)); conn.commit(); conn.close(); return bool(new)

SCHEMA = {
  'type':'object','properties':{
    'summary':{'type':'string'}, 'category':{'type':'string'}, 'customer':{'type':'string'},
    'extracted_fields':{'type':'array','items':{'type':'object','properties':{'field':{'type':'string'},'value':{'type':'string'},'confidence':{'type':'number'}},'required':['field','value','confidence']}},
    'missing_information':{'type':'array','items':{'type':'string'}}, 'risk_flags':{'type':'array','items':{'type':'string'}},
    'recommended_actions':{'type':'array','items':{'type':'string'}},
    'tasks':{'type':'array','items':{'type':'object','properties':{'task':{'type':'string'},'priority':{'type':'string'},'owner':{'type':'string'}},'required':['task','priority','owner']}},
    'human_review_required':{'type':'boolean'}, 'overall_confidence':{'type':'number'}
  },'required':['summary','category','customer','extracted_fields','missing_information','risk_flags','recommended_actions','tasks','human_review_required','overall_confidence']
}
SYSTEM = '''You are EasyPilot, an AI workflow automation engine for business operations. Analyze the supplied business document/input and convert it into a structured, actionable workflow result. Extract only information supported by the input. Never invent missing data. Flag uncertainty. Do not make legal, medical, financial or other high-stakes decisions. Sensitive or judgment-dependent items must be routed to human review. Keep the output concise and operational.'''

def analyze(text):
    if not API_KEY: raise RuntimeError('No Gemini API key configured. Put it in gemini_key.txt and restart the server.')
    url=f'https://generativelanguage.googleapis.com/v1beta/models/{MODEL}:generateContent'
    payload={'contents':[{'parts':[{'text':SYSTEM+'\n\nReturn JSON matching the supplied schema.\n\nINPUT:\n'+text[:40000]}]}], 'generationConfig':{'responseMimeType':'application/json','responseSchema':SCHEMA,'temperature':0.2}}
    req=Request(url,data=json.dumps(payload).encode(),method='POST',headers={'Content-Type':'application/json','x-goog-api-key':API_KEY})
    try:
        with urlopen(req,timeout=90) as resp: data=json.loads(resp.read().decode())
    except HTTPError as e: raise RuntimeError(f'Gemini API error {e.code}: {e.read().decode(errors="replace")[:1200]}')
    except URLError as e: raise RuntimeError(f'Could not reach Gemini API: {e.reason}')
    except TimeoutError: raise RuntimeError('Gemini request timed out.')
    try: out=data['candidates'][0]['content']['parts'][0]['text']
    except (KeyError,IndexError,TypeError): raise RuntimeError('Gemini returned an unexpected response.')
    try: return json.loads(out)
    except json.JSONDecodeError: return {'summary':out[:4000],'category':'Needs review','customer':'','extracted_fields':[],'missing_information':[],'risk_flags':['AI returned non-JSON output'],'recommended_actions':[],'tasks':[],'human_review_required':True,'overall_confidence':0.0}

def extract_docx(raw):
    from docx import Document
    import io
    doc=Document(io.BytesIO(raw)); parts=[p.text for p in doc.paragraphs if p.text.strip()]
    for table in doc.tables:
        for row in table.rows: parts.append(' | '.join(c.text.strip() for c in row.cells))
    return '\n'.join(parts).strip()

def extract_pdf(raw):
    from pypdf import PdfReader
    import io
    reader=PdfReader(io.BytesIO(raw)); text='\n'.join((p.extract_text() or '') for p in reader.pages).strip()
    if not text: raise RuntimeError('PDF contains no extractable text. Scanned/image-only PDFs need OCR, not enabled in this MVP.')
    return text

def extract_file(filename,raw):
    if len(raw)>MAX_FILE_BYTES: raise RuntimeError('File is larger than the 8 MB MVP limit.')
    n=filename.lower()
    if n.endswith(('.txt','.md','.csv','.json')): return raw.decode('utf-8-sig',errors='replace').strip()
    if n.endswith('.docx'): return extract_docx(raw)
    if n.endswith('.pdf'): return extract_pdf(raw)
    raise RuntimeError('Unsupported file type. Use PDF, DOCX, TXT, MD, CSV or JSON.')

def supa_headers(token):
    return {'Content-Type':'application/json','apikey':SUPABASE_KEY,'Authorization':'Bearer '+token}

def supa(path, token, method='GET', body=None, extra=None):
    if not (SUPABASE_URL and SUPABASE_KEY): raise RuntimeError('Supabase is not configured. Add supabase_url.txt and supabase_publishable_key.txt.')
    headers=supa_headers(token); headers.update(extra or {})
    data=json.dumps(body).encode() if body is not None else None
    req=Request(SUPABASE_URL+'/rest/v1/'+path,data=data,method=method,headers=headers)
    try:
        with urlopen(req,timeout=20) as resp:
            raw=resp.read().decode(errors='replace'); return json.loads(raw) if raw else []
    except HTTPError as e: raise RuntimeError(f'Supabase error {e.code}: {e.read().decode(errors="replace")[:1200]}')
    except URLError as e: raise RuntimeError(f'Supabase connection error: {e.reason}')

def token_from(h):
    v=h.get('Authorization','')
    return v[7:].strip() if v.lower().startswith('bearer ') else ''

def user_runs(token): return supa('ep_runs?select=id,created_at,filename,category,customer,confidence,status,summary&order=created_at.desc&limit=100',token)
def user_tasks(token): return supa('ep_tasks?select=id,run_id,task,priority,owner,done,created_at&order=created_at.desc&limit=200',token)

def approve_cloud(result,filename,token):
    owner_id=workspace_owner_for_write(token)
    run_payload={'filename':filename,'category':result.get('category',''),'customer':result.get('customer',''),
                 'confidence':float(result.get('overall_confidence',0) or 0),'status':'Approved',
                 'summary':result.get('summary',''),'result_json':result}
    if owner_id:
        run_payload['user_id']=owner_id
    run=supa('ep_runs?select=id',token,'POST',run_payload, {'Prefer':'return=representation'})
    if not run: raise RuntimeError('Supabase did not return the new run id.')
    rid=run[0]['id']
    tasks=[{'run_id':rid,'task':str(t.get('task','')),'priority':str(t.get('priority','Medium')),'owner':str(t.get('owner','Operations'))} for t in result.get('tasks',[]) if str(t.get('task','')).strip()]
    if owner_id:
        for task in tasks:
            task['user_id']=owner_id
    if tasks: supa('ep_tasks',token,'POST',tasks,{'Prefer':'return=minimal'})
    return rid


BOOKING_TYPES = {'appointment','reservation','event','rental','consultation','other'}
BOOKING_STATUSES = {'pending','confirmed','cancelled','completed'}

def require_cloud(token):
    if not token:
        raise PermissionError('Sign in to your EasyPilot workspace before managing bookings.')
    if not (SUPABASE_URL and SUPABASE_KEY):
        raise RuntimeError('Supabase is not configured.')

def _missing_booking_v5_service_columns(error):
    message=str(error).lower()
    return ('cancellation_cutoff_minutes' in message or 'reschedule_cutoff_minutes' in message) and (
        'pgrst204' in message or 'schema cache' in message or 'does not exist' in message
    )


def user_services(token):
    try:
        return supa('ep_services?select=id,name,booking_type,description,duration_minutes,price,currency,capacity,cancellation_cutoff_minutes,reschedule_cutoff_minutes,is_active,public_booking_enabled,public_token,created_at&order=name.asc', token)
    except RuntimeError as error:
        if not _missing_booking_v5_service_columns(error):
            raise
        # Keep legacy booking pages usable while the V5 schema is being applied.
        return supa('ep_services?select=id,name,booking_type,description,duration_minutes,price,currency,capacity,is_active,public_booking_enabled,public_token,created_at&order=name.asc', token)

def user_bookings(token):
    return supa('ep_bookings?select=id,service_id,customer_name,customer_email,customer_phone,starts_at,ends_at,quantity,price_total,status,payment_status,payment_provider,payment_review_required,notes,created_at,ep_services(name,booking_type,currency)&order=starts_at.desc&limit=500', token)

def normalize_booking_datetime(value, label):
    try:
        dt = datetime.fromisoformat(str(value).replace('Z', '+00:00'))
    except (TypeError, ValueError):
        raise ValueError(label + ' must be a valid date and time.')
    if dt.tzinfo is None:
        raise ValueError(label + ' must include a timezone.')
    return dt.astimezone(timezone.utc).isoformat()

def create_service(body, token):
    name = str(body.get('name', '')).strip()
    booking_type = str(body.get('booking_type', 'appointment')).strip().lower()
    description = str(body.get('description', '')).strip()
    currency = str(body.get('currency', 'INR')).strip().upper()
    try:
        duration = int(body.get('duration_minutes', 60))
        capacity = int(body.get('capacity', 1))
        cancellation_cutoff = int(body.get('cancellation_cutoff_minutes', 1440))
        reschedule_cutoff = int(body.get('reschedule_cutoff_minutes', 1440))
        price = float(body.get('price', 0))
    except (TypeError, ValueError):
        raise ValueError('Duration, capacity and price must be valid numbers.')
    if not name or len(name) > 120:
        raise ValueError('Enter a service or resource name (maximum 120 characters).')
    if booking_type not in BOOKING_TYPES:
        raise ValueError('Choose a valid booking type.')
    if len(description) > 1000:
        raise ValueError('Description must be 1,000 characters or fewer.')
    if duration < 1 or duration > 43200:
        raise ValueError('Duration must be between 1 and 43,200 minutes.')
    if capacity < 1 or capacity > 100000:
        raise ValueError('Capacity must be between 1 and 100,000.')
    if cancellation_cutoff < 0 or cancellation_cutoff > 43200 or reschedule_cutoff < 0 or reschedule_cutoff > 43200:
        raise ValueError('Cancellation and rescheduling cut-offs must be between 0 and 43,200 minutes.')
    if not math.isfinite(price) or price < 0 or price > 999999999:
        raise ValueError('Price must be a valid non-negative amount.')
    if not re.fullmatch(r'[A-Z]{3}', currency):
        raise ValueError('Currency must be a three-letter code, such as INR or USD.')
    public_enabled=bool(body.get('public_booking_enabled', False))
    if public_enabled:
        profile=user_business_profile(token)
        if not profile.get('business_name') or not profile.get('privacy_policy_url'):
            raise ValueError('Save your business name and an HTTPS privacy notice URL before enabling public bookings.')
    service_payload={'name':name,'booking_type':booking_type,'description':description,
                     'duration_minutes':duration,'price':price,'currency':currency,
                     'capacity':capacity,'cancellation_cutoff_minutes':cancellation_cutoff,
                     'reschedule_cutoff_minutes':reschedule_cutoff,'public_booking_enabled':public_enabled}
    owner_id=workspace_owner_for_write(token)
    if owner_id:
        service_payload['user_id']=owner_id
    try:
        rows = supa('ep_services?select=id,name,booking_type,description,duration_minutes,price,currency,capacity,cancellation_cutoff_minutes,reschedule_cutoff_minutes,is_active,created_at',
                    token, 'POST', service_payload, {'Prefer':'return=representation'})
    except RuntimeError as error:
        if not _missing_booking_v5_service_columns(error):
            raise
        service_payload.pop('cancellation_cutoff_minutes',None)
        service_payload.pop('reschedule_cutoff_minutes',None)
        rows = supa('ep_services?select=id,name,booking_type,description,duration_minutes,price,currency,capacity,is_active,created_at',
                    token, 'POST', service_payload, {'Prefer':'return=representation'})
    if not rows:
        raise RuntimeError('Supabase did not return the new service.')
    return rows[0]

def create_booking(body, token):
    try:
        service_id = int(body.get('service_id'))
        quantity = int(body.get('quantity', 1))
    except (TypeError, ValueError):
        raise ValueError('Choose a service and enter a valid quantity.')
    customer_name = str(body.get('customer_name', '')).strip()
    customer_email = str(body.get('customer_email', '')).strip()
    customer_phone = str(body.get('customer_phone', '')).strip()
    notes = str(body.get('notes', '')).strip()
    starts_at = normalize_booking_datetime(body.get('starts_at'), 'Start')
    ends_at = normalize_booking_datetime(body.get('ends_at'), 'End')
    if not customer_name or len(customer_name) > 160:
        raise ValueError('Customer name is required (maximum 160 characters).')
    if len(customer_email) > 254 or (customer_email and not re.fullmatch(r'[^@\s]+@[^@\s]+\.[^@\s]+', customer_email)):
        raise ValueError('Enter a valid customer email address.')
    if len(customer_phone) > 40:
        raise ValueError('Phone number must be 40 characters or fewer.')
    if len(notes) > 2000:
        raise ValueError('Notes must be 2,000 characters or fewer.')
    if quantity < 1 or quantity > 100000:
        raise ValueError('Quantity must be between 1 and 100,000.')
    if datetime.fromisoformat(ends_at) <= datetime.fromisoformat(starts_at):
        raise ValueError('End time must be after start time.')
    created = supa('rpc/ep_create_booking', token, 'POST', {
        'p_service_id':service_id,
        'p_customer_name':customer_name,
        'p_customer_email':customer_email or None,
        'p_customer_phone':customer_phone or None,
        'p_starts_at':starts_at,
        'p_ends_at':ends_at,
        'p_quantity':quantity,
        'p_notes':notes or None
    })
    if not created:
        raise RuntimeError('Supabase did not return the booking.')
    return created

def update_booking_status(body, token):
    try:
        booking_id = int(body.get('booking_id'))
    except (TypeError, ValueError):
        raise ValueError('A valid booking ID is required.')
    status = str(body.get('status', '')).strip().lower()
    if status not in BOOKING_STATUSES:
        raise ValueError('Choose a valid booking status.')
    result = supa('rpc/ep_update_booking_status', token, 'POST',
                  {'p_booking_id':booking_id,'p_status':status})
    if not result:
        raise RuntimeError('Supabase did not return the updated booking.')
    return result



def supa_public(path, body=None):
    """Call a narrowly scoped public RPC using only the publishable API key."""
    if not (SUPABASE_URL and SUPABASE_KEY):
        raise RuntimeError('Supabase is not configured.')
    data=json.dumps(body).encode() if body is not None else None
    public_headers={'Content-Type':'application/json','apikey':SUPABASE_KEY}
    # Legacy anon keys are JWTs; newer sb_publishable keys must stay in apikey only.
    if SUPABASE_KEY.startswith('eyJ'):
        public_headers['Authorization']='Bearer '+SUPABASE_KEY
    req=Request(SUPABASE_URL+'/rest/v1/'+path,data=data,method='POST' if body is not None else 'GET',
                headers=public_headers)
    try:
        with urlopen(req,timeout=20) as resp:
            raw=resp.read().decode(errors='replace')
            return json.loads(raw) if raw else None
    except HTTPError as e:
        raise RuntimeError(f'Supabase public booking error {e.code}: {e.read().decode(errors="replace")[:1000]}')
    except URLError as e:
        raise RuntimeError(f'Supabase connection error: {e.reason}')

def supa_admin(path, method='PATCH', body=None, extra=None):
    """Server-only service-role access. Never return this credential to the browser."""
    if not (SUPABASE_URL and SUPABASE_KEY and SUPABASE_SERVER_KEY):
        raise RuntimeError('Set SUPABASE_SECRET_KEY (recommended) or SUPABASE_SERVICE_ROLE_KEY in the server environment to enable verified Stripe webhooks.')
    headers={'Content-Type':'application/json'}
    if SUPABASE_SERVER_KEY.startswith('sb_secret_'):
        headers['apikey']=SUPABASE_SERVER_KEY
    else:
        headers['apikey']=SUPABASE_KEY
        headers['Authorization']='Bearer '+SUPABASE_SERVER_KEY
    headers.update(extra or {})
    data=json.dumps(body).encode() if body is not None else None
    req=Request(SUPABASE_URL+'/rest/v1/'+path,data=data,method=method,headers=headers)
    try:
        with urlopen(req,timeout=20) as resp:
            raw=resp.read().decode(errors='replace')
            return json.loads(raw) if raw else []
    except HTTPError as e:
        raise RuntimeError(f'Supabase admin update error {e.code}: {e.read().decode(errors="replace")[:1000]}')
    except URLError as e:
        raise RuntimeError(f'Supabase connection error: {e.reason}')

def supa_auth_admin(path, method='POST', body=None):
    """Use the server-only Supabase credential for Auth admin endpoints."""
    if not (SUPABASE_URL and SUPABASE_SERVER_KEY):
        raise RuntimeError('Workspace administration requires SUPABASE_SECRET_KEY on the server.')
    headers={'Content-Type':'application/json'}
    if SUPABASE_SERVER_KEY.startswith('sb_secret_'):
        headers['apikey']=SUPABASE_SERVER_KEY
        headers['Authorization']='Bearer '+SUPABASE_SERVER_KEY
    else:
        headers['apikey']=SUPABASE_KEY
        headers['Authorization']='Bearer '+SUPABASE_SERVER_KEY
    data=json.dumps(body).encode() if body is not None else None
    req=Request(SUPABASE_URL+'/auth/v1/'+path.lstrip('/'),data=data,method=method,headers=headers)
    try:
        with urlopen(req,timeout=20) as resp:
            raw=resp.read().decode(errors='replace')
            return json.loads(raw) if raw else {}
    except HTTPError as e:
        detail=e.read().decode(errors='replace')[:800]
        raise RuntimeError(f'Supabase Auth admin error {e.code}: {detail}')
    except URLError as e:
        raise RuntimeError(f'Supabase Auth connection error: {e.reason}')


def workspace_owner_for_write(token):
    # Legacy single-user workspaces rely on auth.uid() defaults. Invited members
    # need the admin credential to resolve the original workspace owner ID.
    if not SUPABASE_SERVER_KEY:
        return None
    return workspace_identity(token)['owner_user_id']


def workspace_identity(token):
    if not token:
        raise PermissionError('Sign in to manage workspace members and audit records.')
    req=Request(SUPABASE_URL+'/auth/v1/user',headers={
        'apikey':SUPABASE_KEY,'Authorization':'Bearer '+token
    })
    try:
        with urlopen(req,timeout=15) as resp:
            identity=json.loads(resp.read().decode() or '{}')
    except HTTPError:
        raise PermissionError('Your sign-in session is invalid or expired.')
    user_id=str(identity.get('id','')).strip()
    email=str(identity.get('email','')).strip().lower()
    if not re.fullmatch(r'[0-9a-fA-F-]{36}',user_id) or not email:
        raise PermissionError('A verified Supabase account is required.')
    if not SUPABASE_SERVER_KEY:
        return {'user_id':user_id,'email':email,'owner_user_id':user_id,
                'role':'owner','is_owner':True}
    try:
        rows=supa_admin(
            'ep_workspace_memberships?select=owner_user_id,member_user_id,email,role,status'
            +'&member_user_id=eq.'+user_id,
            'GET'
        )
    except RuntimeError as e:
        # During rollout, legacy single-owner workspaces retain their existing access
        # until the workspace_security_v1.sql migration is applied.
        if 'ep_workspace_memberships' in str(e) or 'does not exist' in str(e).lower():
            return {'user_id':user_id,'email':email,'owner_user_id':user_id,
                    'role':'owner','is_owner':True}
        raise
    if rows:
        row=rows[0]
        if row.get('status')!='active':
            raise PermissionError('Your workspace membership has been revoked.')
        return {'user_id':user_id,'email':email,'owner_user_id':row['owner_user_id'],
                'role':row['role'],'is_owner':False}
    return {'user_id':user_id,'email':email,'owner_user_id':user_id,
            'role':'owner','is_owner':True}


def require_workspace_manager(actor):
    if actor['role'] not in {'owner','manager'}:
        raise PermissionError('Your workspace role cannot manage members or configuration.')


def list_workspace_members(token):
    actor=workspace_identity(token)
    require_workspace_manager(actor)
    rows=supa_admin(
        'ep_workspace_memberships?select=member_user_id,email,role,status,created_at,updated_at'
        +'&owner_user_id=eq.'+actor['owner_user_id']+'&order=created_at.asc',
        'GET'
    )
    return {'workspace_owner_id':actor['owner_user_id'],'my_role':actor['role'],'members':rows}


def invite_workspace_member(body, token):
    actor=workspace_identity(token)
    require_workspace_manager(actor)
    email=str(body.get('email','')).strip().lower()
    role=str(body.get('role','staff')).strip().lower()
    if not re.fullmatch(r'[^@\s]+@[^@\s]+\.[^@\s]+',email) or len(email)>254:
        raise ValueError('Enter a valid member email address.')
    if role not in {'manager','staff','read_only'}:
        raise ValueError('Choose manager, staff or read-only.')
    if actor['role']=='manager' and role not in {'staff','read_only'}:
        raise PermissionError('Managers can invite staff or read-only members, not other managers.')
    existing=supa_admin(
        'ep_workspace_memberships?select=member_user_id,email&owner_user_id=eq.'
        +actor['owner_user_id'],
        'GET'
    )
    if any(str(x.get('email','')).lower()==email for x in existing):
        raise ValueError('This email already has a workspace membership.')
    invite=supa_auth_admin('invite', 'POST', {'email':email,'data':{'easypilot_workspace_owner':actor['owner_user_id']}})
    member_id=str(invite.get('id') or invite.get('user',{}).get('id') or '')
    if not re.fullmatch(r'[0-9a-fA-F-]{36}',member_id):
        raise RuntimeError('Supabase sent an invitation but did not return a usable member ID.')
    rows=supa_admin('ep_workspace_memberships','POST',{
        'owner_user_id':actor['owner_user_id'],'member_user_id':member_id,'email':email,
        'role':role,'status':'active','invited_by':actor['user_id']
    },{'Prefer':'return=representation'})
    if not rows:
        raise RuntimeError('The invitation was sent, but the workspace membership could not be saved. Revoke the invitation in Supabase Auth if necessary.')
    return rows[0]


def update_workspace_member(body, token):
    actor=workspace_identity(token)
    require_workspace_manager(actor)
    member_id=str(body.get('member_user_id','')).strip()
    if not re.fullmatch(r'[0-9a-fA-F-]{36}',member_id):
        raise ValueError('Choose a valid workspace member.')
    role=str(body.get('role','')).strip().lower()
    status=str(body.get('status','active')).strip().lower()
    if role and role not in {'manager','staff','read_only'}:
        raise ValueError('Choose manager, staff or read-only.')
    if status not in {'active','revoked'}:
        raise ValueError('Choose active or revoked.')
    rows=supa_admin(
        'ep_workspace_memberships?select=member_user_id,role,status&owner_user_id=eq.'
        +actor['owner_user_id']+'&member_user_id=eq.'+member_id,
        'GET'
    )
    if not rows:
        raise ValueError('Workspace member not found.')
    existing=rows[0]
    if actor['role']=='manager' and (existing['role']=='manager' or role=='manager'):
        raise PermissionError('Managers cannot change another manager or grant manager access.')
    update={'status':status,'modified_by':actor['user_id'],'updated_at':datetime.now(timezone.utc).isoformat()}
    if role:
        update['role']=role
    changed=supa_admin(
        'ep_workspace_memberships?owner_user_id=eq.'+actor['owner_user_id']+'&member_user_id=eq.'+member_id,
        'PATCH',update,{'Prefer':'return=representation'}
    )
    if not changed:
        raise RuntimeError('Workspace membership could not be updated.')
    return changed[0]


def workspace_audit_log(token):
    actor=workspace_identity(token)
    if actor['role'] not in {'owner','manager'}:
        raise PermissionError('Only workspace owners and managers can view the audit log.')
    rows=supa_admin(
        'ep_audit_log?select=id,actor_user_id,actor_role,action,target_type,target_id,changed_columns,happened_at'
        +'&owner_user_id=eq.'+actor['owner_user_id']+'&order=happened_at.desc&limit=200',
        'GET'
    )
    return {'items':rows,'workspace_owner_id':actor['owner_user_id']}


def export_workspace_data(token):
    actor=workspace_identity(token)
    if actor['role']!='owner':
        raise PermissionError('Only the workspace owner can export the full workspace data.')
    owner=actor['owner_user_id']
    data={
        'exported_at':datetime.now(timezone.utc).isoformat(),
        'workspace_owner_id':owner,
        'runs':supa('ep_runs?select=*&order=created_at.desc&limit=5000',token),
        'tasks':supa('ep_tasks?select=*&order=created_at.desc&limit=10000',token),
        'services':supa('ep_services?select=*&order=created_at.asc&limit=5000',token),
        'bookings':supa('ep_bookings?select=id,service_id,customer_name,customer_email,customer_phone,starts_at,ends_at,quantity,price_total,status,payment_status,payment_provider,payment_review_required,notes,privacy_notice_version,privacy_acknowledged_at,created_at&order=created_at.desc&limit=10000',token),
        'business_profile':supa('ep_business_profiles?select=*',token),
        'support_tickets':supa('ep_support_tickets?select=*&order=created_at.desc&limit=5000',token)
    }
    data['audit_log']=supa_admin(
        'ep_audit_log?select=*&owner_user_id=eq.'+owner+'&order=happened_at.desc&limit=10000','GET'
    )
    data['workspace_members']=supa_admin(
        'ep_workspace_memberships?select=member_user_id,email,role,status,created_at,updated_at'
        +'&owner_user_id=eq.'+owner,'GET'
    )
    return data


def request_data_deletion(body, token):
    actor=workspace_identity(token)
    if actor['role']!='owner':
        raise PermissionError('Only the workspace owner can request workspace data deletion.')
    note=str(body.get('note','')).strip()
    if len(note)>1000:
        raise ValueError('The note must be 1,000 characters or fewer.')
    rows=supa_admin('ep_privacy_requests','POST',{
        'owner_user_id':actor['owner_user_id'],'requested_by':actor['user_id'],
        'request_type':'data_deletion','status':'submitted','customer_note':note or None
    },{'Prefer':'return=representation'})
    if not rows:
        raise RuntimeError('Your deletion request could not be recorded.')
    return rows[0]


def verify_turnstile(token, remote_ip=''):
    if not TURNSTILE_SECRET_KEY or not TURNSTILE_SITE_KEY:
        if TURNSTILE_REQUIRED:
            raise RuntimeError('Turnstile is required but TURNSTILE_SITE_KEY and TURNSTILE_SECRET_KEY must both be configured.')
        return True
    if not token or len(str(token))>4096:
        raise ValueError('Complete the anti-bot check before submitting this booking.')
    payload={'secret':TURNSTILE_SECRET_KEY,'response':str(token)}
    if remote_ip:
        payload['remoteip']=remote_ip
    req=Request('https://challenges.cloudflare.com/turnstile/v0/siteverify',
                data=urlencode(payload).encode(),method='POST',
                headers={'Content-Type':'application/x-www-form-urlencoded'})
    try:
        with urlopen(req,timeout=12) as resp:
            result=json.loads(resp.read().decode() or '{}')
    except (HTTPError,URLError,TimeoutError) as e:
        raise RuntimeError('The anti-bot verification service is temporarily unavailable. Please try again.')
    if not result.get('success'):
        raise PermissionError('The anti-bot verification failed. Please complete the challenge again.')
    return True


def valid_public_token(value):
    try:
        return str(uuid.UUID(str(value)))
    except (ValueError, TypeError, AttributeError):
        raise ValueError('Invalid or missing public booking link.')


def claim_webhook_event(provider, event_id, event_type):
    return supa_admin('rpc/ep_claim_webhook_event','POST',{
        'p_provider':provider,'p_event_id':event_id,'p_event_type':event_type
    })

def finish_webhook_event(provider, event_id, status, error=None):
    return supa_admin('rpc/ep_finish_webhook_event','POST',{
        'p_provider':provider,'p_event_id':event_id,'p_status':status,
        'p_error':(str(error)[:500] if error else None)
    })

def send_booking_email(to_email, subject, body):
    if not EMAIL_CONFIGURED or not to_email:
        return False
    msg=EmailMessage()
    msg['Subject']=subject
    msg['From']=EMAIL_FROM
    msg['To']=to_email
    msg.set_content(body)
    try:
        with smtplib.SMTP(SMTP_HOST,SMTP_PORT,timeout=15) as smtp:
            if SMTP_USE_TLS:
                smtp.starttls()
            smtp.login(SMTP_USERNAME,SMTP_PASSWORD)
            smtp.send_message(msg)
        return True
    except Exception as e:
        print('[EasyPilot email] Delivery failed:', str(e)[:300])
        return False

def _stripe_minor_amount(amount, currency):
    zero_decimal={'bif','clp','djf','gnf','jpy','kmf','krw','mga','pyg','rwf','ugx','vnd','vuv','xaf','xof','xpf'}
    factor=1 if currency.lower() in zero_decimal else 100
    result=int(round(float(amount)*factor))
    if result <= 0:
        raise ValueError('Online payment amount must be greater than zero.')
    return result

def create_stripe_checkout(booking, service, public_token):
    if not STRIPE_CONFIGURED:
        return None
    base=PUBLIC_APP_URL
    if not base or not base.startswith(('https://','http://localhost','http://127.0.0.1')):
        raise RuntimeError('PUBLIC_APP_URL must use HTTPS outside local development.')
    currency=str(service.get('currency','INR')).lower()
    amount=_stripe_minor_amount(booking.get('price_total',0),currency)
    token=valid_public_token(public_token)
    params={
        'mode':'payment',
        'success_url':base+'/?book='+token+'&payment=success&session_id={CHECKOUT_SESSION_ID}',
        'cancel_url':base+'/?book='+token+'&payment=cancel',
        'client_reference_id':str(booking.get('id')),
        'customer_email':booking.get('customer_email') or '',
        'expires_at':str(int(time.time())+1800),
        'line_items[0][price_data][currency]':currency,
        'line_items[0][price_data][unit_amount]':str(amount),
        'line_items[0][price_data][product_data][name]':str(service.get('name','EasyPilot booking'))[:120],
        'line_items[0][quantity]':'1',
        'metadata[booking_id]':str(booking.get('id')),
    }
    params={k:v for k,v in params.items() if v!=''}
    req=Request('https://api.stripe.com/v1/checkout/sessions',data=urlencode(params).encode(),method='POST',
                headers={'Authorization':'Bearer '+STRIPE_SECRET_KEY,
                         'Content-Type':'application/x-www-form-urlencoded',
                         'Idempotency-Key':'easypilot-booking-'+str(booking.get('id'))})
    try:
        with urlopen(req,timeout=25) as resp:
            data=json.loads(resp.read().decode())
    except HTTPError as e:
        raise RuntimeError('Stripe Checkout error: '+e.read().decode(errors='replace')[:900])
    except URLError as e:
        raise RuntimeError('Could not reach Stripe: '+str(e.reason))
    if not data.get('id') or not data.get('url'):
        raise RuntimeError('Stripe did not return a Checkout URL.')
    return data

def verify_stripe_signature(payload, header):
    if not STRIPE_WEBHOOK_SECRET:
        raise RuntimeError('Stripe webhook secret is not configured.')
    timestamp=None; signatures=[]
    for part in (header or '').split(','):
        key,sep,value=part.strip().partition('=')
        if not sep:
            continue
        if key=='t':
            try: timestamp=int(value)
            except ValueError: timestamp=None
        elif key=='v1':
            signatures.append(value)
    if timestamp is None or not signatures or abs(time.time()-timestamp)>300:
        raise ValueError('Invalid or expired Stripe signature.')
    signed=str(timestamp).encode()+b'.'+payload
    expected=hmac.new(STRIPE_WEBHOOK_SECRET.encode(),signed,hashlib.sha256).hexdigest()
    if not any(hmac.compare_digest(expected,sig) for sig in signatures):
        raise ValueError('Stripe signature verification failed.')
    return json.loads(payload.decode('utf-8'))

def _apply_verified_payment_event(provider, event_id, event_type, external_id, booking_id, payment_status, amount_minor, currency, payment_intent=None):
    result=supa_admin('rpc/ep_process_payment_webhook','POST',{
        'p_provider':provider,
        'p_event_id':event_id,
        'p_event_type':event_type,
        'p_external_id':external_id,
        'p_booking_id':int(booking_id),
        'p_payment_status':payment_status,
        'p_amount_minor':int(amount_minor or 0),
        'p_currency':str(currency or '').upper(),
        'p_payment_intent':payment_intent
    })
    if not isinstance(result,dict) or not result.get('received'):
        raise RuntimeError('The payment event was not acknowledged by the database.')
    return result

def process_stripe_webhook(payload, signature):
    event=verify_stripe_signature(payload,signature)
    kind=str(event.get('type',''))
    obj=event.get('data',{}).get('object',{})
    event_id=str(event.get('id',''))
    if not event_id:
        raise ValueError('Stripe webhook is missing its event identifier.')
    supported={'checkout.session.completed','checkout.session.async_payment_succeeded','checkout.session.expired','checkout.session.async_payment_failed'}
    if kind not in supported:
        return {'received':True,'ignored':True,'event_type':kind}
    if not STRIPE_CONFIGURED:
        raise RuntimeError('Stripe webhooks require Stripe keys and the server-only Supabase secret key.')
    session_id=str(obj.get('id',''))
    booking_id=str(obj.get('metadata',{}).get('booking_id',''))
    if not session_id or not booking_id.isdigit():
        raise ValueError('Stripe event is missing EasyPilot booking metadata.')
    if kind in {'checkout.session.completed','checkout.session.async_payment_succeeded'}:
        if obj.get('payment_status')!='paid':
            return {'received':True,'ignored':True,'reason':'Checkout session is not paid.'}
        status='paid'
    elif kind=='checkout.session.expired':
        status='expired'
    else:
        status='failed'
    return _apply_verified_payment_event(
        'stripe',event_id,kind,session_id,booking_id,status,obj.get('amount_total'),obj.get('currency'),obj.get('payment_intent')
    )


def verify_razorpay_signature(payload, signature):
    if not RAZORPAY_WEBHOOK_SECRET:
        raise RuntimeError('Razorpay webhook secret is not configured.')
    if not signature or not re.fullmatch(r'[0-9a-fA-F]{64}',signature):
        raise ValueError('Invalid Razorpay webhook signature.')
    expected=hmac.new(RAZORPAY_WEBHOOK_SECRET.encode(),payload,hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected,signature.lower()):
        raise ValueError('Razorpay webhook signature verification failed.')
    return json.loads(payload.decode('utf-8'))

def create_razorpay_payment_link(booking, service, public_token):
    if not RAZORPAY_CONFIGURED:
        return None
    if str(service.get('currency','INR')).upper()!='INR':
        raise ValueError('Razorpay checkout is currently enabled for INR-priced services only.')
    amount=int(round(float(booking.get('price_total',0))*100))
    if amount < 100:
        raise ValueError('Razorpay Payment Links require a minimum INR amount of ₹1.')
    reference='EP-'+str(booking['id'])+'-'+uuid.uuid4().hex[:12]
    customer={
        'name':str(booking.get('customer_name','Customer'))[:160],
        'email':str(booking.get('customer_email',''))[:254]
    }
    if booking.get('customer_phone'):
        customer['contact']=str(booking['customer_phone'])[:40]
    base=PUBLIC_APP_URL
    if not base or not base.startswith('https://'):
        raise RuntimeError('Set PUBLIC_APP_URL to the production HTTPS URL before activating Razorpay.')
    payload={
        'amount':amount,'currency':'INR','accept_partial':False,
        'reference_id':reference,'description':('EasyPilot booking: '+str(service.get('name','Service')))[:200],
        'customer':customer,'notify':{'sms':False,'email':False},
        'reminder_enable':False,'expire_by':int(time.time())+1800,
        'notes':{'booking_id':str(booking['id']),'public_token':valid_public_token(public_token)},
        'callback_url':base+'/?book='+valid_public_token(public_token)+'&payment=return',
        'callback_method':'get'
    }
    credentials=base64.b64encode((RAZORPAY_KEY_ID+':'+RAZORPAY_KEY_SECRET).encode()).decode()
    req=Request('https://api.razorpay.com/v1/payment_links',data=json.dumps(payload).encode(),method='POST',
                headers={'Authorization':'Basic '+credentials,'Content-Type':'application/json'})
    try:
        with urlopen(req,timeout=25) as resp:
            data=json.loads(resp.read().decode())
    except HTTPError as e:
        raise RuntimeError('Razorpay Payment Link error: '+e.read().decode(errors='replace')[:900])
    except URLError as e:
        raise RuntimeError('Could not reach Razorpay: '+str(e.reason))
    if not data.get('id') or not data.get('short_url'):
        raise RuntimeError('Razorpay did not return a Payment Link.')
    return data

def process_razorpay_webhook(payload, signature, event_id):
    event=verify_razorpay_signature(payload,signature)
    if not event_id or len(event_id)>200:
        raise ValueError('Razorpay event identifier is missing or invalid.')
    kind=str(event.get('event',''))
    supported={'payment_link.paid','payment_link.expired','payment_link.cancelled'}
    if kind not in supported:
        return {'received':True,'ignored':True,'event_type':kind}
    if not RAZORPAY_CONFIGURED:
        raise RuntimeError('Razorpay API and webhook secrets plus the server-only Supabase key must be configured.')
    link=event.get('payload',{}).get('payment_link',{}).get('entity',{})
    link_id=str(link.get('id',''))
    booking_id=str(link.get('notes',{}).get('booking_id',''))
    if not link_id or not booking_id.isdigit():
        raise ValueError('Razorpay event is missing EasyPilot booking metadata.')
    if kind=='payment_link.paid':
        if link.get('status')!='paid' or int(link.get('amount_paid',0)) < int(link.get('amount',0)):
            raise ValueError('Razorpay Payment Link event is not fully paid.')
        status='paid'
    elif kind=='payment_link.expired':
        status='expired'
    else:
        status='failed'
    return _apply_verified_payment_event(
        'razorpay',event_id,kind,link_id,booking_id,status,link.get('amount'),link.get('currency'),None
    )


def _booking_manage_url(raw_token):
    if not PUBLIC_APP_URL or not PUBLIC_APP_URL.startswith('https://'):
        raise RuntimeError('PUBLIC_APP_URL must be set to the production HTTPS URL before issuing customer booking links.')
    return PUBLIC_APP_URL+'/?manage='+raw_token


def _booking_request_fingerprint(values):
    canonical=json.dumps(values,sort_keys=True,separators=(',',':'),ensure_ascii=False)
    return hashlib.sha256(canonical.encode('utf-8')).hexdigest()


def create_public_booking(body, remote_ip=''):
    verify_turnstile(body.get('captcha_token',''),remote_ip)

    public_token=valid_public_token(body.get('token'))
    service=supa_public('rpc/ep_get_public_service',{'p_public_token':public_token})
    if not service:
        raise ValueError('This booking page is unavailable or disabled.')
    customer_name=str(body.get('customer_name','')).strip()
    customer_email=str(body.get('customer_email','')).strip()
    customer_phone=str(body.get('customer_phone','')).strip()
    notes=str(body.get('notes','')).strip()
    if not body.get('privacy_acknowledged'):
        raise ValueError('Please acknowledge the service provider privacy notice before submitting.')
    privacy_version=str(body.get('privacy_notice_version','').strip())
    if privacy_version!=str(service.get('privacy_notice_version') or 'v1'):
        raise ValueError('The privacy notice has changed. Refresh this page and review it again.')
    if not privacy_version or len(privacy_version)>32:
        raise ValueError('Privacy notice version is missing. Refresh this page and try again.')
    if not customer_name or len(customer_name)>160:
        raise ValueError('Enter your name (maximum 160 characters).')
    if not re.fullmatch(r'[^@\s]+@[^@\s]+\.[^@\s]+',customer_email) or len(customer_email)>254:
        raise ValueError('Enter a valid email address.')
    if len(customer_phone)>40 or len(notes)>2000:
        raise ValueError('Phone or notes field is too long.')
    try:
        quantity=int(body.get('quantity',1))
        idempotency_key=str(uuid.UUID(str(body.get('idempotency_key',''))))
    except (TypeError,ValueError):
        raise ValueError('A valid booking request key and quantity are required.')
    starts_at=normalize_booking_datetime(body.get('starts_at'),'Start')
    ends_at=normalize_booking_datetime(body.get('ends_at'),'End')
    start_dt=datetime.fromisoformat(starts_at); end_dt=datetime.fromisoformat(ends_at)
    if start_dt<=datetime.now(timezone.utc):
        raise ValueError('Choose a future date and time.')
    provider=PAYMENT_PROVIDER
    if provider not in {'auto','manual','stripe','razorpay'}:
        raise RuntimeError('PAYMENT_PROVIDER must be auto, manual, stripe or razorpay.')
    if provider=='auto':
        provider='razorpay' if RAZORPAY_CONFIGURED else ('stripe' if STRIPE_CONFIGURED else 'manual')
    if float(service.get('price',0) or 0)>0 and provider=='razorpay' and not RAZORPAY_CONFIGURED:
        raise RuntimeError('Razorpay is selected but its API/webhook credentials and server-only Supabase secret are not configured.')
    if float(service.get('price',0) or 0)>0 and provider=='stripe' and not STRIPE_CONFIGURED:
        raise RuntimeError('Stripe is selected but its API/webhook credentials and server-only Supabase secret are not configured.')
    duration=round((end_dt-start_dt).total_seconds()/60)
    if duration!=int(service.get('duration_minutes',60)):
        raise ValueError('The selected time range does not match this service duration.')

    request_values={
        'service_token':public_token,'customer_name':customer_name,
        'customer_email':customer_email.lower(),'customer_phone':customer_phone,
        'starts_at':starts_at,'ends_at':ends_at,'quantity':quantity,'notes':notes,
        'privacy_notice_version':privacy_version
    }
    fingerprint=_booking_request_fingerprint(request_values)
    idempotency_hash=hashlib.sha256(idempotency_key.encode('utf-8')).hexdigest()
    raw_management_token=secrets.token_urlsafe(32)
    management_hash=hashlib.sha256(raw_management_token.encode('utf-8')).hexdigest()
    new_rpc_payload={
        'p_public_token':public_token,'p_customer_name':customer_name,'p_customer_email':customer_email,
        'p_customer_phone':customer_phone or None,'p_starts_at':starts_at,'p_ends_at':ends_at,
        'p_quantity':quantity,'p_notes':notes or None,
        'p_privacy_notice_version':privacy_version,'p_privacy_acknowledged':True,
        'p_idempotency_key_hash':idempotency_hash,'p_request_fingerprint':fingerprint,
        'p_management_token_hash':management_hash
    }
    try:
        management_url=_booking_manage_url(raw_management_token)
        result=supa_public('rpc/ep_create_public_booking',new_rpc_payload)
        customer_self_service_enabled=True
    except RuntimeError as error:
        message=str(error).lower()
        missing_v5_rpc=('ep_create_public_booking' in message and (
            'pgrst202' in message or 'could not find the function' in message or 'does not exist' in message
        ))
        if not missing_v5_rpc:
            raise
        # Keep public booking creation live during deployment. Until the V5
        # migration is installed, legacy RPC bookings do not have a manage link.
        legacy_payload={k:v for k,v in new_rpc_payload.items()
                        if k not in {'p_idempotency_key_hash','p_request_fingerprint','p_management_token_hash'}}
        result=supa_public('rpc/ep_create_public_booking',legacy_payload)
        management_url=''
        customer_self_service_enabled=False
    if not isinstance(result,dict) or not result.get('id'):
        raise RuntimeError('Supabase did not return the new booking.')
    checkout=None
    # Preserve the existing payment provider flow only for a new booking.
    # A retried request must never create a second payment object.
    if not result.get('idempotent_replay'):
        try:
            if float(result.get('price_total',0) or 0)>0 and provider=='razorpay':
                checkout=create_razorpay_payment_link(result,service,public_token)
                supa_admin('ep_bookings?id=eq.'+str(result['id']),'PATCH',
                           {'razorpay_payment_link_id':checkout['id'],'payment_provider':'razorpay'},
                           {'Prefer':'return=minimal'})
            elif float(result.get('price_total',0) or 0)>0 and provider=='stripe':
                checkout=create_stripe_checkout(result,service,public_token)
                supa_admin('ep_bookings?id=eq.'+str(result['id']),'PATCH',
                           {'stripe_session_id':checkout['id'],'payment_provider':'stripe'},
                           {'Prefer':'return=minimal'})
        except Exception:
            try:
                supa_admin('ep_bookings?id=eq.'+str(result['id']),'PATCH',
                           {'status':'cancelled','payment_status':'failed'},{'Prefer':'return=minimal'})
            except Exception as cleanup_error:
                print('[EasyPilot] Could not release failed payment booking:',str(cleanup_error)[:300])
            raise
    start_text=str(result.get('starts_at',starts_at))
    checkout_url=(checkout or {}).get('short_url') or (checkout or {}).get('url')
    if checkout_url:
        body_text=('Your booking request has been received. Complete payment to confirm it.\n\n'
                   +'Service: '+service['name']+'\nStart: '+start_text+'\nPayment: '+checkout_url
                   +(('\nManage your booking: '+management_url) if customer_self_service_enabled else ''))
    else:
        body_text=('Your booking request has been received and is awaiting business confirmation.\n\n'
                   +'Service: '+service['name']+'\nStart: '+start_text
                   +(('\nManage or cancel this booking: '+management_url) if customer_self_service_enabled else
                     '\nContact the business to change this booking.'))
    email_sent=send_booking_email(customer_email,'EasyPilot booking request received',body_text)
    business_email_sent=send_booking_email(
        service.get('support_email',''),'New booking request: '+str(service.get('name','EasyPilot booking')),
        'A customer submitted a booking request.\nService: '+str(service.get('name','EasyPilot booking'))+
        '\nStart: '+start_text+'\nReference: '+str(result['id'])
    )
    return {'booking_reference':result['id'],'status':result.get('status','pending'),
            'payment_required':float(result.get('price_total',0) or 0)>0,
            'payment_configured':bool(checkout_url),'payment_provider':provider,
            'checkout_url':checkout_url,'email_sent':email_sent,
            'business_email_sent':business_email_sent,'management_url':management_url or None,
            'customer_self_service_enabled':customer_self_service_enabled,
            'idempotent_replay':bool(result.get('idempotent_replay')),
            'message':'Complete payment to confirm your booking.' if checkout_url else 'Your request is pending business confirmation.'}


def get_customer_booking(management_token):
    token=str(management_token or '').strip()
    if not re.fullmatch(r'[A-Za-z0-9_-]{40,100}',token):
        raise ValueError('This booking-management link is invalid.')
    digest=hashlib.sha256(token.encode('utf-8')).hexdigest()
    result=supa_admin('rpc/ep_get_customer_booking','POST',{'p_management_token_hash':digest})
    if not isinstance(result,dict) or not result.get('booking_reference'):
        raise ValueError('This booking-management link is invalid or expired.')
    return result


def manage_customer_booking(body):
    token=str(body.get('token','')).strip()
    if not re.fullmatch(r'[A-Za-z0-9_-]{40,100}',token):
        raise ValueError('This booking-management link is invalid.')
    action=str(body.get('action','')).strip().lower()
    if action not in {'cancel','reschedule'}:
        raise ValueError('Choose cancel or reschedule.')
    starts_at=ends_at=None
    if action=='reschedule':
        starts_at=normalize_booking_datetime(body.get('starts_at'),'Start')
        ends_at=normalize_booking_datetime(body.get('ends_at'),'End')
    raw_new_token=secrets.token_urlsafe(32)
    new_hash=hashlib.sha256(raw_new_token.encode('utf-8')).hexdigest()
    old_hash=hashlib.sha256(token.encode('utf-8')).hexdigest()
    result=supa_admin('rpc/ep_manage_customer_booking','POST',{
        'p_management_token_hash':old_hash,'p_action':action,
        'p_new_starts_at':starts_at,'p_new_ends_at':ends_at,
        'p_new_management_token_hash':new_hash
    })
    if not isinstance(result,dict) or not result.get('booking_reference'):
        raise RuntimeError('The booking could not be updated.')
    manage_url=_booking_manage_url(raw_new_token)
    action_text='cancelled' if action=='cancel' else 'rescheduled'
    time_text=str(result.get('starts_at',''))
    email_body=('Your booking has been '+action_text+'.\nService: '+str(result.get('service_name','EasyPilot booking'))+
                '\nStatus: '+str(result.get('status',''))+'\nStart: '+time_text+
                '\nUpdated booking link: '+manage_url)
    customer_sent=send_booking_email(result.get('customer_email',''),
        'Your EasyPilot booking was '+action_text,email_body)
    business_sent=send_booking_email(result.get('business_support_email',''),
        'Customer booking '+action_text+': '+str(result.get('service_name','EasyPilot booking')),
        'A customer '+action_text+' a booking.\nService: '+str(result.get('service_name','EasyPilot booking'))+
        '\nReference: '+str(result.get('booking_reference'))+'\nNew start: '+time_text)
    result.pop('customer_email',None);result.pop('business_support_email',None);result.pop('customer_name',None)
    return {**result,'management_url':manage_url,'customer_notification_sent':customer_sent,
            'business_notification_sent':business_sent,'action':action_text}


def user_support_tickets(token):
    return supa(
        'ep_support_tickets?select=id,subject,category,priority,message,status,support_reply,replied_at,created_at,updated_at&order=created_at.desc&limit=100',
        token
    )

def verify_support_staff(token):
    if not token:
        raise PermissionError('Sign in with an authorized support-agent account.')
    if not SUPABASE_SERVER_KEY:
        raise RuntimeError('Staff support is not configured. Add SUPABASE_SECRET_KEY (or SUPABASE_SERVICE_ROLE_KEY) in Render.')
    allowed = {x.strip().lower() for x in os.environ.get('SUPPORT_ADMIN_EMAILS', '').split(',') if x.strip()}
    if not allowed:
        raise PermissionError('This account is not authorized for the support inbox.')
    req = Request(SUPABASE_URL + '/auth/v1/user', headers={
        'apikey': SUPABASE_KEY, 'Authorization': 'Bearer ' + token
    })
    try:
        with urlopen(req, timeout=15) as resp:
            identity = json.loads(resp.read().decode() or '{}')
    except HTTPError:
        raise PermissionError('Your sign-in session is invalid or expired.')
    email = str(identity.get('email', '')).strip().lower()
    if not email or email not in allowed:
        raise PermissionError('This account is not authorized for the support inbox.')
    return email


def list_staff_support_tickets(token, query=''):
    verify_support_staff(token)
    rows = supa_admin(
        'ep_support_tickets?select=id,user_id,subject,category,priority,message,status,support_reply,replied_at,created_at,updated_at&order=created_at.desc&limit=200',
        'GET'
    )
    q = str(query or '').strip().lower()[:120]
    if q:
        rows = [r for r in rows if q in str(r.get('subject','')).lower()
                or q in str(r.get('message','')).lower()
                or q in str(r.get('category','')).lower()
                or q in str(r.get('user_id','')).lower()]
    return rows


def update_staff_support_ticket(body, token):
    staff_email = verify_support_staff(token)
    try:
        ticket_id = int(body.get('ticket_id'))
    except (TypeError, ValueError):
        raise ValueError('A valid ticket ID is required.')
    status = str(body.get('status', 'in_progress')).strip().lower()
    if status not in {'open','in_progress','waiting_customer','resolved','closed'}:
        raise ValueError('Choose a valid ticket status.')
    reply = str(body.get('support_reply', '')).strip()
    if len(reply) > 5000:
        raise ValueError('Reply must be 5,000 characters or fewer.')
    if not reply and status == 'in_progress':
        raise ValueError('Write a reply or choose a different status.')
    ticket_rows=supa_admin(
        'ep_support_tickets?select=user_id,subject&id=eq.'+str(ticket_id),
        'GET'
    )
    if not ticket_rows:
        raise ValueError('Ticket not found or could not be updated.')
    now = datetime.now(timezone.utc).isoformat()
    update = {'status':status,'updated_at':now}
    if reply:
        update.update({'support_reply':reply,'replied_at':now})
    rows = supa_admin(
        'ep_support_tickets?id=eq.'+str(ticket_id)+'&select=id,subject,status,support_reply,replied_at,updated_at',
        'PATCH', update, {'Prefer':'return=representation'}
    )
    if not rows:
        raise ValueError('Ticket could not be updated.')
    notification_sent=False
    if reply and EMAIL_CONFIGURED:
        try:
            account=supa_auth_admin('admin/users/'+str(ticket_rows[0]['user_id']),'GET')
            account=account.get('user',account) if isinstance(account,dict) else {}
            address=str(account.get('email','')).strip()
            if address:
                notification_sent=send_booking_email(
                    address,'EasyPilot support replied: '+str(ticket_rows[0].get('subject','Support ticket')),
                    'A member of the EasyPilot support team replied to your request.\\n\\n'+reply+
                    '\\n\\nSign in to EasyPilot Help & Support to view your ticket history.'
                )
        except Exception as e:
            print('[EasyPilot support email] Notification failed:',str(e)[:250])
    return {'ticket':rows[0], 'staff_email':staff_email, 'notification_sent':notification_sent}


def create_support_ticket(body, token):
    subject = str(body.get('subject', '')).strip()
    category = str(body.get('category', 'general')).strip().lower()
    priority = str(body.get('priority', 'normal')).strip().lower()
    message = str(body.get('message', '')).strip()
    allowed_categories = {'account', 'billing', 'workflow', 'booking', 'bug', 'feature', 'general'}
    if not subject or len(subject) > 140:
        raise ValueError('Subject is required and must be 140 characters or fewer.')
    if category not in allowed_categories:
        raise ValueError('Choose a valid support category.')
    if priority not in {'normal', 'high'}:
        raise ValueError('Choose a valid priority.')
    if len(message) < 10 or len(message) > 5000:
        raise ValueError('Please provide 10–5,000 characters of detail.')
    rows = supa(
        'ep_support_tickets?select=id,subject,category,priority,message,status,created_at',
        token,
        'POST',
        {'subject': subject, 'category': category, 'priority': priority, 'message': message},
        {'Prefer': 'return=representation'}
    )
    if not rows:
        raise RuntimeError('Support ticket could not be saved. Please try again.')
    return rows[0]


def list_user_product_feedback(token):
    return supa(
        'ep_product_feedback?select=id,feedback_type,rating,message,status,created_at&order=created_at.desc&limit=50',
        token
    )


def create_product_feedback(body, token):
    feedback_type=str(body.get('feedback_type','general')).strip().lower()
    message=str(body.get('message','')).strip()
    rating=body.get('rating')
    allowed={'general','bug','feature','experience'}
    if feedback_type not in allowed:
        raise ValueError('Choose a valid feedback category.')
    if len(message)<10 or len(message)>2000:
        raise ValueError('Feedback must contain 10–2,000 characters.')
    if rating in ('',None):
        rating=None
    else:
        try: rating=int(rating)
        except (TypeError,ValueError): raise ValueError('Choose a rating from 1 to 5.')
        if rating<1 or rating>5:
            raise ValueError('Choose a rating from 1 to 5.')
    rows=supa(
        'ep_product_feedback?select=id,feedback_type,rating,message,status,created_at',
        token,'POST',
        {'feedback_type':feedback_type,'rating':rating,'message':message},
        {'Prefer':'return=representation'}
    )
    if not rows:
        raise RuntimeError('Your feedback could not be saved. Please try again.')
    return rows[0]


def list_staff_product_feedback(token):
    verify_support_staff(token)
    return supa_admin(
        'ep_product_feedback?select=id,user_id,feedback_type,rating,message,status,created_at&order=created_at.desc&limit=200',
        'GET'
    )


def public_service_status():
    database='not_configured'
    if SUPABASE_URL and SUPABASE_KEY:
        try:
            supa_public('rpc/ep_get_public_service',{
                'p_public_token':'00000000-0000-0000-0000-000000000000'
            })
            database='operational'
        except Exception as e:
            database='degraded'
            print('[EasyPilot status] Supabase availability check failed:',str(e)[:220])
    overall='operational' if database=='operational' else 'degraded'
    return {
        'status':overall,
        'checked_at':datetime.now(timezone.utc).isoformat(),
        'checks':{
            'application':'operational',
            'database':database,
            'ai_credentials':'configured' if API_KEY else 'not_configured',
            'email_delivery':'configured' if EMAIL_CONFIGURED else 'not_configured'
        },
        'notice':'AI and email labels show configuration only; they are not synthetic delivery tests.'
    }


def user_business_profile(token):
    rows=supa('ep_business_profiles?select=business_name,support_email,support_phone,website_url,privacy_policy_url,terms_url,privacy_notice_version,updated_at',token)
    return rows[0] if rows else {}

def validate_optional_https_url(value, label):
    value=str(value or '').strip()
    if not value:
        return None
    if len(value)>500:
        raise ValueError(label+' URL is too long.')
    parsed=urlsplit(value)
    if parsed.scheme!='https' or not parsed.netloc or parsed.username or parsed.password:
        raise ValueError(label+' must be a valid HTTPS URL.')
    return value

def save_business_profile(body, token):
    name=str(body.get('business_name','')).strip()
    email=str(body.get('support_email','')).strip()
    phone=str(body.get('support_phone','')).strip()
    if len(name)<2 or len(name)>160:
        raise ValueError('Business name must contain 2–160 characters.')
    if email and (len(email)>254 or not re.fullmatch(r'[^@\s]+@[^@\s]+\.[^@\s]+',email)):
        raise ValueError('Enter a valid support email address.')
    if len(phone)>40:
        raise ValueError('Support phone must be 40 characters or fewer.')
    profile={
        'business_name':name,
        'support_email':email or None,
        'support_phone':phone or None,
        'website_url':validate_optional_https_url(body.get('website_url'),'Website'),
        'privacy_policy_url':validate_optional_https_url(body.get('privacy_policy_url'),'Privacy policy'),
        'terms_url':validate_optional_https_url(body.get('terms_url'),'Terms'),
        'privacy_notice_version':str(body.get('privacy_notice_version','v1')).strip()
    }
    if not re.fullmatch(r'[A-Za-z0-9._-]{1,32}',profile['privacy_notice_version']):
        raise ValueError('Privacy notice version must use 1–32 letters, numbers, dots, underscores or hyphens.')
    owner_id=workspace_owner_for_write(token)
    if owner_id:
        profile['user_id']=owner_id
    rows=supa('ep_business_profiles?on_conflict=user_id&select=business_name,support_email,support_phone,website_url,privacy_policy_url,terms_url,privacy_notice_version,updated_at',
              token,'POST',profile,{'Prefer':'resolution=merge-duplicates,return=representation'})
    if not rows:
        raise RuntimeError('Supabase did not return the saved business profile.')
    return rows[0]



def booking_analytics(token):
    return supa('rpc/ep_booking_analytics',token,'POST',{})



RATE_LIMITS = {
    '/api/support/tickets': (5, RATE_LIMIT_WINDOW_SECONDS),
    '/api/feedback': (4, RATE_LIMIT_WINDOW_SECONDS),
    '/api/admin/support/update': (20, RATE_LIMIT_WINDOW_SECONDS),
    '/api/public/service': (RATE_LIMIT_PUBLIC_LOOKUPS, RATE_LIMIT_WINDOW_SECONDS),
    '/api/public/bookings': (RATE_LIMIT_PUBLIC_BOOKINGS, RATE_LIMIT_WINDOW_SECONDS),
    '/api/customer/booking': (20, RATE_LIMIT_WINDOW_SECONDS),
    '/api/customer/booking/manage': (5, RATE_LIMIT_WINDOW_SECONDS),
    '/api/status': (120, RATE_LIMIT_WINDOW_SECONDS),
    '/api/analyze': (RATE_LIMIT_ANALYSIS, RATE_LIMIT_WINDOW_SECONDS),
    '/api/analyze-file': (max(2, RATE_LIMIT_ANALYSIS // 2), RATE_LIMIT_WINDOW_SECONDS)
}
TRUST_PROXY_HEADERS = os.environ.get('TRUST_PROXY_HEADERS','false').lower() in {'1','true','yes'}

def allow_request(client_ip, route):
    limit=RATE_LIMITS.get(route)
    if not limit:
        return True, 0
    maximum,window=limit
    if SUPABASE_SERVER_KEY and SUPABASE_URL and SUPABASE_KEY:
        key_hash=hashlib.sha256((route+'\\0'+client_ip).encode()).hexdigest()
        try:
            result=supa_admin('rpc/ep_consume_rate_limit','POST',{
                'p_route':route,'p_key_hash':key_hash,
                'p_max_hits':maximum,'p_window_seconds':window
            })
            if isinstance(result,dict) and 'allowed' in result:
                return bool(result['allowed']),int(result.get('retry_after',1))
        except Exception as e:
            print('[EasyPilot security] Shared rate limiter unavailable; using process-local fallback:',str(e)[:220])
    now=time.monotonic()
    key=(client_ip,route)
    with _RATE_LOCK:
        hits=_RATE_HITS.setdefault(key,[])
        hits[:]=[stamp for stamp in hits if now-stamp<window]
        if len(hits)>=maximum:
            return False,max(1,int(window-(now-hits[0])))
        hits.append(now)
        if len(_RATE_HITS)>10000:
            cutoff=now-window
            for old_key,stamps in list(_RATE_HITS.items()):
                if not stamps or stamps[-1]<cutoff:
                    _RATE_HITS.pop(old_key,None)
    return True,0



class Handler(SimpleHTTPRequestHandler):
    def end_headers(self):
        self.send_header('X-Content-Type-Options','nosniff')
        self.send_header('X-Frame-Options','DENY')
        self.send_header('Referrer-Policy','strict-origin-when-cross-origin')
        self.send_header('Permissions-Policy','camera=(), microphone=(), geolocation=()')
        if urlsplit(self.path).path in {'/','/index.html','/status','/status.html'}:
            self.send_header('Cache-Control','no-store')
        self.send_header('Content-Security-Policy',"default-src 'self'; script-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net https://challenges.cloudflare.com; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' https://*.supabase.co https://challenges.cloudflare.com; frame-src 'self' https://challenges.cloudflare.com; form-action 'self' https://checkout.stripe.com; base-uri 'self'; frame-ancestors 'none'; object-src 'none'")
        super().end_headers()
    def send_json(self,status,payload):
        raw=json.dumps(payload,ensure_ascii=False).encode(); self.send_response(status); self.send_header('Content-Type','application/json; charset=utf-8'); self.send_header('Content-Length',str(len(raw))); self.send_header('Cache-Control','no-store'); self.end_headers(); self.wfile.write(raw)
    def rate_limit(self,route):
        client_ip=self.client_address[0]
        if TRUST_PROXY_HEADERS:
            forwarded=self.headers.get('X-Forwarded-For','')
            if forwarded.strip():
                client_ip=forwarded.split(',')[-1].strip() or client_ip
        allowed,retry=allow_request(client_ip,route)
        if not allowed:
            self.send_response(429)
            self.send_header('Retry-After',str(retry))
            self.send_header('Content-Length','0')
            self.end_headers()
            return False
        return True
    def read_json_body(self,path):
        try:
            length=int(self.headers.get('Content-Length','0'))
        except ValueError:
            raise ValueError('Invalid request size.')
        if length<0:
            raise ValueError('Invalid request size.')
        limits={
            '/api/public/bookings':32768,
            '/api/stripe/webhook':1024*1024,
            '/api/razorpay/webhook':1024*1024,
            '/api/analyze-file':MAX_REQUEST_BODY_BYTES,
        }
        limit=limits.get(path,1024*1024)
        if length>limit:
            self.send_json(413,{'error':'Request is larger than the allowed size.'})
            return None
        if length==0:
            return b''
        return self.rfile.read(length)
    def do_GET(self):
        path=self.path.split('?',1)[0]
        if path=='/status':
            self.path='/status.html'
            super().do_GET()
            return
        try:
            token=token_from(self.headers)
            if path=='/api/status':
                if not self.rate_limit('/api/status'):
                    return
                self.send_json(200,{'ok':True,**public_service_status()}); return
            if path=='/api/config':
                self.send_json(200,{'ok':True,'supabase_configured':bool(SUPABASE_URL and SUPABASE_KEY),'supabase_url':SUPABASE_URL,'supabase_publishable_key':SUPABASE_KEY,'model':MODEL,'gemini_configured':bool(API_KEY),'email_configured':EMAIL_CONFIGURED,'stripe_configured':STRIPE_CONFIGURED,'razorpay_configured':RAZORPAY_CONFIGURED,'turnstile_site_key':TURNSTILE_SITE_KEY,'turnstile_required':TURNSTILE_REQUIRED,'shared_rate_limit_configured':bool(SUPABASE_SERVER_KEY),'payment_provider':('razorpay' if RAZORPAY_CONFIGURED else ('stripe' if STRIPE_CONFIGURED else 'manual'))}); return
            if path=='/api/health':
                cloud=False; runs=local_runs()
                if token and SUPABASE_URL and SUPABASE_KEY:
                    cloud=True; runs=user_runs(token)
                self.send_json(200,{'ok':True,'cloud':cloud,'gemini':bool(API_KEY),'model':MODEL,'runs':len(runs),'shared_rate_limit':bool(SUPABASE_SERVER_KEY),'turnstile':bool(TURNSTILE_SECRET_KEY and TURNSTILE_SITE_KEY)}); return
            if path=='/api/customer/booking' and not self.rate_limit('/api/customer/booking'):
                return
            if path=='/api/customer/booking':
                qs=parse_qs(urlsplit(self.path).query)
                booking=get_customer_booking(qs.get('token',[''])[0])
                self.send_json(200,{'ok':True,'booking':booking}); return
            if path=='/api/public/service' and not self.rate_limit('/api/public/service'):
                return
            if path=='/api/public/service':
                qs=parse_qs(urlsplit(self.path).query)
                public_token=valid_public_token(qs.get('token',[''])[0])
                service=supa_public('rpc/ep_get_public_service',{'p_public_token':public_token})
                if not service: raise ValueError('This booking page is unavailable or disabled.')
                self.send_json(200,{'ok':True,'service':service}); return
            if path=='/api/support/tickets':
                require_cloud(token)
                self.send_json(200,{'ok':True,'tickets':user_support_tickets(token)}); return
            if path=='/api/feedback':
                require_cloud(token)
                self.send_json(200,{'ok':True,'feedback':list_user_product_feedback(token)}); return
            if path=='/api/admin/feedback':
                self.send_json(200,{'ok':True,'feedback':list_staff_product_feedback(token)}); return
            if path=='/api/admin/support/me':
                email=verify_support_staff(token)
                self.send_json(200,{'ok':True,'staff':True,'email':email}); return
            if path=='/api/admin/support/tickets':
                tickets=list_staff_support_tickets(token,parse_qs(urlsplit(self.path).query).get('q',[''])[0])
                self.send_json(200,{'ok':True,'tickets':tickets}); return
            if path=='/api/business-profile':
                require_cloud(token)
                self.send_json(200,{'ok':True,'profile':user_business_profile(token)}); return
            if path=='/api/booking/analytics':
                require_cloud(token)
                self.send_json(200,{'ok':True,'analytics':booking_analytics(token)}); return
            if path=='/api/workspace/members':
                self.send_json(200,{'ok':True,**list_workspace_members(token)}); return
            if path=='/api/audit':
                self.send_json(200,{'ok':True,**workspace_audit_log(token)}); return
            if path=='/api/data/export':
                payload=export_workspace_data(token)
                self.send_response(200)
                self.send_header('Content-Type','application/json; charset=utf-8')
                self.send_header('Content-Disposition','attachment; filename="easypilot-workspace-export.json"')
                self.send_header('Cache-Control','no-store')
                raw=json.dumps(payload,ensure_ascii=False,default=str).encode()
                self.send_header('Content-Length',str(len(raw)));self.end_headers();self.wfile.write(raw);return
            if path=='/api/services':
                require_cloud(token)
                self.send_json(200,{'ok':True,'services':user_services(token)}); return
            if path=='/api/bookings':
                require_cloud(token)
                self.send_json(200,{'ok':True,'bookings':user_bookings(token)}); return
            if path=='/api/templates': self.send_json(200,{'ok':True,'templates':TEMPLATES}); return
            if path=='/api/runs':
                data=user_runs(token) if token and SUPABASE_URL and SUPABASE_KEY else local_runs(); self.send_json(200,{'ok':True,'runs':data}); return
            if path=='/api/tasks':
                data=user_tasks(token) if token and SUPABASE_URL and SUPABASE_KEY else local_tasks(); self.send_json(200,{'ok':True,'tasks':data}); return
            super().do_GET()
        except PermissionError as e: self.send_json(401,{'error':str(e)})
        except ValueError as e: self.send_json(400,{'error':str(e)})
        except Exception as e: self.send_json(500,{'error':str(e)})
    def do_POST(self):
        path=self.path.split('?',1)[0]
        if path in RATE_LIMITS and not self.rate_limit(path):
            return
        allowed={'/api/analyze','/api/analyze-file','/api/approve','/api/tasks/toggle','/api/services','/api/bookings','/api/bookings/status','/api/services/public','/api/public/bookings','/api/customer/booking/manage','/api/stripe/webhook','/api/razorpay/webhook','/api/business-profile','/api/support/tickets','/api/admin/support/update','/api/workspace/invite','/api/workspace/member/update','/api/data/deletion-request','/api/feedback'}
        if path not in allowed: self.send_json(404,{'error':'Not found'}); return
        try:
            raw_body=self.read_json_body(path)
            if raw_body is None:
                return
            if path=='/api/razorpay/webhook':
                result=process_razorpay_webhook(raw_body,self.headers.get('X-Razorpay-Signature',''),
                                                self.headers.get('X-Razorpay-Event-Id',''))
                self.send_json(200,result); return
            if path=='/api/stripe/webhook':
                result=process_stripe_webhook(raw_body,self.headers.get('Stripe-Signature',''))
                self.send_json(200,result); return
            body=json.loads(raw_body.decode() or '{}'); token=token_from(self.headers)
            if path=='/api/support/tickets':
                require_cloud(token)
                ticket=create_support_ticket(body,token)
                self.send_json(201,{'ok':True,'ticket':ticket}); return
            if path=='/api/feedback':
                require_cloud(token)
                feedback=create_product_feedback(body,token)
                self.send_json(201,{'ok':True,'feedback':feedback}); return
            if path=='/api/admin/support/update':
                result=update_staff_support_ticket(body,token)
                self.send_json(200,{'ok':True,**result}); return
            if path=='/api/workspace/invite':
                member=invite_workspace_member(body,token)
                self.send_json(201,{'ok':True,'member':member}); return
            if path=='/api/workspace/member/update':
                member=update_workspace_member(body,token)
                self.send_json(200,{'ok':True,'member':member}); return
            if path=='/api/data/deletion-request':
                request=request_data_deletion(body,token)
                self.send_json(201,{'ok':True,'request':request}); return
            if path=='/api/business-profile':
                require_cloud(token)
                profile=save_business_profile(body,token)
                self.send_json(200,{'ok':True,'profile':profile}); return
            if path=='/api/public/bookings':
                remote_ip=self.client_address[0]
                if TRUST_PROXY_HEADERS:
                    forwarded=self.headers.get('X-Forwarded-For','')
                    if forwarded.strip():
                        remote_ip=forwarded.split(',')[-1].strip() or remote_ip
                result=create_public_booking(body,remote_ip)
                self.send_json(201,{'ok':True,**result}); return
            if path=='/api/customer/booking/manage':
                result=manage_customer_booking(body)
                self.send_json(200,{'ok':True,**result}); return
            if path in {'/api/services','/api/bookings','/api/bookings/status','/api/services/public'}:
                require_cloud(token)
                if path=='/api/services':
                    service=create_service(body,token)
                    self.send_json(201,{'ok':True,'service':service}); return
                if path=='/api/services/public':
                    try: service_id=int(body.get('service_id'))
                    except (TypeError,ValueError): raise ValueError('A valid service ID is required.')
                    enabled=bool(body.get('enabled'))
                    if enabled:
                        profile=user_business_profile(token)
                        if not profile.get('business_name') or not profile.get('privacy_policy_url'):
                            raise ValueError('Save your business name and an HTTPS privacy notice URL before enabling public bookings.')
                    rows=supa('ep_services?id=eq.'+str(service_id)+'&select=id,name,public_booking_enabled,public_token',token,'PATCH',
                              {'public_booking_enabled':enabled},{'Prefer':'return=representation'})
                    if not rows: raise RuntimeError('Service not found.')
                    self.send_json(200,{'ok':True,'service':rows[0]}); return
                if path=='/api/bookings':
                    booking=create_booking(body,token)
                    self.send_json(201,{'ok':True,'booking':booking}); return
                booking=update_booking_status(body,token)
                details=supa('ep_bookings?id=eq.'+str(booking.get('id'))+'&select=customer_email,starts_at,customer_name,service_id',token)
                if details and details[0].get('customer_email'):
                    svc=supa('ep_services?id=eq.'+str(details[0]['service_id'])+'&select=name',token)
                    send_booking_email(details[0]['customer_email'],'Booking '+booking.get('status','updated'),
                        'Your booking status is now '+booking.get('status','updated')+'.\nService: '+(svc[0]['name'] if svc else 'EasyPilot booking')+
                        '\nStart: '+str(details[0].get('starts_at','')))
                self.send_json(200,{'ok':True,'booking':booking}); return
            if path=='/api/approve':
                result=body.get('analysis') or {}; filename=str(body.get('filename','Pasted text'))
                if not result: raise RuntimeError('No analysis supplied for approval.')
                if token and SUPABASE_URL and SUPABASE_KEY:
                    rid=approve_cloud(result,filename,token); self.send_json(200,{'ok':True,'run_id':rid,'cloud':True}); return
                rid=local_approve(result,filename); self.send_json(200,{'ok':True,'run_id':rid,'cloud':False}); return
            if path=='/api/tasks/toggle':
                tid=int(body.get('task_id')); done=None
                if token and SUPABASE_URL and SUPABASE_KEY:
                    rows=supa(f'ep_tasks?id=eq.{tid}&select=done',token)
                    if not rows: raise RuntimeError('Task not found.')
                    done=not bool(rows[0]['done']); supa(f'ep_tasks?id=eq.{tid}',token,'PATCH',{'done':done},{'Prefer':'return=minimal'})
                else: done=local_toggle(tid)
                self.send_json(200,{'ok':True,'done':done}); return
            if path=='/api/analyze-file':
                filename=str(body.get('filename','uploaded_file')); raw=base64.b64decode(body.get('content_base64',''),validate=True); text=extract_file(filename,raw); result=analyze(text); self.send_json(200,{'ok':True,'analysis':result,'filename':filename,'extracted_chars':len(text)}); return
            text=str(body.get('text','')).strip();
            if not text: raise RuntimeError('No input text supplied.')
            self.send_json(200,{'ok':True,'analysis':analyze(text),'model':MODEL})
        except PermissionError as e: self.send_json(401,{'error':str(e)})
        except ValueError as e: self.send_json(400,{'error':str(e)})
        except Exception as e:
            print('[EasyPilot] Request failed on '+path+': '+str(e)[:500])
            self.send_json(500,{'error':str(e)[:500]})
    def log_message(self,fmt,*args):
        # Never log query strings; public booking tokens are carried there.
        clean_path=urlsplit(self.path).path
        print('[EasyPilot]',self.client_address[0],clean_path)



def payment_notification_worker():
    while True:
        try:
            notice=supa_admin('rpc/ep_claim_payment_notification','POST',{})
            if not isinstance(notice,dict) or not notice.get('id'):
                time.sleep(5)
                continue
            ok=send_booking_email(
                notice.get('to_email',''),
                notice.get('subject','EasyPilot booking update'),
                notice.get('body','')
            )
            supa_admin('rpc/ep_finish_payment_notification','POST',{
                'p_notification_id':int(notice['id']),
                'p_success':bool(ok),
                'p_error':None if ok else 'SMTP is not configured or delivery failed.'
            })
            if not ok:
                time.sleep(5)
        except Exception as e:
            print('[EasyPilot notification worker] Delivery processing failed:',str(e)[:300])
            time.sleep(10)


os.chdir(ROOT)
print(f'EasyPilot Customer v4 running on {HOST}:{PORT}')
print(f'Gemini configured: {bool(API_KEY)}')
print(f'Supabase configured: {bool(SUPABASE_URL and SUPABASE_KEY)}')
print(f'Email configured: {EMAIL_CONFIGURED}')
print(f'Stripe configured: {STRIPE_CONFIGURED}')
print('Open http://localhost:3000 in Chrome. Keep this terminal open.')
if __name__ == '__main__':
    if EMAIL_CONFIGURED and SUPABASE_SERVER_KEY:
        threading.Thread(target=payment_notification_worker, name='payment-email-outbox', daemon=True).start()
    ThreadingHTTPServer((HOST,PORT),Handler).serve_forever()
