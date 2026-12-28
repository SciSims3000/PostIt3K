"""Isolated Chromium regression. Uses a deliberately fake Supabase fixture.
No hosted calls, no real account or CAPTCHA, and no real database assertions.
Requires playwright + Chromium (CHROMIUM env may point to executable).
"""
import json, os, threading, time, uuid
from datetime import datetime, timedelta, timezone
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from pathlib import Path
from functools import partial
from playwright.sync_api import sync_playwright, expect

ROOT=Path(__file__).resolve().parents[1]
class Quiet(SimpleHTTPRequestHandler):
    def log_message(self,*args): pass
server=ThreadingHTTPServer(('127.0.0.1',0),partial(Quiet,directory=str(ROOT)))
threading.Thread(target=server.serve_forever,daemon=True).start()
URL=f'http://127.0.0.1:{server.server_port}/'
SDK=r"""
window.supabase={createClient:()=>{
 let session=null, callback=()=>{};
 const req=async(name,p={})=>{const r=await fetch('/_fixture',{method:'POST',body:JSON.stringify({name,p,session})});return r.json()};
 const auth={
  getSession:async()=>({data:{session}}),onAuthStateChange:cb=>{callback=cb;},
  signInWithPassword:async()=>{session={user:{id:'host',is_anonymous:false}};callback('SIGNED_IN',session);return {data:{session}}},
  signInAnonymously:async()=>{session={user:{id:crypto.randomUUID(),is_anonymous:true}};callback('SIGNED_IN',session);return {data:{session}}},
  signOut:async()=>{session=null;callback('SIGNED_OUT',null);return {error:null,data:null}}
 };
 function query(table){const p={table,filters:{}};let op='read';
  const q={select:()=>q,eq:(k,v)=>{p.filters[k]=v;return q},gt:()=>q,order:()=>q,limit:()=>q,
    update:x=>{op='update';p.patch=x;return q},single:()=>q,
    then:(ok,no)=>req(op,p).then(ok,no)};return q
 }
 return {auth,rpc:req,from:query,channel:()=>{const c={on:()=>c,subscribe:fn=>{setTimeout(()=>fn('SUBSCRIBED'),20);return c}};return c},removeChannel:async()=>{}}
}};
"""
CAPTCHA="window.turnstile={render:(_,o)=>{setTimeout(()=>o.callback('fixture-token'),10);return 1},reset:()=>{}};window.initCaptcha();"
QR="window.QRCode=function(el,o){el.textContent='fixture QR';el.dataset.url=o.text};QRCode.CorrectLevel={M:1};"
def stamp(delta=0):return (datetime.now(timezone.utc)+timedelta(seconds=delta)).isoformat()
class Fixture:
    def __init__(self):self.room=None;self.q=None;self.notes=[];self.members=set();self.votes={};self.receipts={};self.reject_next=False;self.lose_next=False;self.guest_expiry=None;self.guest_reads=0;self.rounds=[];self.saved={}
    def new_question(self,text,display,planned):
        q=dict(id=str(uuid.uuid4()),question_text=text,display_order=len(self.rounds),planned=planned,workflow_mode='collect',display_mode=display,submission_status='closed' if planned else 'open',timer_ends_at=None,board_groups=[],revealed_at=None)
        self.rounds.append(q);self.saved[q['id']]=([],{});return q
    def switch(self,target):
        self.q.update(submission_status='closed',timer_ends_at=None);self.q=target;self.notes,self.votes=self.saved[target['id']];self.room['shared']=False
        if target['planned']:target.update(planned=False,submission_status='open',workflow_mode='collect')
        else:target.update(submission_status='closed',workflow_mode='organise')
    def response(self,name,p,session):
        user=(session or {}).get('user',{});uid=user.get('id');host=uid=='host'
        def ok(data):return {'data':data,'error':None}
        def fail(e):return ok({'error':e})
        if name=='read':return ok([self.room] if host and self.room and self.room['status']=='open' else [])
        if name=='postit_retained_rooms':return ok([self.room] if host and self.room else [])
        if name=='postit_export_room':
            if not host or not self.room or p['p_room']!=self.room['id']:return fail('forbidden')
            return ok({'room_id':self.room['id'],'room':self.room['title'],'created_at':stamp(),'rows':[
                dict(round=1,question=self.q['question_text'],idea=n['response_text'],name=None,group=n['group'],colour=n['colour'],votes=sum(n['id'] in x for x in self.votes.values()),created_at=n['created_at']) for n in self.notes if n['moderation_status']=='approved']})
        if name=='postit_create_planned_board':
            if not host:return fail('forbidden')
            self.room=dict(id='room-test',room_id='room-test',joining_code='012345',title=p['p_text'],expires_at=stamp(3600),status='open',participation_mode=p['p_identity'])
            self.rounds=[];self.saved={};self.q=self.new_question(p['p_text'],p['p_display'],False);self.notes,self.votes=self.saved[self.q['id']];self.members=set()
            for t in p['p_more']:self.new_question(t,p['p_display'],True)
            return ok({'room_id':self.room['id']})
        if name=='join_room':
            if not self.room or p['p_code']!='012345' or self.room['status']!='open':return fail('room_unavailable')
            if self.room['participation_mode']=='named' and not p.get('p_display_name'):return fail('display_name_required_max_80')
            self.members.add(uid);return ok({'room_id':self.room['id']})
        if name=='update':
            if not host:return fail('forbidden')
            if p['table']=='rooms':self.room.update(p['patch'])
            else:
                for n in self.notes:
                    if n['id']==p['filters']['id']:n.update(p['patch'])
            return ok({'id':p['filters']['id']})
        if not self.room or self.room['status']!='open':return fail('room_unavailable')
        if name=='submit_response':
            if uid not in self.members:return fail('forbidden')
            if p['p_submission'] in self.receipts:return ok(self.receipts[p['p_submission']])
            if p['p_question']!=self.q['id'] or self.q['workflow_mode']!='collect':return fail('question_unavailable')
            n=dict(id=str(uuid.uuid4()),response_text=p['p_text'],colour=p['p_colour'],group='',created_at=stamp(),moderation_status='held' if self.q['display_mode']=='hidden' else 'pending')
            self.notes.append(n);r={'note_id':n['id']};self.receipts[p['p_submission']]=r
            if self.lose_next:
                self.lose_next=False;return {'data':None,'error':{'code':'network','message':'Fixture connection lost after receipt'}}
            return ok(r)
        if name in ('postit_host_state','postit_guest_state'):
            if name=='postit_host_state' and not host:return fail('forbidden')
            if name=='postit_guest_state' and uid not in self.members:return fail('room_unavailable')
            shared=self.room.get('shared',False) and self.q['display_mode']!='hidden'
            rows=[]
            for n in self.notes:
                if n['moderation_status']=='rejected' or (not host and (not shared or n['moderation_status']!='approved')):continue
                count=sum(n['id'] in x for x in self.votes.values())
                rows.append({**n,'votes':count if host or self.q['workflow_mode']=='present' else None,'voted':n['id'] in self.votes.get(uid,set())})
            if not host:self.guest_reads+=1
            return ok({**self.room,'expires_at':self.guest_expiry if not host and self.guest_expiry else self.room['expires_at'],'question':self.q,'notes':rows,'show_responses':shared,'remaining_votes':3-len(self.votes.get(uid,set())),'server_time':stamp(),**({'rounds':self.rounds,'joined_count':len(self.members),'submission_count':len(self.notes),'approved_count':sum(n['moderation_status']=='approved' for n in self.notes),'review_count':sum(n['moderation_status'] in ('held','pending') for n in self.notes)} if host else {})})
        if name=='postit_vote':
            if host or uid not in self.members or self.q['workflow_mode']!='prioritise':return fail('voting_closed')
            v=self.votes.setdefault(uid,set())
            if p['p_selected']:
                if len(v)>=3 and p['p_note'] not in v:return fail('vote_limit')
                v.add(p['p_note'])
            else:v.discard(p['p_note'])
            return ok({'remaining':3-len(v)})
        if not host:return fail('forbidden')
        if name=='postit_phase':
            self.q.update(workflow_mode=p['p_mode'],submission_status='open' if p['p_mode']=='collect' else 'closed',timer_ends_at=None);self.room['shared']=p['p_mode'] in ('prioritise','present')
        elif name=='postit_group':
            if p['p_action']=='add':self.q['board_groups'].append(p['p_new'])
            elif p['p_action']=='merge':
                for n in self.notes:
                    if n['group']==p['p_group']:n['group']=p['p_new']
                self.q['board_groups'].remove(p['p_group'])
            elif p['p_action']=='move':
                next(n for n in self.notes if n['id']==p['p_note'])['group']=p['p_group']
        elif name=='postit_collection':self.q.update(submission_status='open' if p['p_open'] else 'closed',timer_ends_at=None)
        elif name=='postit_timer':self.q['timer_ends_at']=stamp(p['p_seconds']) if p['p_seconds'] else None
        elif name=='postit_reveal':
            self.q.update(display_mode='live',workflow_mode='organise',submission_status='closed',revealed_at=stamp(),timer_ends_at=None);self.room['shared']=p.get('p_share',False)
            for n in self.notes:
                if n['moderation_status']=='held':n['moderation_status']='approved'
        elif name=='postit_append_question':
            target=self.new_question(p['p_text'],p['p_display'],True);return ok({'question_id':target['id']})
        elif name=='postit_select_question':
            target=next(x for x in self.rounds if x['id']==p['p_target']);self.switch(target);return ok({'question_id':self.q['id']})
        elif name=='postit_next_question':
            target=self.new_question(p['p_text'],p['p_display'],True);self.switch(target)
        else:raise AssertionError(name)
        return ok({'ok':True})
