import base64
import json
import math
import os
import re
import sqlite3
from datetime import datetime, timezone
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
    run=supa('ep_runs?select=id',token,'POST',{'filename':filename,'category':result.get('category',''),'customer':result.get('customer',''),'confidence':float(result.get('overall_confidence',0) or 0),'status':'Approved','summary':result.get('summary',''),'result_json':result}, {'Prefer':'return=representation'})
    if not run: raise RuntimeError('Supabase did not return the new run id.')
    rid=run[0]['id']
    tasks=[{'run_id':rid,'task':str(t.get('task','')),'priority':str(t.get('priority','Medium')),'owner':str(t.get('owner','Operations'))} for t in result.get('tasks',[]) if str(t.get('task','')).strip()]
    if tasks: supa('ep_tasks',token,'POST',tasks,{'Prefer':'return=minimal'})
    return rid


BOOKING_TYPES = {'appointment','reservation','event','rental','consultation','other'}
BOOKING_STATUSES = {'pending','confirmed','cancelled','completed'}

def require_cloud(token):
    if not token:
        raise PermissionError('Sign in to your EasyPilot workspace before managing bookings.')
    if not (SUPABASE_URL and SUPABASE_KEY):
        raise RuntimeError('Supabase is not configured.')

def user_services(token):
    return supa('ep_services?select=id,name,booking_type,description,duration_minutes,price,currency,capacity,is_active,created_at&order=name.asc', token)

def user_bookings(token):
    return supa('ep_bookings?select=id,service_id,customer_name,customer_email,customer_phone,starts_at,ends_at,quantity,price_total,status,notes,created_at,ep_services(name,booking_type,currency)&order=starts_at.desc&limit=500', token)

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
    if not math.isfinite(price) or price < 0 or price > 999999999:
        raise ValueError('Price must be a valid non-negative amount.')
    if not re.fullmatch(r'[A-Z]{3}', currency):
        raise ValueError('Currency must be a three-letter code, such as INR or USD.')
    rows = supa('ep_services?select=id,name,booking_type,description,duration_minutes,price,currency,capacity,is_active,created_at',
                token, 'POST',
                {'name':name,'booking_type':booking_type,'description':description,
                 'duration_minutes':duration,'price':price,'currency':currency,'capacity':capacity},
                {'Prefer':'return=representation'})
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


class Handler(SimpleHTTPRequestHandler):
    def send_json(self,status,payload):
        raw=json.dumps(payload,ensure_ascii=False).encode(); self.send_response(status); self.send_header('Content-Type','application/json; charset=utf-8'); self.send_header('Content-Length',str(len(raw))); self.send_header('Cache-Control','no-store'); self.end_headers(); self.wfile.write(raw)
    def do_GET(self):
        path=self.path.split('?',1)[0]
        try:
            token=token_from(self.headers)
            if path=='/api/config':
                self.send_json(200,{'ok':True,'supabase_configured':bool(SUPABASE_URL and SUPABASE_KEY),'supabase_url':SUPABASE_URL,'supabase_publishable_key':SUPABASE_KEY,'model':MODEL,'gemini_configured':bool(API_KEY)}); return
            if path=='/api/health':
                cloud=False; runs=local_runs()
                if token and SUPABASE_URL and SUPABASE_KEY:
                    cloud=True; runs=user_runs(token)
                self.send_json(200,{'ok':True,'cloud':cloud,'gemini':bool(API_KEY),'model':MODEL,'runs':len(runs)}); return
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
        except Exception as e: self.send_json(500,{'error':str(e)})
    def do_POST(self):
        path=self.path.split('?',1)[0]
        allowed={'/api/analyze','/api/analyze-file','/api/approve','/api/tasks/toggle','/api/services','/api/bookings','/api/bookings/status'}
        if path not in allowed: self.send_json(404,{'error':'Not found'}); return
        try:
            body=json.loads(self.rfile.read(int(self.headers.get('Content-Length','0'))).decode()); token=token_from(self.headers)
            if path in {'/api/services','/api/bookings','/api/bookings/status'}:
                require_cloud(token)
                if path=='/api/services':
                    service=create_service(body,token)
                    self.send_json(201,{'ok':True,'service':service}); return
                if path=='/api/bookings':
                    booking=create_booking(body,token)
                    self.send_json(201,{'ok':True,'booking':booking}); return
                booking=update_booking_status(body,token)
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
        except Exception as e: self.send_json(500,{'error':str(e)})
    def log_message(self,fmt,*args): print('[EasyPilot]',fmt%args)

os.chdir(ROOT)
print(f'EasyPilot Customer v4 running on {HOST}:{PORT}')
print(f'Gemini configured: {bool(API_KEY)}')
print(f'Supabase configured: {bool(SUPABASE_URL and SUPABASE_KEY)}')
print('Open http://localhost:3000 in Chrome. Keep this terminal open.')
ThreadingHTTPServer((HOST,PORT),Handler).serve_forever()
