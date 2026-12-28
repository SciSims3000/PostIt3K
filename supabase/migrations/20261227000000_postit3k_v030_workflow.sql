-- PostIt3K v0.3.0: additive live-room workflow. Apply AFTER the Phase 1
-- migration, in a transaction, after testing on a disposable instance.
-- Never expose postit3k_private, broaden table grants or enable DELETE realtime.
alter table public.questions
  add column workflow_mode text not null default 'collect' check (workflow_mode in ('collect','organise','prioritise','present')),
  add column timer_ends_at timestamptz check (timer_ends_at is null or isfinite(timer_ends_at)),
  add column board_groups text[] not null default '{}' check (cardinality(board_groups)<=12);

create table postit3k_private.placements (
  note_id uuid primary key references public.notes(id) on delete cascade,
  question_id uuid not null references public.questions(id) on delete cascade,
  group_name text not null check (char_length(group_name) between 1 and 45)
);
create index placements_question_idx on postit3k_private.placements(question_id);
create table postit3k_private.votes (
  question_id uuid not null references public.questions(id) on delete cascade,
  participant_id uuid not null references public.participants(id) on delete cascade,
  note_id uuid not null references public.notes(id) on delete cascade,
  primary key(question_id,participant_id,note_id)
);
create index votes_note_idx on postit3k_private.votes(note_id);
alter table postit3k_private.placements enable row level security;
alter table postit3k_private.votes enable row level security;
revoke all on postit3k_private.placements,postit3k_private.votes from public,anon,authenticated,service_role;

alter table postit3k_private.rate_limits drop constraint rate_limits_action_check;
alter table postit3k_private.rate_limits add constraint rate_limits_action_check
  check (action in ('join','submit','receipt','read','create','vote'));

create function postit3k_private.clear_rejected_votes() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if new.moderation_status<>'approved' then
    delete from postit3k_private.votes where note_id=new.id;
    delete from postit3k_private.placements where note_id=new.id;
  end if;
  return new;
end; $$;
revoke all on function postit3k_private.clear_rejected_votes() from public,anon,authenticated,service_role;
create trigger notes_clear_rejected_votes after update of moderation_status on public.notes
for each row execute function postit3k_private.clear_rejected_votes();

