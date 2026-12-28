"""PostgreSQL 17 migration integration tests, with a minimal simulated Auth
schema (not real Supabase Auth or Realtime). Only a disposable loopback DB.
The -- explicitly enabled -- fixture creates test roles, users and schema.
"""
import json, os, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4
import psycopg

if os.environ.get('POSTIT3K_TEST_DB')!='disposable':
    raise SystemExit('Set POSTIT3K_TEST_DB=disposable only for a fresh local PostgreSQL 17 instance.')
root=Path(__file__).resolve().parents[1]
def connect():
    return psycopg.connect(host='127.0.0.1',hostaddr='127.0.0.1',port=54322,dbname='postgres',user='postgres',connect_timeout=5,autocommit=True)
def scalar(c,sql,args=()):return c.execute(sql,args).fetchone()[0]
def require(test,message):
    if not test:raise AssertionError(message)
def claims(c,uid,anon):
    c.execute('set local role authenticated')
    c.execute("select set_config('request.jwt.claims',%s,true)",(json.dumps(dict(sub=str(uid),role='authenticated',is_anonymous=anon)),))
def as_user(uid,anon,sql,args=()):
    with connect() as c,c.transaction():
        claims(c,uid,anon)
        row=c.execute(sql,args).fetchone()
        return row[0] if row else None
def denied(uid,anon,sql,args=()):
    try:as_user(uid,anon,sql,args)
    except psycopg.errors.InsufficientPrivilege:return
    raise AssertionError('Expected explicit grant denial: '+sql)