fixture=Fixture()
def route(r):
    url=r.request.url
    if url.endswith('/_fixture'):
        body=json.loads(r.request.post_data)
        r.fulfill(status=200,content_type='application/json',body=json.dumps(fixture.response(**body)))
    elif 'supabase-js' in url:r.fulfill(status=200,content_type='application/javascript',body=SDK)
    elif 'qrcodejs' in url:r.fulfill(status=200,content_type='application/javascript',body=QR)
    elif 'turnstile' in url:r.fulfill(status=200,content_type='application/javascript',body=CAPTCHA)
    elif url.startswith(URL):r.continue_()
    else:r.abort()
def check(p,selector,text,timeout=12000):expect(p.locator(selector)).to_contain_text(text,timeout=timeout)
def click(p,selector):p.locator(selector).click(timeout=12000)
def dialog(p,value=None):
    p.once('dialog',lambda d:d.accept(value) if value is not None else d.accept())
with sync_playwright() as playwright:
    browser=playwright.chromium.launch(**({'executable_path':os.environ['CHROMIUM']} if 'CHROMIUM' in os.environ else {}),args=['--no-sandbox'])
    contexts=[browser.new_context(viewport={'width':1280,'height':900}),browser.new_context(viewport={'width':390,'height':844})]
    errors=[]
    for c in contexts:c.route('**/*',route)
    host=contexts[0].new_page();guest=contexts[1].new_page()
    for p in (host,guest):p.on('pageerror',lambda e:errors.append(str(e)))
    host.goto(URL);guest.goto(URL)
    expect(guest.locator('#home')).to_be_visible();assert guest.evaluate('document.documentElement.scrollWidth <= innerWidth')
    click(guest,'#asGuest');guest.locator('#code').fill('1234');expect(guest.locator('#connect')).to_be_disabled();expect(guest.locator('#hostFields')).to_be_hidden();click(guest,'#backLocal');expect(guest.locator('#home')).to_be_visible()
    expect(host.locator('#home')).to_be_visible();expect(host.locator('#local')).to_be_hidden();expect(host.locator('#online')).to_be_hidden()
    # Legacy local board, two tabs in same browser context.
    click(host,'#openLocal');local=contexts[0].new_page();local.goto(URL);click(local,'#openLocal');click(local,'#guestTab');local.locator('#idea').fill('Legacy local note');click(local,'#submit')
    check(host,'#board','Legacy local note')
    local.close()
    click(host,'#liveBtn');expect(host.locator('#home')).to_be_visible();click(host,'#asGuest');expect(host.locator('#joinFields')).to_be_visible();expect(host.locator('#hostFields')).to_be_hidden();expect(host.locator('#connect')).to_be_disabled();click(host,'#backLocal');click(host,'#asHost');expect(host.locator('#hostFields')).to_be_visible();expect(host.locator('#joinFields')).to_be_hidden();host.locator('#mail').fill('fixture@example.invalid');host.locator('#pass').fill('fixture-password');click(host,'#connect')
    expect(host.locator('#roomSetup')).to_be_visible();host.locator('#activityTemplate').select_option('retrieval')
    expect(host.locator('#topic')).to_have_value('What can you recall about our last lesson without looking at your notes?')
    host.locator('#topic').fill('What should we investigate?');click(host,'#questionPlan summary');host.locator('#plannedQuestions').fill('What evidence supports our ideas?\nWhat could we improve?');click(host,'#sessionOptions summary');host.locator('#roundStyle').select_option('hidden');click(host,'#createLive')
    check(host,'#roundPosition','Question 1 of 3');check(host,'#joinNumber','012345');expect(host.locator('#qr')).to_have_attribute('data-url',URL+'?join=012345')
    guest.goto(URL+'?join=012345');expect(guest.locator('#home')).to_be_hidden();expect(guest.locator('#hostFields')).to_be_hidden();expect(guest.locator('#code')).to_have_value('012345');click(guest,'#connect');check(guest,'#topicText','What should we investigate?')
    # HTTP failure after server commit: exact receipt retry does not duplicate.
    fixture.lose_next=True;guest.locator('#reply').fill('<img src=x onerror=alert(1)>');click(guest,'#sendLive')
    check(guest,'#liveStatus','Fixture connection lost');expect(guest.locator('#sendLive')).to_have_text('Retry idea');click(guest,'#sendLive')
    check(guest,'#liveStatus','Idea received.');assert len(fixture.notes)==1
    check(host,'#joinedStat','1');check(host,'#submittedStat','1');check(host,'#reviewStat','1');
    check(host,'#review','<img src=x onerror=alert(1)>');assert host.locator('#review img').count()==0
    assert host.locator('#approved').inner_text().find('<img')==-1
    host.on('dialog',accept_reveal:=lambda d:d.accept());click(host,'#revealLive');check(host,'#approved','<img src=x onerror=alert(1)>')
    host.remove_listener('dialog',accept_reveal)
    check(host,'#screenPhase','Organise');check(guest,'#guestBoard','<img src=x onerror=alert(1)>')
    dialog(host,'Investigation');click(host,'#addLiveGroup');check(host,'#approved','Investigation')
    host.locator('#approved select').first.select_option('Investigation');check(host,'#approved','Investigation · 1')
    host.locator('#boardSize').select_option('large');expect(host.locator('#approved')).to_have_attribute('data-size','large')
    host.locator('#boardLayout').select_option('columns');expect(host.locator('#approved')).to_have_attribute('data-layout','columns')
    dialog(host,'Evidence');click(host,'#addLiveGroup');check(host,'#approved','Evidence')
    dialog(host);host.get_by_label('Merge Investigation into').select_option('Evidence');check(host,'#approved','Evidence · 1')
    dialog(host);click(host,'[data-phase=prioritise]');check(guest,'#guestBoard','<img src=x onerror=alert(1)>')
    click(guest,'#guestBoard button');check(guest,'#guestHint','2 of 3 votes')
    click(host,'#startTimer');expect(guest.locator('#guestTimer')).to_contain_text(':',timeout=12000)
    fixture.q['timer_ends_at']=stamp(-1);check(guest,'#guestTimer','Time is up');expect(guest.locator('#guestBoard button')).to_be_disabled()
    dialog(host);click(host,'[data-phase=present]');check(guest,'#guestBoard','1 votes')
    # New planned round uses the original room code. Revisit the first
    # round without reopening voting or automatically sharing its ideas.
    dialog(host);click(host,'#followingRound');check(host,'#roundPosition','Question 2 of 3')
    check(guest,'#topicText','What evidence supports our ideas?');expect(guest.locator('#reply')).to_be_visible();assert guest.locator('#guestBoard .note').count()==0
    guest.locator('#reply').fill('Independent second round idea');click(guest,'#sendLive');check(guest,'#liveStatus','Idea received.')
    check(host,'#review','Independent second round idea')
    # Append without ending collection.
    def add_dialog(d):d.accept('A fourth question') if d.type=='prompt' else d.accept()
    host.on('dialog',add_dialog);click(host,'#addPlanned');check(host,'#roundPosition','Question 2 of 4');host.remove_listener('dialog',add_dialog)
    dialog(host);click(host,'#previousRound');check(host,'#roundPosition','Question 1 of 4');check(host,'#screenPhase','Organise')
    check(host,'#approved','Evidence');check(guest,'#topicText','What should we investigate?');assert guest.locator('#guestBoard .note').count()==0
    dialog(host);click(host,'[data-phase=present]');check(guest,'#guestBoard','1 votes')
    # An approaching server-reported room expiry must clear the guest board
    # without waiting for another polling interval (fixture-only clock override).
    fixture.guest_expiry=stamp(3)
    reads=fixture.guest_reads
    guest.evaluate("window.dispatchEvent(new Event('focus'))")
    deadline=time.monotonic()+2
    while fixture.guest_reads==reads and time.monotonic()<deadline:guest.wait_for_timeout(50)
    assert fixture.guest_reads>reads,'Expiry snapshot was fetched'
    check(guest,'#liveStatus','Room expired.',timeout=4000)
    expect(guest.locator('#access')).to_be_visible()
    assert guest.locator('#guestBoard .note').count()==0
    fixture.guest_expiry=None
    click(guest,'#connect');check(guest,'#guestBoard','1 votes')
    # Leave/rejoin/resume on facilitator unchanged room, access fail-closed after closure.
    dialog(host);click(host,'#closeLive');check(host,'#liveStatus','Room ended.')
    host.locator('#resumeRooms input').check();dialog(host)
    with host.expect_download() as download:click(host,'#exportSelected')
    csv=Path(download.value.path()).read_text(encoding='utf-8-sig');assert 'Evidence' in csv and '<img src=x onerror=alert(1)>' in csv
    check(guest,'#liveStatus','Room unavailable',timeout=15000)
    assert guest.locator('#guestBoard .note').count()==0
    assert not errors,errors
    print('PASS: isolated legacy tab sync; QR leading zero; two-device mock join; receipt retry; XSS literal text; hidden reveal; grouping; voting; present; closure and stale-content clearing.')
    browser.close()
server.shutdown()
