// Official Supabase local stack, signed Auth JWTs + PostgREST + Realtime.
// No production keys, hosted URLs, real users, or deployment commands.
import { createClient } from '@supabase/supabase-js';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import assert from 'node:assert/strict';
import { setTimeout as sleep } from 'node:timers/promises';

if (process.env.CI !== 'true' || process.env.POSTIT3K_LOCAL_TEST !== 'disposable' || !process.env.POSTIT3K_LOCAL_DIR)
  throw new Error('Refusing to run outside explicitly disposable CI.');
const status = JSON.parse(execFileSync('supabase',['status','-o','json'],{cwd:process.env.POSTIT3K_LOCAL_DIR,encoding:'utf8',stdio:['ignore','pipe','ignore']}));
const base = new URL(status.API_URL);
assert(['localhost','127.0.0.1'].includes(base.hostname) && base.port==='54321' && base.protocol==='http:','Local API only');
const key=status.ANON_KEY||status.PUBLISHABLE_KEY;
assert(key,'Local public test key unavailable');
const api='http://127.0.0.1:'+base.port;
const make=()=>createClient(api,key,{auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false},realtime:{timeout:30000,params:{log_level:"info"},logger:(kind)=>{if(kind==="transport")console.log("Realtime transport event");}}});
const sql=statement=>execFileSync('psql',['-X','-h','127.0.0.1','-p','54322','-U','postgres','-d','postgres','-v','ON_ERROR_STOP=1','-Atc',statement],{env:{...process.env,PGPASSWORD:'postgres',PGCONNECT_TIMEOUT:'5'},encoding:'utf8'}).trim();
const uuid=id=>{assert(/^[0-9a-f-]{36}$/i.test(id));return "'"+id+"'::uuid"};
const verify=(r,label)=>{if(r.error)throw new Error(label+': '+(r.error.code||r.error.message));return r.data;};
const rpc=async(c,n,p={})=>verify(await c.rpc(n,p),n);
const permanent=async()=>{
  const c=make(),email='fixture-'+randomUUID()+'@example.com',password='Ci-only-'+randomUUID()+'-Aa1!';
  const d=verify(await c.auth.signUp({email,password}),'signup');
  assert(d.user && !d.user.is_anonymous,'permanent identity');
  // Real password sign-in rather than relying on signup session.
  await c.auth.signOut({scope:'local'});
  const s=verify(await c.auth.signInWithPassword({email,password}),'password login');
  assert(s.session && !s.user.is_anonymous);
  return {c,id:s.user.id};
};
const guest=async()=>{const c=make();const s=verify(await c.auth.signInAnonymously(),'anonymous login');assert(s.user.is_anonymous===true && s.session);return c};
const clients=[];
try {
  assert.equal(sql("select current_setting('server_version_num')::int/10000"),'17');
  assert.equal(sql("select count(*) from postit3k_private.facilitators"),'0','fresh fixture only');
  const owner=await permanent(),other=await permanent(),unenrolled=await permanent();
  const a=await guest(),b=await guest(),signedOut=make();clients.push(owner.c,other.c,unenrolled.c,a,b,signedOut);
  sql('insert into postit3k_private.facilitators(user_id) values('+uuid(owner.id)+'),('+uuid(other.id)+')');
  assert.equal((await rpc(unenrolled.c,'postit_create_planned_board',{p_text:'Denied',p_identity:'anonymous',p_display:'hidden',p_more:[]})).error,'forbidden');
  assert.equal((await rpc(a,'postit_create_planned_board',{p_text:'Denied',p_identity:'anonymous',p_display:'hidden',p_more:[]})).error,'forbidden');
  const privateProbe=await fetch(api+'/rest/v1/facilitators?select=*&limit=0',{headers:{apikey:key,Authorization:'Bearer '+(await a.auth.getSession()).data.session.access_token,'Accept-Profile':'postit3k_private'}});
  assert.equal(privateProbe.status,406);assert.equal((await privateProbe.json()).code,'PGRST106');
  const r=await rpc(owner.c,'postit_create_planned_board',{p_text:'Synthetic test',p_identity:'anonymous',p_display:'hidden',p_more:['Second round']});
  assert.match(r.joining_code,/^[0-9]{6}$/);
  const ctx={p_room:r.room_id,p_question:r.question_id};
  assert.equal((await rpc(other.c,'postit_host_state',{p_room:r.room_id})).error,'forbidden');
  assert.equal((await rpc(a,'postit_host_state',{p_room:r.room_id})).error,'forbidden');
  assert(signedOut.rpc && (await signedOut.rpc('join_room',{p_code:r.joining_code})).error,'unauthenticated RPC refused');
  for(const c of [a,b])assert.equal((await rpc(c,'join_room',{p_code:r.joining_code})).room_id,r.room_id);
  for(const c of [a,b,other.c]){
    const result=await c.from('notes').select('id,response_text').eq('room_id',r.room_id);
    assert(!result.error && result.data.length===0,'participant and other owner cannot read notes directly');
  }
  assert((await owner.c.from('notes').select('participant_id').eq('room_id',r.room_id)).error,'private column not granted');
  // A real access-token refresh must retain the anonymous identity and room membership.
  const refreshed=verify(await a.auth.refreshSession(),'token refresh');assert(refreshed.user.is_anonymous);
  assert.equal((await rpc(a,'postit_guest_state',{p_room:r.room_id})).room_id,r.room_id);
  const events={owner:[],other:[],guest:[]};
  async function subscribe(c,label){
    const session=(await c.auth.getSession()).data.session;
    await c.realtime.setAuth(session.access_token);
    const channel=c.channel('fixture-'+label+'-'+randomUUID()).on('postgres_changes',{event:'INSERT',schema:'public',table:'notes',filter:'room_id=eq.'+r.room_id},payload=>events[label].push(payload.new));
    await new Promise((resolve,reject)=>{
      const timeout=setTimeout(()=>reject(new Error(label+' subscription timeout')),35000);
      channel.subscribe((state,error)=>{
        if(state==='SUBSCRIBED'){clearTimeout(timeout);resolve();}
        else if(['CHANNEL_ERROR','TIMED_OUT','CLOSED'].includes(state)){clearTimeout(timeout);reject(new Error(label+' subscription: '+state+' ('+(error?.name||'no error type')+')'));}
      });
    });
  }
  // The three clients subscribe to the same room; only the owner should get data.
  console.log('PASS: authentication, refresh and PostgREST prechecks');
  // Start one channel at a time to avoid a cold tenant startup race.
  let realtimeFailure;
  try {
    await subscribe(owner.c,'owner');
    console.log('PASS: owner subscribed');
    await Promise.all([subscribe(other.c,'other'),subscribe(b,'guest')]);
  } catch (error) {
    realtimeFailure=error;
    console.error('Realtime connection failed; continuing separate RPC checks:',error.message);
  }
  const receipt=await rpc(a,'submit_response',{...ctx,p_submission:randomUUID(),p_text:'Disposable note',p_colour:'yellow'});
  assert(receipt.note_id);
  if (!realtimeFailure) {
    try {
      const deadline=Date.now()+20000;
      while(!events.owner.length && Date.now()<deadline)await sleep(200);
      assert.equal(events.owner.length,1,'actual owner Realtime INSERT received');
      const payload=events.owner[0];assert.equal(payload.response_text,'Disposable note');
      for(const col of ['participant_id','submission_id','user_id'])assert(!(col in payload),'private column in realtime payload: '+col);
      await sleep(1200);
      assert.equal(events.other.length,0,'other owner realtime isolation');assert.equal(events.guest.length,0,'guest realtime isolation');
      console.log('PASS: actual owner-only Realtime INSERT and private column isolation');
    } catch(error) { realtimeFailure=error; console.error('Realtime assertion failed; continuing separate RPC checks:',error.message); }
  }
  assert.deepEqual((await rpc(b,'postit_guest_state',{p_room:r.room_id})).notes,[],'held response private');
  assert.equal((await rpc(owner.c,'postit_reveal',{...ctx,p_share:true})).revealed,1);
  assert.equal((await rpc(b,'postit_guest_state',{p_room:r.room_id})).notes.length,1);
  assert.equal((await rpc(owner.c,'postit_phase',{...ctx,p_mode:'prioritise'})).mode,'prioritise');
  assert.equal((await rpc(b,'postit_vote',{...ctx,p_note:receipt.note_id,p_selected:true})).remaining,2);
  assert.equal((await rpc(owner.c,'postit_phase',{...ctx,p_mode:'present'})).mode,'present');
  assert.equal((await rpc(b,'postit_guest_state',{p_room:r.room_id})).notes[0].votes,1);
  const plan=await rpc(owner.c,'postit_host_state',{p_room:r.room_id});
  const q2=plan.rounds[1].id;assert(plan.rounds[1].planned);
  assert(!('rounds' in await rpc(b,'postit_guest_state',{p_room:r.room_id})));
  assert.equal((await rpc(owner.c,'postit_select_question',{p_room:r.room_id,p_current:r.question_id,p_target:q2})).mode,'collect');
  assert.equal((await rpc(b,'postit_guest_state',{p_room:r.room_id})).question.id,q2);
  assert.equal((await rpc(owner.c,'postit_select_question',{p_room:r.room_id,p_current:q2,p_target:r.question_id})).mode,'organise');
  assert.equal((await rpc(owner.c,'postit_export_room',{p_room:r.room_id})).rows[0].votes,1);
  const short=await owner.c.from('rooms').update({expires_at:new Date(Date.now()+4000).toISOString()}).eq('id',r.room_id).select('id').single();
  verify(short,'shorten synthetic expiry');await sleep(4500);
  assert.equal((await rpc(b,'postit_guest_state',{p_room:r.room_id})).error,'room_unavailable');
  assert.equal((await rpc(b,'join_room',{p_code:r.joining_code})).error,'room_unavailable');
  assert.equal((await rpc(b,'submit_response',{...ctx,p_submission:randomUUID(),p_text:'Expired',p_colour:'yellow'})).error,'room_unavailable');
  assert.equal((await rpc(owner.c,'postit_export_room',{p_room:r.room_id})).rows.length,1,'retention remains accessible');
  assert.equal(JSON.parse(sql("select postit3k_private.cleanup()")).rooms_removed,0,'cleanup retains fresh expired room');
  console.log('PASS: real local Auth, password/anonymous login and refresh, PostgREST private schema rejection, role isolation, moderation, vote, plan, expiry and retention.');
  if(realtimeFailure)throw realtimeFailure;
} finally {
  await Promise.allSettled(clients.map(c=>c.removeAllChannels()));
}