-- Existing authenticated facilitator allowlist and server-issued code.
-- Creation and initial prompt activation occur in one transaction.
create function public.postit_create_board(p_text text,p_identity text,p_display text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r jsonb; rid uuid; qid uuid;
begin
  if p_text is null or char_length(btrim(p_text)) not between 1 and 2000
    or p_identity is null or p_identity not in ('anonymous','named')
    or p_display is null or p_display not in ('hidden','moderated') then
    return jsonb_build_object('error','invalid_question');
  end if;
  r:=postit3k_private.create_room(left(btrim(p_text),180),p_identity,100,false,null);
  if r?'error' then return r; end if;
  rid:=(r->>'id')::uuid;
  insert into public.questions(room_id,question_text,display_order,display_mode,submission_status)
    values(rid,btrim(p_text),0,p_display,'open') returning id into qid;
  update public.rooms set active_question_id=qid where id=rid;
  return jsonb_build_object('room_id',rid,'joining_code',r->>'joining_code','question_id',qid);
end; $$;

-- Safe owner-only new round. Old questions and all results remain retained.
create function public.postit_next_question(p_room uuid,p_text text,p_display text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r public.rooms; qid uuid; pos integer;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  if p_text is null or char_length(btrim(p_text)) not between 1 and 2000
    or p_display is null or p_display not in ('hidden','moderated') then return jsonb_build_object('error','invalid_question'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then return jsonb_build_object('error','room_unavailable'); end if;
  update public.questions set submission_status='closed',timer_ends_at=null where id=r.active_question_id;
  select coalesce(max(display_order),-1)+1 into pos from public.questions where room_id=r.id;
  insert into public.questions(room_id,question_text,display_order,display_mode,submission_status)
    values(r.id,btrim(p_text),pos,p_display,'open') returning id into qid;
  update public.rooms set active_question_id=qid,show_responses=false where id=r.id;
  return jsonb_build_object('question_id',qid);
end; $$;

-- Sharing is explicit: only Prioritise and Present make approved ideas
-- available to participant snapshots. Hidden responses must be revealed first.
create function public.postit_phase(p_room uuid,p_question uuid,p_mode text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  if p_mode is null or p_mode not in ('collect','organise','prioritise','present') then return jsonb_build_object('error','invalid_mode'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() or r.active_question_id is distinct from p_question then
    return jsonb_build_object('error','question_unavailable'); end if;
  select * into q from public.questions where id=p_question and room_id=r.id for update;
  if q.id is null or (q.display_mode='hidden' and p_mode in ('prioritise','present'))
    or (q.revealed_at is not null and p_mode='collect') then return jsonb_build_object('error','reveal_or_new_question_required'); end if;
  update public.questions set workflow_mode=p_mode,timer_ends_at=null,
    submission_status=case when p_mode='collect' then 'open' else 'closed' end where id=q.id;
  update public.rooms set show_responses=p_mode in ('prioritise','present') where id=r.id;
  return jsonb_build_object('mode',p_mode);
end; $$;

create function public.postit_timer(p_room uuid,p_question uuid,p_seconds integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  if p_seconds is null or p_seconds<0 or p_seconds>3600 then return jsonb_build_object('error','invalid_timer'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() or r.active_question_id is distinct from p_question then
    return jsonb_build_object('error','question_unavailable'); end if;
  select * into q from public.questions where id=p_question and room_id=r.id for update;
  if q.id is null or q.workflow_mode not in ('collect','prioritise')
     or (q.workflow_mode='collect' and (q.submission_status<>'open' or q.revealed_at is not null)) then
    return jsonb_build_object('error','question_unavailable'); end if;
  if q.workflow_mode='prioritise' then
    if p_seconds=0 and q.timer_ends_at<=clock_timestamp() then return jsonb_build_object('error','voting_closed'); end if;
    update public.questions set timer_ends_at=case when p_seconds=0 then null else least(r.expires_at,clock_timestamp()+make_interval(secs=>p_seconds)) end where id=q.id;
    return jsonb_build_object('ok',true);
  end if;
  -- Stopping a timer after expiry keeps collection closed; the host must
  -- explicitly resume. Starting a fresh timer intentionally reopens it.
  update public.questions set
    submission_status=case when p_seconds=0 and q.timer_ends_at<=clock_timestamp() then 'closed' else 'open' end,
    timer_ends_at=case when p_seconds=0 then null else least(r.expires_at,clock_timestamp()+make_interval(secs=>p_seconds)) end
  where id=q.id;
  return jsonb_build_object('ok',true);
end; $$;

-- Atomic pause/resume (never reopens a revealed round, resets old deadline).
create function public.postit_collection(p_room uuid,p_question uuid,p_open boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions;
begin
  if not postit3k_private.owns_room(p_room,true) or p_open is null then return jsonb_build_object('error','forbidden'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() or r.active_question_id is distinct from p_question then
    return jsonb_build_object('error','question_unavailable'); end if;
  select * into q from public.questions where id=p_question and room_id=r.id for update;
  if q.id is null or q.workflow_mode<>'collect' or q.revealed_at is not null then return jsonb_build_object('error','question_unavailable'); end if;
  update public.questions set submission_status=case when p_open then 'open' else 'closed' end,timer_ends_at=null where id=q.id;
  return jsonb_build_object('ok',true);
end; $$;

-- Reuse the Phase 1 atomic reveal. Sharing remains off by default; the
-- facilitator may explicitly reveal the approved board on participant devices.
-- Owners may reject held notes before reveal.
create function public.postit_reveal(p_room uuid,p_question uuid,p_share boolean default false) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  result:=postit3k_private.reveal_responses(p_room,p_question);
  if result?'error' then return result; end if;
  update public.questions set workflow_mode='organise',timer_ends_at=null where id=p_question and room_id=p_room;
  update public.rooms set show_responses=coalesce(p_share,false) where id=p_room;
  return result;
end; $$;

-- Group changes are room-scoped, explicit and atomic. Group text is not HTML.
create function public.postit_group(p_room uuid,p_question uuid,p_action text,p_group text,p_new text default null,p_note uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions; g text:=btrim(p_group); ng text:=btrim(p_new);
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() or r.active_question_id is distinct from p_question then
    return jsonb_build_object('error','question_unavailable'); end if;
  select * into q from public.questions where id=p_question and room_id=r.id for update;
  if q.id is null or q.workflow_mode<>'organise' then return jsonb_build_object('error','organise_required'); end if;
  if p_action in ('add','rename') and (ng is null or char_length(ng) not between 1 and 45 or lower(ng)='ungrouped'
    or exists(select from unnest(q.board_groups) as x(name) where lower(name)=lower(ng))) then
    return jsonb_build_object('error','invalid_group'); end if;
  if p_action='add' and cardinality(q.board_groups)<12 then
    update public.questions set board_groups=array_append(board_groups,ng) where id=q.id;
  elsif p_action='rename' and g=any(q.board_groups) then
    update public.questions set board_groups=array_replace(board_groups,g,ng) where id=q.id;
    update postit3k_private.placements set group_name=ng where question_id=q.id and group_name=g;
  elsif p_action='remove' and g=any(q.board_groups) then
    update public.questions set board_groups=array_remove(board_groups,g) where id=q.id;
    delete from postit3k_private.placements where question_id=q.id and group_name=g;
  elsif p_action='move' and (g='' or g=any(q.board_groups)) and exists (
    select from public.notes where id=p_note and room_id=r.id and question_id=q.id and moderation_status='approved') then
    if g='' then delete from postit3k_private.placements where note_id=p_note;
    else insert into postit3k_private.placements(note_id,question_id,group_name) values(p_note,q.id,g)
      on conflict(note_id) do update set group_name=excluded.group_name; end if;
  else return jsonb_build_object('error','invalid_group_action'); end if;
  return jsonb_build_object('ok',true);
end; $$;

-- Exactly three distinct approved notes per participant per question.
-- Request is desired state (idempotent even after an uncertain response).
create function public.postit_vote(p_room uuid,p_question uuid,p_note uuid,p_selected boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions; m public.participants; n uuid; current_count integer;
begin
  if auth.uid() is null or (auth.jwt()->'is_anonymous') is distinct from 'true'::jsonb then return jsonb_build_object('error','anonymous_session_required'); end if;
  if not postit3k_private.allow_attempt('vote') then return jsonb_build_object('error','rate_limited'); end if;
  if p_selected is null or not exists(select from public.participants where room_id=p_room and user_id=auth.uid()) then
    return jsonb_build_object('error','room_unavailable'); end if;
  select * into r from public.rooms where id=p_room for share;
  select * into m from public.participants where room_id=p_room and user_id=auth.uid() for update;
  if m.id is null or r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp()
     or not r.show_responses or r.active_question_id is distinct from p_question
     or (r.participation_mode='named' and m.display_name is null) then return jsonb_build_object('error','room_unavailable'); end if;
  select * into q from public.questions where id=p_question and room_id=r.id for share;
  if q.id is null or q.workflow_mode<>'prioritise' or q.display_mode='hidden'
     or (q.timer_ends_at is not null and q.timer_ends_at<=clock_timestamp()) then return jsonb_build_object('error','voting_closed'); end if;
  select id into n from public.notes where id=p_note and room_id=r.id and question_id=q.id and moderation_status='approved' for share;
  if n is null then return jsonb_build_object('error','note_unavailable'); end if;
  select count(*) into current_count from postit3k_private.votes where question_id=q.id and participant_id=m.id;
  if p_selected then
    if not exists(select from postit3k_private.votes where question_id=q.id and participant_id=m.id and note_id=n) then
      if current_count>=3 then return jsonb_build_object('error','vote_limit'); end if;
      insert into postit3k_private.votes values(q.id,m.id,n) on conflict do nothing;
      current_count:=current_count+1;
    end if;
  else
    delete from postit3k_private.votes where question_id=q.id and participant_id=m.id and note_id=n;
    if found then current_count:=current_count-1; end if;
  end if;
  return jsonb_build_object('remaining',3-current_count);
end; $$;

-- Participant snapshot reuses Phase 1 lock, membership, identity, visibility,
-- rate and keyset pagination checks. Never return voter or participant IDs.
create function public.postit_guest_state(p_room uuid,p_question uuid default null,p_before timestamptz default null,p_before_id uuid default null,p_limit integer default 25)
returns jsonb language plpgsql security definer set search_path='' as $$
declare s jsonb; q public.questions; mid uuid; remaining integer; ns jsonb;
begin
  s:=postit3k_private.room_state(p_room,p_question,p_before,p_before_id,p_limit);
  if s?'error' then return s; end if;
  if s->'question'='null'::jsonb then return s||jsonb_build_object('server_time',clock_timestamp()); end if;
  select * into q from public.questions where id=(s->'question'->>'id')::uuid and room_id=p_room;
  select id into mid from public.participants where room_id=p_room and user_id=auth.uid();
  select 3-count(*) into remaining from postit3k_private.votes where question_id=q.id and participant_id=mid;
  select coalesce(jsonb_agg(n.value||jsonb_build_object('group',coalesce(p.group_name,''),
    'voted',exists(select from postit3k_private.votes v where v.note_id=(n.value->>'id')::uuid and v.participant_id=mid),
    'votes',case when q.workflow_mode='present' then (select count(*) from postit3k_private.votes v where v.note_id=(n.value->>'id')::uuid) else null end)
    order by n.ordinality),'[]'::jsonb) into ns
  from jsonb_array_elements(s->'notes') with ordinality as n(value,ordinality)
  left join postit3k_private.placements p on p.note_id=(n.value->>'id')::uuid;
  return s||jsonb_build_object('question',(s->'question')||jsonb_build_object('workflow_mode',q.workflow_mode,
    'timer_ends_at',q.timer_ends_at,'board_groups',case when (s->>'show_responses')::boolean and not (s->>'name_required')::boolean and q.display_mode<>'hidden' then q.board_groups else '{}'::text[] end),
    'notes',ns,'remaining_votes',greatest(0,remaining),'server_time',clock_timestamp());
end; $$;

-- Owner-only, deterministic keyset page; no participant IDs, submission IDs,
-- or voter identities. This function intentionally includes pending/held notes
-- for private review. It is never used by a participant or projected directly.
create function public.postit_host_state(p_room uuid,p_question uuid default null,p_before timestamptz default null,p_before_id uuid default null,p_limit integer default 100)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions; ns jsonb;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  if p_limit is null or p_limit not between 1 and 200 or (p_before is null)<>(p_before_id is null)
     or (p_before is not null and p_question is null) then return jsonb_build_object('error','invalid_page'); end if;
  select * into r from public.rooms where id=p_room and facilitator_id=auth.uid() for share;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then return jsonb_build_object('error','room_unavailable'); end if;
  if p_question is not null and r.active_question_id is distinct from p_question then return jsonb_build_object('error','question_changed'); end if;
  select * into q from public.questions where id=r.active_question_id and room_id=r.id for share;
  select coalesce(jsonb_agg(to_jsonb(page) order by page.created_at desc,page.id desc),'[]'::jsonb) into ns from (
    select n.id,n.response_text,n.colour,n.created_at,n.moderation_status,
      case when r.participation_mode='named' then n.display_name end as display_name,
      coalesce(p.group_name,'') as "group",
      (select count(*) from postit3k_private.votes v where v.note_id=n.id) as votes
    from public.notes n left join postit3k_private.placements p on p.note_id=n.id
    where n.room_id=r.id and n.question_id=q.id and n.moderation_status<>'rejected'
      and (p_before is null or (n.created_at,n.id)<(p_before,p_before_id))
    order by n.created_at desc,n.id desc limit p_limit
  ) page;
  return jsonb_build_object('room_id',r.id,'joining_code',r.joining_code,'title',r.title,'expires_at',r.expires_at,
    'participation_mode',r.participation_mode,'question',to_jsonb(q),'notes',ns,'server_time',clock_timestamp());
end; $$;

-- Deny anonymous and service-role invocations; only authenticated roles may
-- use these RPCs, each with its own signed identity and room checks.
revoke all on function public.postit_create_board(text,text,text),
  public.postit_next_question(uuid,text,text),public.postit_phase(uuid,uuid,text),
  public.postit_timer(uuid,uuid,integer),public.postit_collection(uuid,uuid,boolean),
  public.postit_reveal(uuid,uuid,boolean),public.postit_group(uuid,uuid,text,text,text,uuid),
  public.postit_vote(uuid,uuid,uuid,boolean),public.postit_guest_state(uuid,uuid,timestamptz,uuid,integer),
  public.postit_host_state(uuid,uuid,timestamptz,uuid,integer) from public,anon,authenticated,service_role;
grant execute on function public.postit_create_board(text,text,text),
  public.postit_next_question(uuid,text,text),public.postit_phase(uuid,uuid,text),
  public.postit_timer(uuid,uuid,integer),public.postit_collection(uuid,uuid,boolean),
  public.postit_reveal(uuid,uuid,boolean),public.postit_group(uuid,uuid,text,text,text,uuid),
  public.postit_vote(uuid,uuid,uuid,boolean),public.postit_guest_state(uuid,uuid,timestamptz,uuid,integer),
  public.postit_host_state(uuid,uuid,timestamptz,uuid,integer) to authenticated;

-- Preserve the existing rate/receipt checks; add a separate vote budget and
-- server-authoritative collection deadline only for NEW submissions.
create or replace function postit3k_private.allow_attempt(p_action text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare v postit3k_private.rate_limits; t timestamptz := clock_timestamp(); lim integer;
begin
  if auth.uid() is null then return false; end if;
  lim := case p_action when 'join' then 6 when 'submit' then 20 when 'receipt' then 30 when 'read' then 60 when 'create' then 10 when 'vote' then 30 else 0 end;
  if lim=0 then return false; end if;
  insert into postit3k_private.rate_limits as x(user_id,action,window_start,attempts,last_allowed_at)
    values(auth.uid(),p_action,t,1,t - interval '1 day')
  on conflict(user_id,action) do update set
    attempts=case when t >= x.window_start + interval '1 minute' then 1 else least(x.attempts+1,1000000) end,
    window_start=case when t >= x.window_start + interval '1 minute' then t else x.window_start end
  returning * into v;
  if v.attempts > lim or (p_action='submit' and t < v.last_allowed_at + interval '2 seconds') then return false; end if;
  update postit3k_private.rate_limits set last_allowed_at=t where user_id=auth.uid() and action=p_action;
  return true;
end;
$$;

create or replace function postit3k_private.submit_response(p_room uuid,p_question uuid,p_submission uuid,p_text text,p_colour text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.rooms; q public.questions; p public.participants; n public.notes; allowed boolean;
begin
  if auth.uid() is null or (auth.jwt()->'is_anonymous') is distinct from 'true'::jsonb then
    return jsonb_build_object('error','anonymous_session_required'); end if;
  if p_submission is null or p_text is null or octet_length(p_text)>2000 or char_length(p_text)>500
     or p_text !~ '[^[:space:]]' or p_colour is null or octet_length(p_colour)>6
     or p_colour not in ('yellow','pink','blue','green','purple','orange') then
    if not postit3k_private.allow_attempt('submit') then return jsonb_build_object('error','rate_limited'); end if;
    return jsonb_build_object('error','invalid_response'); end if;

  -- Lock a per-user row before looking up a receipt, including concurrent
  -- retries. A replay is a receipt only, never an authorization for a write.
  insert into postit3k_private.rate_limits(user_id,action,window_start,attempts,last_allowed_at)
    values(auth.uid(),'submit','-infinity',1,'-infinity') on conflict do nothing;
  perform 1 from postit3k_private.rate_limits where user_id=auth.uid() and action='submit' for update;
  select rm.* into r from public.rooms rm where rm.id=p_room and exists
    (select from public.participants m where m.room_id=p_room and m.user_id=auth.uid()) for share of rm;
  select * into p from public.participants where room_id=p_room and user_id=auth.uid();
  if p.id is not null and coalesce(r.closed_at,r.expires_at)>clock_timestamp()-interval '168 hours' then
    select * into n from public.notes where submission_id=p_submission and room_id=p_room and participant_id=p.id;
    if found then
      -- Independent budget for matching receipts and conflicting replays.
      if not postit3k_private.allow_attempt('receipt') then
        return jsonb_build_object('error','rate_limited'); end if;
      if n.question_id=p_question and n.response_text=p_text and n.colour=p_colour then
        return jsonb_build_object('note_id',n.id,'submission_id',n.submission_id);
      end if;
      return jsonb_build_object('error','submission_conflict');
    end if;
  end if;
  allowed:=postit3k_private.allow_attempt('submit');
  if not allowed then return jsonb_build_object('error','rate_limited'); end if;
  if p.id is null or r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then
    return jsonb_build_object('error','room_unavailable'); end if;
  if r.participation_mode='named' and p.display_name is null then
    return jsonb_build_object('error','rejoin_with_name'); end if;
  select * into q from public.questions where id=p_question and room_id=r.id for share;
  if not found or r.active_question_id is distinct from q.id or q.submission_status<>'open'
     or q.workflow_mode<>'collect' or (q.timer_ends_at is not null and q.timer_ends_at<=clock_timestamp())
     or r.expires_at<=clock_timestamp() then return jsonb_build_object('error','question_unavailable'); end if;
  insert into public.notes(room_id,question_id,participant_id,response_text,colour,moderation_status,submission_id,display_name)
    values(r.id,q.id,p.id,p_text,p_colour,
      case q.display_mode when 'live' then 'approved' when 'hidden' then 'held' else 'pending' end,
      p_submission,case when r.participation_mode='named' then p.display_name end)
    on conflict(submission_id) do nothing returning * into n;
  if not found then return jsonb_build_object('error','submission_conflict'); end if;
  return jsonb_build_object('note_id',n.id,'submission_id',n.submission_id);
end;
$$;