owner,member,member2,other=uuid4(),uuid4(),uuid4(),uuid4()
with connect() as admin:
    require(scalar(admin,"select to_regnamespace('auth') is null and to_regnamespace('postit3k_private') is null"),'Existing application schema: refusing to run')
    admin.execute("""
      create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;
      create schema auth; grant usage on schema auth to anon,authenticated;
      create table auth.users(id uuid primary key,is_anonymous boolean not null);
      create function auth.jwt() returns jsonb language sql stable as $f$ select current_setting('request.jwt.claims',true)::jsonb $f$;
      create function auth.uid() returns uuid language sql stable as $f$ select (auth.jwt()->>'sub')::uuid $f$;
      create publication supabase_realtime;
    """)
    for f in sorted((root/'supabase/migrations').glob('*.sql')):
        with admin.transaction():admin.execute(f.read_text())
    for uid,anon in [(owner,False),(member,True),(member2,True),(other,False)]:
        admin.execute('insert into auth.users values(%s,%s)',(uid,anon))
    for uid in [owner,other]:admin.execute('insert into postit3k_private.facilitators(user_id) values(%s)',(uid,))
    def call(uid,anon,name,*args):
        return as_user(uid,anon,'select public.'+name+'('+','.join(['%s']*len(args))+')',args)
    r=call(owner,False,'postit_create_board','Synthetic hidden round','anonymous','hidden')
    rid,q=r['room_id'],r['question_id'];require(len(r['joining_code'])==6,'six digit room code')
    require(call(member,True,'postit_create_board','Denied','anonymous','moderated')['error']=='forbidden','guest create')
    for uid in (member,member2):require('room_id' in call(uid,True,'join_room',r['joining_code']),'join')
    require(call(other,False,'postit_host_state',rid)['error']=='forbidden','cross owner read')
    require(call(member,True,'postit_host_state',rid)['error']=='forbidden','guest owner read')
    denied(member,True,'select * from postit3k_private.votes')
    denied(member,True,'select submission_id from public.notes')
    require(call(owner,False,'postit_phase',rid,q,'prioritise')['error']=='reveal_or_new_question_required','hidden share')
    notes=[]
    for i in range(4):
        # Individual rate rows cleared by admin ONLY within disposable fixture.
        admin.execute("delete from postit3k_private.rate_limits where user_id=%s and action='submit'",(member,))
        sid=uuid4()
        receipt=call(member,True,'submit_response',rid,q,sid,'Fixture idea '+str(i),'yellow')
        require(receipt==call(member,True,'submit_response',rid,q,sid,'Fixture idea '+str(i),'yellow'),'identical receipt retry')
        notes.append(receipt['note_id'])
    require(call(member,True,'postit_guest_state',rid)['notes']==[],'held privacy')
    require(call(member,True,'postit_reveal',rid,q)['error']=='forbidden','unauthorised reveal')
    require(call(owner,False,'postit_reveal',rid,q,True)['revealed']==4,'atomic held reveal')
    require(len(call(member,True,'postit_guest_state',rid)['notes'])==4,'explicit reveal sharing')
    require(call(owner,False,'postit_phase',rid,q,'collect')['error']=='reveal_or_new_question_required','reveal final')
    require(call(owner,False,'postit_group',rid,q,'add','','Group A')['ok'],'create group')
    require(call(owner,False,'postit_group',rid,q,'move','Group A',None,notes[0])['ok'],'move note')
    require(call(member,True,'postit_group',rid,q,'add','','Bad')['error']=='forbidden','participant group edit')
    require(call(owner,False,'postit_phase',rid,q,'prioritise')['mode']=='prioritise','prioritise')
    ss=call(member,True,'postit_guest_state',rid)
    require(len(ss['notes'])==4 and any(n['group']=='Group A' for n in ss['notes']),'group visibility')
    require(all(n['votes'] is None and 'participant_id' not in n and 'submission_id' not in n for n in ss['notes']),'vote/identity privacy')
    for i in range(3):
        require(call(member,True,'postit_vote',rid,q,notes[i],True)['remaining']==2-i,'vote budget')
    require(call(member,True,'postit_vote',rid,q,notes[0],True)['remaining']==0,'idempotent vote')
    require(call(member,True,'postit_vote',rid,q,notes[3],True)['error']=='vote_limit','fourth vote denied')
    require(call(member,True,'postit_vote',rid,q,notes[0],False)['remaining']==1,'remove vote')
    require(call(member2,True,'postit_vote',rid,q,notes[0],True)['remaining']==2,'second member separate')
    require(call(owner,False,'postit_timer',rid,q,1)['ok'],'voting timer')
    time.sleep(1.2)
    require(call(member,True,'postit_vote',rid,q,notes[0],True)['error']=='voting_closed','voting deadline enforced')
    require(call(owner,False,'postit_phase',rid,q,'present')['mode']=='present','present')
    ss=call(member,True,'postit_guest_state',rid)
    require(sum(n['votes'] for n in ss['notes'])==3,'aggregate votes')
    require(call(member,True,'postit_vote',rid,q,notes[0],True)['error']=='voting_closed','closed voting')
    counts=call(owner,False,'postit_host_state',rid)
    require(counts['joined_count']==2 and counts['submission_count']==4 and counts['approved_count']==4,'aggregate facilitator counts')
    require('joined_count' not in call(member,True,'postit_guest_state',rid),'counts private')
    require(call(member,True,'postit_export_room',rid)['error']=='forbidden','guest export denial')
    require(call(other,False,'postit_export_room',rid)['error']=='forbidden','cross owner export denial')
    require(call(member,True,'postit_retained_rooms')['error']=='forbidden','guest archive denial')
    require(call(other,False,'postit_retained_rooms')==[],'archive owner scoping')
    require(call(owner,False,'postit_phase',rid,q,'organise')['mode']=='organise','return to organise')
    require(call(owner,False,'postit_group',rid,q,'add','','Group B')['ok'],'second group')
    require(call(owner,False,'postit_group',rid,q,'merge','Group A','Group B')['ok'],'atomic merge')
    require(any(n['group']=='Group B' for n in call(owner,False,'postit_export_room',rid)['rows']),'merged export')
    nextq=call(owner,False,'postit_next_question',rid,'Timed round','moderated')['question_id']
    require(call(owner,False,'postit_timer',rid,nextq,1)['ok'],'timer start')
    time.sleep(1.2)
    admin.execute("delete from postit3k_private.rate_limits where user_id=%s and action='submit'",(member,))
    require(call(member,True,'submit_response',rid,nextq,uuid4(),'Too late','yellow')['error']=='question_unavailable','server expiry blocks new submission')
    require(call(owner,False,'postit_collection',rid,nextq,True)['ok'],'explicit resume')
    admin.execute("delete from postit3k_private.rate_limits where user_id=%s and action='submit'",(member,))
    require('note_id' in call(member,True,'submit_response',rid,nextq,uuid4(),'After resume','yellow'),'new collection')
    require(call(member,True,'postit_guest_state',rid,q)['error']=='question_changed','stale question rejected')
    archived=call(owner,False,'postit_export_room',rid)
    require(len(archived['rows'])==4,'pending second round excluded from export')
    require(all('participant_id' not in n and 'submission_id' not in n for n in archived['rows']),'export identity minimisation')
    as_user(owner,False,"update public.rooms set status='closed' where id=%s returning id",(rid,))
    require(call(member,True,'postit_guest_state',rid)['error']=='room_unavailable','closed access')
    require(call(owner,False,'postit_host_state',rid)['error']=='forbidden','closed live state')
    require(len(call(owner,False,'postit_export_room',rid)['rows'])==4,'closed room archive')
    require(call(owner,False,'postit_retained_rooms')[0]['joining_code'] is None,'closed code hidden')
    print('PASS: migrations on disposable PostgreSQL 17; owner/guest access, private grants, hidden reveal, group scope, vote budget, receipt replay, timer expiry, question switch, closure.')

    # A realistic class of independently authenticated synthetic identities.
    # Separate connections and transactions exercise Postgres locking, not a
    # sequential mock. All writes stay inside this disposable CI database.
    students=[uuid4() for _ in range(31)]
    for uid in students:admin.execute('insert into auth.users values(%s,true)',(uid,))
    classroom=call(owner,False,'postit_create_board','Synthetic classroom','anonymous','hidden')
    cr,cq=classroom['room_id'],classroom['question_id']
    code=classroom['joining_code']
    require(as_user(owner,False,"update public.rooms set max_participants=30 where id=%s returning id",(cr,)) is not None,'class capacity')
    start=time.monotonic()
    with ThreadPoolExecutor(max_workers=16) as pool:
        joins=list(pool.map(lambda uid:call(uid,True,'join_room',code),students))
        admitted=[uid for uid,res in zip(students,joins) if 'room_id' in res]
        rejected=[res for res in joins if 'room_id' not in res]
        require(len(admitted)==30 and len(rejected)==1 and rejected[0]['error']=='room_unavailable','concurrent capacity')
        require(call(admitted[0],True,'join_room',code)['room_id']==cr,'existing member rejoins full room')
        def submit(uid):
            sid=uuid4()
            receipt=call(uid,True,'submit_response',cr,cq,sid,'Synthetic class idea '+str(uid),'yellow')
            require('note_id' in receipt,'class submit: '+str(receipt))
            require(call(uid,True,'submit_response',cr,cq,sid,'Synthetic class idea '+str(uid),'yellow')==receipt,'class receipt retry')
            return receipt['note_id']
        class_notes=list(pool.map(submit,admitted))
        require(len(set(class_notes))==30,'30 distinct submissions')
        hidden=list(pool.map(lambda uid:call(uid,True,'postit_guest_state',cr),admitted))
        require(all(h.get('notes')==[] for h in hidden),'hidden ideas on all devices')
        counts=call(owner,False,'postit_host_state',cr)
        require(counts['joined_count']==30 and counts['submission_count']==30 and counts['review_count']==30,'class counters')
        require(call(owner,False,'postit_reveal',cr,cq,True)['revealed']==30,'class simultaneous reveal')
        def snapshot(uid):
            return call(uid,True,'postit_guest_state',cr,cq,None,None,50)
        visible=list(pool.map(snapshot,admitted))
        require(all(len(v.get('notes',[]))==30 for v in visible),'all class devices see all revealed ideas')
        require(call(owner,False,'postit_phase',cr,cq,'prioritise')['mode']=='prioritise','class prioritise')
        # Four concurrent votes for each independent identity: exactly three
        # may succeed regardless of arrival order.
        ballots=[(uid,note) for uid in admitted for note in class_notes[:4]]
        results=list(pool.map(lambda item:call(item[0],True,'postit_vote',cr,cq,item[1],True),ballots))
        for offset in range(0,len(results),4):
            four=results[offset:offset+4]
            require(sum('remaining' in x for x in four)==3 and sum(x.get('error')=='vote_limit' for x in four)==1,'concurrent individual vote ceiling')
        require(call(owner,False,'postit_phase',cr,cq,'present')['mode']=='present','class present')
        totals=list(pool.map(snapshot,admitted))
        require(all(sum(n['votes'] for n in v['notes'])==90 for v in totals),'90 votes visible consistently')
        require(len(call(owner,False,'postit_export_room',cr)['rows'])==30,'class archive complete')
    duration=time.monotonic()-start
    # Let the actual server clock pass an authorised shortened room deadline.
    require(as_user(owner,False,"update public.rooms set expires_at=clock_timestamp()+interval '3 seconds' where id=%s returning id",(cr,)) is not None,'shorten class expiry')
    time.sleep(3.2)
    with ThreadPoolExecutor(max_workers=16) as pool:
        expired=list(pool.map(lambda uid:call(uid,True,'postit_guest_state',cr),admitted))
    require(all(v.get('error')=='room_unavailable' for v in expired),'all 30 lose access after expiry')
    require(call(admitted[0],True,'join_room',code)['error']=='room_unavailable','expired join rejected')
    require(call(admitted[0],True,'submit_response',cr,cq,uuid4(),'Late idea','yellow')['error']=='room_unavailable','expired submission rejected')
    require(call(admitted[0],True,'postit_vote',cr,cq,class_notes[0],True)['error']=='room_unavailable','expired vote rejected')
    require(call(owner,False,'postit_host_state',cr)['error']=='forbidden','expired owner live state rejected')
    require(len(call(owner,False,'postit_export_room',cr)['rows'])==30,'expired retained export remains available to owner')
    print(f'PASS: 30 concurrent class participants; 31st denied, 30 exact receipts, 30 revealed notes, 90 votes, capacity/expiry and retained export. Workload: {duration:.2f} seconds (CI database only).')

    # Planned rounds are persisted, owner-only and scoped to the room.
    planner=call(owner,False,'postit_create_planned_board','First prompt','anonymous','hidden',['Second prompt','Third prompt'])
    pr,p1=planner['room_id'],planner['question_id']
    require(call(member,True,'postit_create_planned_board','Forbidden','anonymous','hidden',[])['error']=='forbidden','guest planner denied')
    require(call(owner,False,'postit_create_planned_board','Invalid','anonymous','hidden',['   '])['error']=='invalid_plan','invalid plan rejected')
    ps=call(owner,False,'postit_host_state',pr)
    require(len(ps['rounds'])==3 and not ps['rounds'][0]['planned'] and all(x['planned'] for x in ps['rounds'][1:]),'ordered plan')
    p2,p3=[x['id'] for x in ps['rounds'][1:]]
    require(call(member,True,'join_room',planner['joining_code'])['room_id']==pr,'planned room join')
    require('rounds' not in call(member,True,'postit_guest_state',pr),'plan not exposed to guest')
    require(call(other,False,'postit_select_question',pr,p1,p2)['error']=='forbidden','cross-owner switch denial')
    require(call(member,True,'postit_select_question',pr,p1,p2)['error']=='forbidden','guest switch denial')
    require(call(owner,False,'postit_select_question',pr,p1,cq)['error']=='question_unavailable','cross-room target denial')
    admin.execute("delete from postit3k_private.rate_limits where user_id=%s and action='submit'",(member,))
    require(call(member,True,'submit_response',pr,p2,uuid4(),'Premature','yellow')['error']=='question_unavailable','planned question unavailable')
    admin.execute("delete from postit3k_private.rate_limits where user_id=%s and action='submit'",(member,))
    first=call(member,True,'submit_response',pr,p1,uuid4(),'First round idea','yellow')['note_id']
    require(call(owner,False,'postit_reveal',pr,p1,True)['revealed']==1,'planned first reveal')
    require(call(owner,False,'postit_phase',pr,p1,'prioritise')['mode']=='prioritise','first prioritise')
    require(call(member,True,'postit_vote',pr,p1,first,True)['remaining']==2,'first vote')
    require(call(owner,False,'postit_timer',pr,p1,60)['ok'],'timer before switch')
    require(call(owner,False,'postit_select_question',pr,p1,p2)['mode']=='collect','activate planned round')
    require(call(owner,False,'postit_select_question',pr,p1,p3)['error']=='question_changed','stale switch rejected')
    guest_state=call(member,True,'postit_guest_state',pr)
    require(guest_state['question']['id']==p2 and guest_state['notes']==[],'guest transition and isolation')
    require(call(member,True,'postit_vote',pr,p1,first,True)['error']=='room_unavailable','stale vote rejected')
    require(call(owner,False,'postit_append_question',pr,p2,'Fourth prompt','moderated').get('question_id'),'append without navigation')
    ps=call(owner,False,'postit_host_state',pr)
    require(len(ps['rounds'])==4 and ps['question']['id']==p2,'append keeps question active')
    require(call(owner,False,'postit_select_question',pr,p2,p1)['mode']=='organise','revisit starts in organise')
    ps=call(owner,False,'postit_host_state',pr)
    require(ps['question']['submission_status']=='closed' and ps['question']['timer_ends_at'] is None and ps['notes'][0]['votes']==1,'revisit preserves tally without timer/submissions')
    guest_state=call(member,True,'postit_guest_state',pr)
    require(guest_state['notes']==[] and not guest_state['show_responses'],'no implicit sharing')
    require(call(owner,False,'postit_phase',pr,p1,'present')['mode']=='present','explicit share')
    require(call(member,True,'postit_guest_state',pr)['notes'][0]['votes']==1,'revisited results preserved')
    require(call(owner,False,'postit_select_question',pr,p1,p3)['mode']=='collect','later planned round opens')
    require(call(owner,False,'postit_next_question',pr,'Ad hoc','moderated')['mode']=='collect','immediate new question legacy action')
    require(len(call(owner,False,'postit_host_state',pr)['rounds'])==5,'entire plan retained')
    require(len(call(owner,False,'postit_export_room',pr)['rows'])==1,'past question export')
    print('PASS: planned questions, participant isolation, owner-only switching, stale and cross-room denial, revisit preserves votes, explicit sharing and retained export.')
