/* PostIt3K v0.3.0 release candidate; keeps the existing local board intact.
   No service-role keys. Auth stays in this tab's session storage. */
(() => {
  'use strict';
  const CONFIG = {
    url: 'https://frqxdwiovtcqhrdmxgnz.supabase.co',
    key: 'sb_publishable_J5Td72FaHHIcPhlUHGHTWw_lD-oJOIo',
    captcha: '0x4AAAAAAGtE8FyBh_O1rpLD'
  };
  const PALETTE = {yellow:'#fff0a5',pink:'#ffd5e0',blue:'#d8eaff',green:'#d9f2ce',purple:'#e6dbff',orange:'#ffdfbd'};
  const TITLES = {collect:'Collect',organise:'Organise',prioritise:'Prioritise',present:'Present'};
  const HINTS = {collect:'Invite independent ideas. Review before they appear, or reveal a hidden round together.',
    organise:'Arrange approved ideas into groups. Submissions are paused.',
    prioritise:'Participants can select up to three different ideas. Totals remain hidden from participants until Present.',
    present:'Voting is closed. Results are ordered by votes within each group.'};
  let client, init, token='', widget, host=false, session=null, busy=false, room=null, snapshot=null,
    notes=[], pending=null, generation=0, refreshing=false, refreshAgain=false, subscription=null,
    pages=1, hasMore=false, clockOffset=0, lastPoll=0, healthy=false, qrCode='', signature='', lastQuestionId=null;
  const status=t=>$('liveStatus').textContent=t;
  const hint=t=>$('guestHint').textContent=t;
  const shown=id=>!$(id).hidden;
  const q=()=>snapshot?.question;
  const now=()=>Date.now()+clockOffset;
  const timeLeft=()=>q()?.timer_ends_at ? Math.max(0,Date.parse(q().timer_ends_at)-now()) : null;
  const collectionOpen=()=>healthy && q()?.workflow_mode==='collect' && q()?.submission_status==='open'
    && (timeLeft()===null || timeLeft()>0) && Date.parse(snapshot.expires_at)>now();
  const retryReady=()=>!!pending && pending.room===room && pending.text===$('reply').value.trim() && pending.colour===$('noteColour').value;
  const fmt=ms=>{const s=Math.max(0,Math.ceil(ms/1000));return Math.floor(s/60)+':'+String(s%60).padStart(2,'0')};
  const errorText=e=>({
    forbidden:'This account is not enrolled as a facilitator, or room access has been revoked.',
    room_unavailable:'Room unavailable, closed, expired or full.',
    question_unavailable:'This question is no longer accepting that action.',
    rate_limited:'Too many requests. Wait one minute before trying again.',
    display_name_required_max_80:'This room requires a display name (maximum 80 characters).',
    rejoin_with_name:'Rejoin this room with a display name.',
    vote_limit:'You have used all three votes. Remove a vote to choose another idea.',
    reveal_or_new_question_required:'Reveal the hidden round first, or start a new question to collect again.',
    question_changed:'The facilitator changed the active question.',
    invalid_group:'Choose a unique group name, up to 45 characters.',
    invalid_group_action:'Group unavailable or maximum group count reached.',
    voting_closed:'Voting has closed.',
    note_unavailable:'That idea is no longer available.',
    submission_conflict:'This submission ID is already in use. Start a new draft.',
    anonymous_session_required:'Join as a participant before submitting.',
    invalid_response:'Write an idea of 1–500 characters.',
    organise_required:'Switch to Organise to edit groups.',
    invalid_plan:'Enter up to 29 additional questions, each 1–2,000 characters.',
    question_limit:'This session has reached its 30-question limit.',
    export_limit:'This room has more than 5,000 approved ideas; no partial export was downloaded.'
  })[e.code||e.message] || (e.code==='PGRST202'?'The live database has not been upgraded to this release. Use the local board.':e.message||'Connection failed.');
  function serviceError(code,message){const e=new Error(message||code);e.code=code;return e}
  async function result(call) {
    const {data,error}=await call;
    if(error)throw serviceError(error.code||'network',error.message);
    if(data?.error)throw serviceError(data.error);
    return data;
  }
  const rpc=(name,params={})=>result(client.rpc(name,params));
  const update=(table,id,patch)=>result(client.from(table).update(patch).eq('id',id).select('id').single());
  const ctx=()=>({p_room:room,p_question:q()?.id});
  const loadScript=src=>new Promise((ok,no)=>{
    const script=document.createElement('script');script.src=src;script.onload=ok;script.onerror=()=>no(new Error('Live service unavailable. Reload or use the local board.'));document.head.append(script);
  });
  function setControls() {
    const compatible=session?.user && (host ? session.user.is_anonymous!==true : session.user.is_anonymous===true);
    const valid=host?(compatible||($('mail').value.trim()&&$('pass').value)):/^\d{6}$/.test($('code').value.trim());
    $('connect').disabled=busy||!client||(!compatible&&!token)||!valid;
    $('backLocal').disabled=$('changeAccount').disabled=busy;
    $('asHost').disabled=$('asGuest').disabled=busy;
    $('createLive').disabled=busy;
    $('sendLive').disabled=busy||(!collectionOpen()&&!retryReady())||snapshot?.name_required;
    $('sendLive').textContent=retryReady()?'Retry idea':'Send idea';
    $('noteColour').disabled=busy;
    const active=healthy&&!!q()&&!busy;
    for (const id of ['pauseLive','revealLive','startTimer','stopTimer','addLiveGroup','copyApproved','exportLive','nextRound','closeLive']) $(id).disabled=!active;
    for(const b of $('workflow').querySelectorAll('button')) b.disabled=!active||b.dataset.phase===q()?.workflow_mode||(q()?.revealed_at&&b.dataset.phase==='collect');
    $('pauseLive').disabled||=q()?.workflow_mode!=='collect'||!!q()?.revealed_at;
    $('startTimer').disabled||=q()?.workflow_mode!=='prioritise'&&(q()?.workflow_mode!=='collect'||q()?.submission_status!=='open'||!!q()?.revealed_at);
    $('stopTimer').disabled||=!q()?.timer_ends_at;
    $('addLiveGroup').disabled||=q()?.workflow_mode!=='organise';
    const rounds=snapshot?.rounds||[],index=rounds.findIndex(x=>x.id===q()?.id);
    $('previousRound').disabled=!active||index<=0;
    $('followingRound').disabled=!active||index<0||index>=rounds.length-1;
    $('roundSelect').disabled=!active;
    $('goRound').disabled=!active||!$('roundSelect').value||$('roundSelect').value===q()?.id;
    $('addPlanned').disabled=$('nextRound').disabled=!active||rounds.length>=30;
    $('moreIdeas').disabled=busy||refreshing||!healthy;
    for(const b of document.querySelectorAll('[data-board-action]')) b.disabled=busy||!healthy||b.dataset.locked==='true'||(!host&&q()?.workflow_mode==='prioritise'&&timeLeft()===0);
  }
  function role(h) {
    host=h;$('hostFields').hidden=!h;$('joinFields').hidden=h;
    const compatible=session?.user && (h?session.user.is_anonymous!==true:session.user.is_anonymous===true);
    $('accessTitle').textContent=h?'Facilitator sign-in':'Join a session';
    $('accessIntro').textContent=h?'Sign in with your enrolled PostIt3K facilitator account.':'Enter the six-digit code shown by your facilitator. No account needed.';
    $('connect').textContent=h?(compatible?'Continue as facilitator':'Sign in'):'Join session';
    $('hostFields').hidden=!h||compatible;
    $('changeAccount').hidden=!h||!compatible;
    setControls();
  }
  function swap(live) {
    $('home').hidden=true;$('local').hidden=live;$('online').hidden=!live;
    for(const id of ['guestTab','hostTab','liveBtn'])$(id).hidden=live;
  }
  function homeView() {
    $('pass').value='';$('home').hidden=false;$('local').hidden=$('online').hidden=true;
    for(const id of ['guestTab','hostTab','liveBtn'])$(id).hidden=true;
    status('');$('welcomeTitle').focus();
  }
  function clearBoard() {
    healthy=false;signature='';snapshot=null;notes=[];
    $('approved').replaceChildren();$('review').replaceChildren();$('guestBoard').replaceChildren();
    $('roundSelect').replaceChildren();$('roundPosition').textContent='Question';$('screenRound').textContent='';
    for(const id of ['joinedStat','submittedStat','reviewStat','approvedStat'])$(id).textContent='—';
    for(const id of ['liveTitle','topicText','hostTimer','guestTimer','approvedCount','pendingCount','screenPhase','guestPhase','joinNumber'])$(id).textContent='';
    $('qr').replaceChildren();qrCode='';$('moreIdeas').hidden=true;
    $('compose').hidden=true;$('revealLive').hidden=true;$('addLiveGroup').hidden=true;
    setControls();
  }
  function stopRoom() {
    generation++;room=null;lastQuestionId=null;pages=1;hasMore=false;pending=null;refreshAgain=false;lastPoll=0;
    if(subscription&&client)void client.removeChannel(subscription);
    subscription=null;clearBoard();$('hosting').hidden=true;$('sendBox').hidden=true;$('leave').hidden=true;
    $('reply').value='';$('guestName').value='';$('guestNameWrap').hidden=true;
  }
  function accessView() { $('access').hidden=false;$('roomSetup').hidden=true;$('leave').hidden=true;$('backLocal').hidden=false; }
  function showRoom(h) { $('access').hidden=true;$('roomSetup').hidden=true;$('hosting').hidden=!h;$('sendBox').hidden=h;$('leave').hidden=false;$('backLocal').hidden=true; }
  function resetCaptcha() {
    token='';if(widget!==undefined&&window.turnstile)try{turnstile.reset(widget)}catch{}setControls();
  }
  function tick() {
    if(!q())return;
    // Expiry is a privacy boundary, not merely a submission deadline. Clear
    // immediately on the server-adjusted clock instead of waiting for polling.
    if(Date.parse(snapshot.expires_at)<=now()){
      stopRoom();accessView();status('Room expired.');return;
    }
    const t=timeLeft();
    const label=t===null?'':t===0?'Time is up':fmt(t);
    $('hostTimer').textContent=$('guestTimer').textContent=label;
    if(!host&&t===0&&['collect','prioritise'].includes(q().workflow_mode))hint('Time is up. Wait for the facilitator.');
    if(!host&&q().workflow_mode==='prioritise')for(const b of $('guestBoard').querySelectorAll('button[data-board-action]'))b.disabled=busy||!healthy||t===0||b.dataset.locked==='true';
    if(host)$('pauseLive').textContent=collectionOpen()?'Pause submissions':'Resume submissions';
    setControls();
  }
  async function initialise() {
    if(init)return init;
    init=(async()=>{
      status('Loading live services…');
      // QR is optional; the room code and copyable link remain available.
      loadScript('https://cdn.jsdelivr.net/npm/qrcodejs@1.0.0/qrcode.min.js').then(drawQR).catch(()=>{});
      await loadScript('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.49.4/dist/umd/supabase.js');
      client=supabase.createClient(CONFIG.url,CONFIG.key,{auth:{storage:sessionStorage,storageKey:'postit3k-live-v03',persistSession:true,autoRefreshToken:true,detectSessionInUrl:false}});
      const res=await client.auth.getSession();session=res.data.session;
      client.auth.onAuthStateChange((event,s)=>{
        session=s;
        if(event==='SIGNED_OUT'){stopRoom();accessView();status('Signed out.');}
        if(!room&&shown('access'))role(host);
        setControls();
      });
      window.initCaptcha=()=>{widget=turnstile.render('#captcha',{sitekey:CONFIG.captcha,
        callback:t=>{token=t;setControls();$('captchaStatus').textContent='Security check complete.';},
        'expired-callback':()=>{token='';setControls();$('captchaStatus').textContent='Security check expired. Please try again.';},
        'error-callback':()=>{token='';setControls();$('captchaStatus').textContent='Security check failed. Reload or use the local board.';}})};
      status('');role(host);
      $('captchaStatus').textContent='Complete the security check.';
      await loadScript('https://challenges.cloudflare.com/turnstile/v0/api.js?onload=initCaptcha&render=explicit');
    })();
    try{await init}catch(e){init=null;status(errorText(e));throw e}
  }
  async function run(fn) {
    if(busy)return;
    busy=true;setControls();
    try {await fn();}
    catch(e){status(errorText(e));}
    finally{busy=false;setControls();if(refreshAgain)void refresh();}
  }
  async function openRoute(h) {
    if(room&&host!==h){
      if(!confirm('Leave the current room open and switch roles?'))return;
      stopRoom();
    }
    swap(true);
    if(room){showRoom(host);await refresh();return;}
    accessView();status('');$('pass').value='';role(h);
    $('guestNameWrap').hidden=true;
    $('accessTitle').focus();
    try{await initialise()}catch{}
  }
  $('asHost').onclick=()=>openRoute(true);
  $('asGuest').onclick=()=>openRoute(false);
  $('openLocal').onclick=()=>{swap(false);render();};
  $('backLocal').onclick=()=>{if(!room)homeView();};
  $('liveBtn').onclick=homeView;
  for(const id of ['code','mail','pass'])$(id).addEventListener('input',setControls);
  for(const id of ['code','mail','pass','guestName'])$(id).addEventListener('keydown',e=>{
    if(e.key==='Enter'&&!$('connect').disabled){e.preventDefault();$('connect').click();}
  });
  async function authenticate() {
    const same=session?.user && (host? session.user.is_anonymous!==true : session.user.is_anonymous===true);
    if(same)return;
    if(!token)throw new Error('Complete the security check.');
    if(session){await result(client.auth.signOut({scope:'local'}));session=null;}
    const options={captchaToken:token};
    try {
      const data=await result(host
        ?client.auth.signInWithPassword({email:$('mail').value.trim(),password:$('pass').value,options})
        :client.auth.signInAnonymously({options}));
      session=data.session;
      if(!session?.user || (host?session.user.is_anonymous===true:session.user.is_anonymous!==true))throw new Error('Unexpected authentication role.');
    } finally{$('pass').value='';resetCaptcha();}
  }
  const TEMPLATES={
    retrieval:['What can you recall about our last lesson without looking at your notes?','hidden'],
    inquiry:['What could we investigate, and what evidence would help us answer the question?','moderated'],
    feedback:['What did you learn today, and what is one question you still have?','moderated'],
    staff:['What is one priority we should address, and why?','hidden'],
    improve:['What worked, what did not, and what could we improve next time?','moderated']
  };
  $('activityTemplate').onchange=()=>{
    const t=TEMPLATES[$('activityTemplate').value];if(!t)return;
    if($('topic').value.trim()&&!confirm('Replace the current question with this editable template?')){$('activityTemplate').value='';return;}
    $('topic').value=t[0];$('roundStyle').value=t[1];
  };
  $('boardSize').onchange=()=>$('approved').dataset.size=$('boardSize').value;
  $('boardLayout').onchange=()=>$('approved').dataset.layout=$('boardLayout').value;
  async function roomList() {
    $('resumeRooms').replaceChildren();$('exportSelected').hidden=true;
    const rows=await rpc('postit_retained_rooms');
    if(!rows.length)return;
    $('resumeRooms').append(node('h3','','Recent sessions (up to 20)'));
    for(const r of rows){
      const row=node('div','archive-row'),cb=node('input'),label=node('label');
      cb.type='checkbox';cb.value=r.id;cb.id='archive-'+r.id;label.htmlFor=cb.id;
      label.textContent=r.title+' · '+(r.status==='open'?'Open · '+r.joining_code:'Closed / expired');
      row.append(cb,label);
      if(r.status==='open')row.append(btn('Resume',()=>run(()=>enter(r.id,true))));
      $('resumeRooms').append(row);
    }
    $('exportSelected').hidden=false;
  }
  $('exportSelected').onclick=()=>run(async()=>{
    const ids=[...$('resumeRooms').querySelectorAll('input:checked')].map(x=>x.value);
    if(!ids.length)throw new Error('Select at least one session.');
    await exportRooms(ids);
  });
  $('connect').onclick=()=>run(async()=>{
    if(host&&(!session?.user||session.user.is_anonymous===true)&&(!$('mail').value.trim()||!$('pass').value))throw new Error('Enter your facilitator email and password.');
    const code=$('code').value.trim();
    if(!host&&!/^\d{6}$/.test(code))throw new Error('Enter exactly six digits.');
    status('Connecting…');await authenticate();
    if(host){await roomList();$('access').hidden=true;$('roomSetup').hidden=false;status('Signed in.');$('topic').focus();return;}
    let joined;
    try{joined=await rpc('join_room',{p_code:code,p_display_name:$('guestName').value.trim()||null});}
    catch(e){if(e.code==='display_name_required_max_80'){$('guestNameWrap').hidden=false;$('guestName').focus();}throw e;}
    await enter(joined.room_id,false);
  });
  $('createLive').onclick=()=>run(async()=>{
    const text=$('topic').value.trim();if(!text||text.length>2000)throw new Error('Enter a question up to 2,000 characters.');
    const more=$('plannedQuestions').value.split(/\r?\n/).map(t=>t.trim()).filter(Boolean);
    if(more.length>29||more.some(t=>t.length>2000))throw serviceError('invalid_plan');
    const r=await rpc('postit_create_planned_board',{p_text:text,p_identity:$('liveIdentity').value,p_display:$('roundStyle').value,p_more:more});
    $('plannedQuestions').value='';await enter(r.room_id,true);
  });
  $('signOut').onclick=$('changeAccount').onclick=()=>run(async()=>{await result(client.auth.signOut({scope:'local'}));stopRoom();accessView();resetCaptcha();role(host);status('Signed out.');});
  async function enter(id,h) {
    stopRoom();host=h;room=id;showRoom(h);status('Loading room…');
    if(h)subscribe(id);
    await refresh(true);
  }
  function subscribe(id) {
    const g=generation;
    subscription=client.channel('postit-room-'+crypto.randomUUID())
      .on('postgres_changes',{event:'INSERT',schema:'public',table:'notes',filter:'room_id=eq.'+id},()=>{if(g===generation)queueRefresh()})
      .on('postgres_changes',{event:'UPDATE',schema:'public',table:'notes',filter:'room_id=eq.'+id},()=>{if(g===generation)queueRefresh()})
      .subscribe(s=>{if(g===generation&&s==='SUBSCRIBED')queueRefresh()});
    // Realtime is an invalidation hint only. Authoritative polling remains
    // necessary for missed events, private votes/groups, deletion and expiry.
  }
  function queueRefresh(){refreshAgain=true;if(!busy&&!refreshing)void refresh();}
  async function fetchSnapshot(id,h,maxPages) {
    const limit=h?200:50,fn=h?'postit_host_state':'postit_guest_state';
    const base=await rpc(fn,{p_room:id,p_limit:limit});
    const combined=[...(base.notes||[])];
    let batch=base.notes||[],more=batch.length===limit;
    for(let i=1;i<maxPages&&more&&base.question?.id;i++){
      const tail=batch.at(-1);
      const next=await rpc(fn,{p_room:id,p_question:base.question.id,p_before:tail.created_at,p_before_id:tail.id,p_limit:limit});
      if(next.question?.id!==base.question.id || next.question?.workflow_mode!==base.question.workflow_mode ||
        next.show_responses!==base.show_responses || next.participation_mode!==base.participation_mode || next.name_required!==base.name_required || next.question?.display_mode!==base.question.display_mode)throw serviceError('question_changed');
      batch=next.notes||[];combined.push(...batch);more=batch.length===limit;
    }
    return {base,combined:[...new Map(combined.map(n=>[n.id,n])).values()],more};
  }
  async function refresh(force=false) {
    if(!room||$('online').hidden)return;
    if(refreshing||(!force&&busy)){refreshAgain=true;return;}
    refreshing=true;refreshAgain=false;const g=generation,id=room,h=host;lastPoll=Date.now();
    try {
      const before=Date.now();
      const {base,combined,more}=await fetchSnapshot(id,h,h?5:pages);
      if(g!==generation||id!==room||$('online').hidden||document.hidden)return;
      if(!base.question?.id)throw new Error('No active question. Wait for the facilitator.');
      clockOffset=Date.parse(base.server_time)-(before+Date.now())/2;
      if(!Number.isFinite(clockOffset))clockOffset=0;
      if(Date.parse(base.expires_at)<=now())throw serviceError('room_unavailable');
      if(!h&&base.name_required){stopRoom();accessView();$('guestNameWrap').hidden=false;status('This room now requires a name. Rejoin with your display name.');return;}
      const changed=lastQuestionId && lastQuestionId!==base.question.id;lastQuestionId=base.question.id;
      if(changed&&!h){
        pages=1;
        if(pending){hint('New question. Your previous submission may need confirmation. Retry or discard it before writing another.');}
        else{$('reply').value='';hint('New question.');}
      }
      snapshot=base;notes=combined;hasMore=more;healthy=true;
      if(h)renderHost();else renderGuest();
      if(changed&&!h)status('The facilitator opened a new question.');
      else if($('liveStatus').textContent.startsWith('Loading')||$('liveStatus').textContent.startsWith('Refresh failed'))status(h?'Live room connected.':'Joined room.');
      if(h&&more)status('Showing the first 1,000 current ideas. Export and organise this subset only.');
    }catch(e){
      if(g!==generation)return;
      clearBoard();if(!h&&pending)$('compose').hidden=false;status('Refresh failed: '+errorText(e));
      if(['forbidden','room_unavailable','anonymous_session_required','PGRST202'].includes(e.code)){stopRoom();accessView();}
    }finally{
      refreshing=false;setControls();
      if(refreshAgain&&!busy&&room&&g===generation){refreshAgain=false;setTimeout(()=>void refresh(),250);}
    }
  }
  function drawQR() {
    if(!host||!healthy||!snapshot?.joining_code)return;
    const code=snapshot.joining_code;
    $('joinNumber').textContent=code;
    if(qrCode===code)return;$('qr').replaceChildren();
    if(window.QRCode)try{new QRCode($('qr'),{text:joinLink(code),width:150,height:150,correctLevel:QRCode.CorrectLevel.M});qrCode=code;}catch{}
  }
  function joinLink(code){const url=new URL(location.pathname,location.origin);url.searchParams.set('join',code);return url.href;}
  $('copyJoin').onclick=()=>run(async()=>{if(!healthy)return;try{await navigator.clipboard.writeText(joinLink(snapshot.joining_code));status('Join link copied.');}catch{prompt('Copy this join link',joinLink(snapshot.joining_code));}});
  function boardAction(label,fn,locked=false){const b=btn(label,()=>run(fn));b.dataset.boardAction='true';b.dataset.locked=String(locked);b.disabled=locked||busy||!healthy;return b;}
  function groupAction(action,group,newName=null,note=null){return rpc('postit_group',{...ctx(),p_action:action,p_group:group,p_new:newName,p_note:note}).then(()=>refresh(true));}
  function makeCard(n,privateReview=false) {
    const card=node('article','note');card.style.background=PALETTE[n.colour]||PALETTE.yellow;
    card.append(node('div','idea-text',n.response_text));
    if(n.display_name)card.append(node('small','attribution',n.display_name));
    if(privateReview){
      const actions=node('div','row');
      if(n.moderation_status==='pending')actions.append(boardAction('Approve',async()=>{await update('notes',n.id,{moderation_status:'approved'});await refresh(true);}));
      actions.append(boardAction('Reject',async()=>{await update('notes',n.id,{moderation_status:'rejected'});await refresh(true);}));
      if(n.moderation_status==='held')card.append(node('small','','Held until reveal'));
      card.append(actions);return card;
    }
    const phase=q()?.workflow_mode;
    if(host){
      const controls=node('div','row board-edit');
      if(phase==='prioritise'||phase==='present')card.append(node('strong','vote-count',String(n.votes||0)+' votes'));
      if(phase==='organise'){
        card.draggable=true;card.ondragstart=e=>{e.dataTransfer.setData('text/plain',n.id);e.dataTransfer.effectAllowed='move'};
        const select=node('select','group-choice');select.setAttribute('aria-label','Move idea to group');
        for(const group of ['',...(q().board_groups||[])])select.add(new Option(group||'Ungrouped',group));
        select.value=n.group||'';select.onchange=()=>run(()=>groupAction('move',select.value,null,n.id));controls.append(select);
      }
      controls.append(boardAction('Reject',async()=>{if(confirm('Remove this approved idea from the board?')){await update('notes',n.id,{moderation_status:'rejected'});await refresh(true);}}));
      card.append(controls);
    }else if(phase==='prioritise'){
      const b=boardAction(n.voted?'✓ Voted — remove':'Vote',async()=>{
        await rpc('postit_vote',{...ctx(),p_note:n.id,p_selected:!n.voted});await refresh(true);
      },!n.voted&&snapshot.remaining_votes===0);
      b.classList.toggle('selected-vote',!!n.voted);b.setAttribute('aria-pressed',String(!!n.voted));card.append(b);
    }else if(phase==='present')card.append(node('strong','vote-count',String(n.votes||0)+' votes'));
    return card;
  }
  function drawLanes(target,items) {
    const groups=['',...(q()?.board_groups||[])],phase=q()?.workflow_mode;
    target.replaceChildren();target.classList.toggle('lanes',groups.length>1);
    if(!items.length&&groups.length===1){target.append(node('div','hint','No visible ideas yet.'));return;}
    for(const group of groups){
      const lane=node('div',groups.length>1?'lane':'');
      const list=items.filter(n=>(n.group||'')===group||(!group&&!groups.includes(n.group||'')));
      list.sort((a,b)=>phase==='present'?(b.votes||0)-(a.votes||0)||a.id.localeCompare(b.id):a.created_at.localeCompare(b.created_at)||a.id.localeCompare(b.id));
      if(groups.length>1){
        const heading=node('div','row');heading.append(node('h3','grow',(group||'Ungrouped')+' · '+list.length));
        if(host&&phase==='organise'&&group){
          const edit=node('div','row board-edit');edit.append(boardAction('Rename',async()=>{const n=prompt('Group name',group)?.trim();if(n&&n!==group)await groupAction('rename',group,n);}),boardAction('Dissolve',async()=>{if(confirm('Return these ideas to Ungrouped?'))await groupAction('remove',group);}));
          if(groups.length>2){const sel=node('select','merge-choice');sel.setAttribute('aria-label','Merge '+group+' into');sel.add(new Option('Merge into…',''));for(const dest of groups.filter(x=>x&&x!==group))sel.add(new Option(dest,dest));sel.onchange=()=>{const dest=sel.value;sel.value='';if(dest&&confirm('Merge '+group+' into '+dest+'?'))void run(()=>groupAction('merge',group,dest));};edit.append(sel);}
          heading.append(edit);
        }lane.append(heading);
        if(host&&phase==='organise'){
          lane.ondragover=e=>{e.preventDefault();lane.classList.add('over')};lane.ondragleave=e=>{if(!lane.contains(e.relatedTarget))lane.classList.remove('over')};
          lane.ondrop=e=>{e.preventDefault();lane.classList.remove('over');const id=e.dataTransfer.getData('text/plain');if(items.some(n=>n.id===id))void run(()=>groupAction('move',group,null,id));};
        }
      }
      const cards=node('div','cards');if(!list.length)cards.append(node('div','hint','No ideas in this group.'));else for(const n of list)cards.append(makeCard(n));
      lane.append(cards);target.append(lane);
    }
  }
  function renderRounds(){
    const rounds=snapshot.rounds||[],index=rounds.findIndex(x=>x.id===q()?.id),sel=$('roundSelect');
    const sig=JSON.stringify(rounds);
    if(sel.dataset.signature!==sig||!sel.options.length){
      const before=sel.value;sel.replaceChildren();
      for(const [i,r] of rounds.entries())sel.add(new Option((i+1)+'. '+r.question_text+(r.planned?' (planned)':''),r.id));
      sel.dataset.signature=sig;sel.value=rounds.some(r=>r.id===before)?before:q()?.id;
    }
    if(sel.dataset.active!==q()?.id){sel.dataset.active=q()?.id;sel.value=q()?.id;}
    $('roundPosition').textContent=$('screenRound').textContent=index>=0?'Question '+(index+1)+' of '+rounds.length:'Question';
  }
  function renderHost(){
    renderRounds();
    const question=q(),phase=question.workflow_mode,approved=notes.filter(n=>n.moderation_status==='approved'&&question.display_mode!=='hidden');
    const waiting=notes.filter(n=>['pending','held'].includes(n.moderation_status));
    $('liveTitle').textContent=question.question_text;$('screenPhase').textContent=TITLES[phase];
    $('phaseHint').textContent=HINTS[phase];
    for(const [id,key] of [['joinedStat','joined_count'],['submittedStat','submission_count'],['reviewStat','review_count'],['approvedStat','approved_count']])$(id).textContent=Number.isInteger(snapshot[key])?String(snapshot[key]):'—';$('approvedCount').textContent=approved.length+' visible ideas'+(hasMore?' (first 1,000)':'');
    $('pendingCount').textContent=waiting.length+' awaiting review · '+approved.length+' visible';
    $('revealLive').hidden=question.display_mode!=='hidden';$('addLiveGroup').hidden=phase!=='organise';
    $('pauseLive').hidden=phase!=='collect';$('startTimer').hidden=$('stopTimer').hidden=$('timerMinutes').hidden=$('timerLabel').hidden=!['collect','prioritise'].includes(phase);
    for(const b of $('workflow').querySelectorAll('button'))b.setAttribute('aria-pressed',String(b.dataset.phase===phase));
    drawQR();
    const sig=JSON.stringify([question.id,phase,question.display_mode,question.board_groups,notes]);
    if(sig!==signature){signature=sig;drawLanes($('approved'),approved);$('review').replaceChildren(...waiting.map(n=>makeCard(n,true)));}
    tick();
  }
  function renderGuest(){
    const question=q(),phase=question.workflow_mode;
    $('topicText').textContent=question.question_text;$('guestPhase').textContent=TITLES[phase];
    $('compose').hidden=!collectionOpen()&&!pending;
    $('moreIdeas').hidden=!hasMore||pages>=10||!snapshot.show_responses;
    if(pending&&!collectionOpen() || pending&&pending.question!==question.id){
      // Do not send a prior unanswered draft into a different question.
      $('compose').hidden=false;
      hint('Previous submission not confirmed. Retry the original idea to check its receipt. Edit only when starting a new submission.');
    }else if(phase==='prioritise')hint(snapshot.remaining_votes+' of 3 votes remaining. Tap a voted idea to remove your vote.');
    else if(phase==='present')hint('Voting has closed. Here are the results.');
    else if(question.display_mode==='hidden')hint('Ideas remain hidden until the facilitator reveals them.');
    else if(collectionOpen())hint('Your idea goes to the facilitator for review.');
    else hint('Wait for the facilitator.');
    const sig=JSON.stringify([question.id,phase,question.display_mode,snapshot.show_responses,question.board_groups,snapshot.remaining_votes,notes]);
    if(sig!==signature){signature=sig;if(snapshot.show_responses&&question.display_mode!=='hidden')drawLanes($('guestBoard'),notes);else $('guestBoard').replaceChildren();}
    tick();
  }
  $('moreIdeas').onclick=()=>{if(pages<10){pages++;void refresh(true);}};
  $('reply').oninput=$('noteColour').onchange=setControls;
  $('sendLive').onclick=()=>run(async()=>{
    const text=$('reply').value.trim(),colour=$('noteColour').value;
    if(!text||text.length>500)throw new Error('Write an idea up to 500 characters.');
    if(!pending||pending.text!==text||pending.colour!==colour){if(!collectionOpen())throw serviceError('question_unavailable');pending={room,question:q().id,text,colour,id:crypto.randomUUID()};}
    const request=pending;$('reply').disabled=true;
    try{
      await rpc('submit_response',{p_room:request.room,p_question:request.question,p_submission:request.id,p_text:request.text,p_colour:request.colour});
      pending=null;$('reply').value='';status('Idea received.');await refresh(true);
    }catch(e){
      if(['question_unavailable','submission_conflict','invalid_response','room_unavailable','anonymous_session_required'].includes(e.code))pending=null;
      throw e;
    }finally{$('reply').disabled=false;}
  });
  $('workflow').onclick=e=>{const phase=e.target.closest('[data-phase]')?.dataset.phase;if(!phase)return;void run(async()=>{
    if(['prioritise','present'].includes(phase)&&q().display_mode==='hidden')throw serviceError('reveal_or_new_question_required');
    if(['prioritise','present'].includes(phase)&&!confirm('Share approved ideas with participants and switch to '+TITLES[phase]+'?'))return;
    await rpc('postit_phase',{...ctx(),p_mode:phase});await refresh(true);
  });};
  $('pauseLive').onclick=()=>run(async()=>{await rpc('postit_collection',{...ctx(),p_open:!collectionOpen()});await refresh(true);});
  $('revealLive').onclick=()=>run(async()=>{if(confirm('Reveal all held ideas simultaneously? This permanently closes this question to new submissions.')){const share=confirm('Also show the revealed board on participant devices? Cancel reveals only on the facilitator board.');await rpc('postit_reveal',{...ctx(),p_share:share});await refresh(true);}});
  $('startTimer').onclick=()=>run(async()=>{const m=Number($('timerMinutes').value);if(!Number.isInteger(m)||m<1||m>60)throw new Error('Choose 1–60 whole minutes.');await rpc('postit_timer',{...ctx(),p_seconds:m*60});await refresh(true);});
  $('stopTimer').onclick=()=>run(async()=>{await rpc('postit_timer',{...ctx(),p_seconds:0});await refresh(true);});
  $('addLiveGroup').onclick=()=>run(async()=>{const n=prompt('Group name')?.trim();if(n)await groupAction('add','',n);});
  async function switchRound(target){
    const r=(snapshot?.rounds||[]).find(x=>x.id===target);
    if(!r||r.id===q()?.id)return;
    const current=q().id;
    if(!confirm((r.planned?'Start':'Revisit')+' this question? The current question closes. '+(r.planned?'Participants can submit ideas to the new question.':'Previous responses and votes stay saved; sharing and voting stay off until you explicitly enable them.')))return;
    await rpc('postit_select_question',{p_room:room,p_current:current,p_target:r.id});await refresh(true);
  }
  $('roundSelect').onchange=setControls;
  $('goRound').onclick=()=>run(()=>switchRound($('roundSelect').value));
  function adjacent(delta){const rounds=snapshot?.rounds||[],i=rounds.findIndex(x=>x.id===q()?.id);return switchRound(rounds[i+delta]?.id);}
  $('previousRound').onclick=()=>run(()=>adjacent(-1));$('followingRound').onclick=()=>run(()=>adjacent(1));
  $('addPlanned').onclick=()=>run(async()=>{
    const text=prompt('Add a question to the plan (current question stays open)')?.trim();if(!text)return;if(text.length>2000)throw new Error('Limit questions to 2,000 characters.');
    const hidden=confirm('Use simultaneous reveal? Cancel selects review-before-showing.');
    await rpc('postit_append_question',{p_room:room,p_current:q().id,p_text:text,p_display:hidden?'hidden':'moderated'});await refresh(true);
  });
  $('nextRound').onclick=()=>run(async()=>{
    const text=prompt('New question (current question will close)')?.trim();if(!text)return;if(text.length>2000)throw new Error('Limit questions to 2,000 characters.');
    const hidden=confirm('Use simultaneous reveal for this question? Cancel selects review-before-showing.');
    await rpc('postit_next_question',{p_room:room,p_text:text,p_display:hidden?'hidden':'moderated'});await refresh(true);
  });
  $('project').onclick=async()=>{try{await $('screen').requestFullscreen()}catch{status('Full screen unavailable. Keep the review queue private.');}};
  $('copyApproved').onclick=()=>run(async()=>{
    if($('questions').dataset.dirty)throw new Error('Save your local question edits first.');
    if(!confirm('Copy approved ideas, groups and vote totals into this browser’s local board? Names are omitted.'))return;
    const approved=notes.filter(n=>n.moderation_status==='approved'&&!state.notes.some(x=>x.id===n.id));
    if(!approved.length)throw new Error('No new approved ideas.');
    let i=state.questions.indexOf(q().question_text);if(i<0)i=state.questions.push(q().question_text)-1;
    historyStack.length=0;state.groups??={};state.groups[i]=[...new Set([...(state.groups[i]||[]),...(q().board_groups||[])])];
    state.index=i;state.notes.push(...approved.map(n=>({id:n.id,q:i,text:n.response_text,name:'',group:n.group||'',votes:n.votes||0})));
    mode='host';save();swap(false);clearBoard();
  });
  async function exportRooms(ids){
    if(!confirm('Export approved responses across all questions in the selected session(s)? Named responses include display names. Keep the file private.'))return;
    const rows=[['Session ID','Session','Session created (UTC)','Round','Question','Idea','Name','Group','Colour','Votes','Submitted (UTC)']];
    for(const id of ids){
      const data=await rpc('postit_export_room',{p_room:id});
      for(const n of data.rows)rows.push([data.room_id,data.room,data.created_at,n.round,n.question,n.idea,n.name,n.group,n.colour,n.votes,n.created_at]);
    }
    const esc=v=>'"'+String(v??'').replace(/^[\s]*[=+@-]/,"'$&").replaceAll('"','""')+'"';
    const url=URL.createObjectURL(new Blob(['\ufeff',rows.map(r=>r.map(esc).join(',')).join('\r\n')],{type:'text/csv;charset=utf-8'}));
    const a=document.createElement('a');a.href=url;a.download='postit3k-session-results.csv';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);
    status('Exported '+(rows.length-1)+' approved ideas from '+ids.length+' session(s).');
  }
  $('exportLive').onclick=()=>run(()=>exportRooms([room]));
  $('leave').onclick=()=>run(async()=>{
    if(host&&!confirm('Leave this room open? You can sign in again and resume it.'))return;
    stopRoom();accessView();await result(client.auth.signOut({scope:'local'}));resetCaptcha();history.replaceState(null,'',location.pathname);status('Left room.');
  });
  $('closeLive').onclick=()=>run(async()=>{
    if(!confirm('End this room permanently? Participants will lose access. Export approved results before closing.'))return;
    await update('rooms',room,{status:'closed'});stopRoom();$('access').hidden=true;$('roomSetup').hidden=false;await roomList();status('Room ended.');
  });
  setInterval(()=>{tick();if(room&&!busy&&!document.hidden&&shown('online')&&Date.now()-lastPoll>=Math.max(5000,host?5000:pages*2500))void refresh();},1000);
  window.addEventListener('focus',()=>{if(room)queueRefresh();});
  document.addEventListener('visibilitychange',()=>{if(document.hidden&&room)clearBoard();else if(room)queueRefresh();});
  const incoming=new URLSearchParams(location.search).get('join');
  if(/^\d{6}$/.test(incoming||'')){$('code').value=incoming;void openRoute(false);}
})();
