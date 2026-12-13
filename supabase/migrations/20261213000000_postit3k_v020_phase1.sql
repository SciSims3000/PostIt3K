-- PostIt3K v0.2.0 Phase 1 | PostgreSQL 17 | fresh project only
-- Deploy atomically via the migration runner after review. See PHASE1.md for
-- private schema checks, admin enrolment, required cleanup schedule and tests.
-- Never expose postit3k_private via the Data API.
do $$
begin
  if exists (select from pg_publication_tables where pubname='supabase_realtime')
     or exists (select from pg_publication where pubname='supabase_realtime' and puballtables) then
    raise exception 'Realtime publication already in use. Review publication options before proceeding';
  end if;
  -- These overrides are observable in SQL. Also verify the external API settings.
  if coalesce(current_setting('pgrst.db_schemas',true),'') ilike '%postit3k_private%'
     or exists (select from pg_db_role_setting s cross join lateral unnest(s.setconfig) as cfg(setting)
                where cfg.setting ilike 'pgrst.db_schemas=%postit3k_private%') then
    raise exception 'Remove postit3k_private from the API schema list first';
  end if;
end;
$$;

create schema postit3k_private;
revoke all on schema postit3k_private from public, anon, authenticated, service_role;
grant usage on schema postit3k_private to authenticated;

-- Only trusted database administration can enrol or revoke a facilitator.
create table postit3k_private.facilitators (
  user_id uuid primary key references auth.users(id) on delete cascade,
  granted_at timestamptz not null default now()
);

-- One administrator-controlled ceiling, always measured from creation.
create table postit3k_private.room_settings (
  singleton boolean primary key default true check (singleton),
  max_lifetime_hours integer not null check (max_lifetime_hours between 1 and 8760)
);
alter table postit3k_private.room_settings enable row level security;
revoke all on postit3k_private.room_settings from public,anon,authenticated,service_role;
insert into postit3k_private.room_settings (max_lifetime_hours) values (168);

create table public.rooms (
  id uuid primary key default gen_random_uuid(),
  joining_code text not null unique check (joining_code ~ '^[0-9]{6}$'),
  facilitator_id uuid not null references auth.users(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 200 and title ~ '[^[:space:]]'),
  status text not null default 'open' check (status in ('open','closed')),
  participation_mode text not null default 'anonymous' check (participation_mode in ('anonymous','named')),
  show_responses boolean not null default false,
  max_participants integer not null default 100 check (max_participants between 1 and 1000),
  active_question_id uuid,
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  closed_at timestamptz,
  check (isfinite(expires_at) and expires_at > created_at),
  check ((status='closed') = (closed_at is not null)),
  check (closed_at is null or closed_at between created_at and expires_at)
);
create index rooms_facilitator_idx on public.rooms(facilitator_id);
create index rooms_retention_idx on public.rooms ((coalesce(closed_at,expires_at)));

create table public.questions (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  question_text text not null check (char_length(question_text) between 1 and 2000 and question_text ~ '[^[:space:]]'),
  display_order integer not null default 0 check (display_order >= 0),
  submission_status text not null default 'closed' check (submission_status in ('open','closed')),
  display_mode text not null default 'live' check (display_mode in ('live','hidden','moderated')),
  created_at timestamptz not null default now(),
  revealed_at timestamptz,
  constraint questions_reveal_final check (
    revealed_at is null or (display_mode='live' and submission_status='closed')
  ),
  unique (room_id,id),
  unique (room_id,display_order)
);
alter table public.rooms add constraint rooms_active_question_fk
  foreign key (id,active_question_id) references public.questions(room_id,id)
  on delete set null (active_question_id);
create index rooms_active_question_idx on public.rooms(active_question_id,id);

create table public.participants (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  display_name text check (char_length(display_name) between 1 and 80 and display_name ~ '[^[:space:]]'),
  joined_at timestamptz not null default clock_timestamp(),
  unique (room_id,user_id),
  unique (room_id,id)
);
create index participants_user_idx on public.participants(user_id);

create table public.notes (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  question_id uuid not null,
  participant_id uuid not null,
  response_text text not null check (char_length(response_text) between 1 and 500 and response_text ~ '[^[:space:]]'),
  colour text not null default 'yellow' check (colour in ('yellow','pink','blue','green','purple','orange')),
  moderation_status text not null default 'pending' check (moderation_status in ('pending','approved','rejected','held')),
  -- Snapshot attribution. Never infer a name from a later membership change.
  display_name text check (char_length(display_name) between 1 and 80),
  created_at timestamptz not null default clock_timestamp(),
  submission_id uuid not null unique,
  foreign key (room_id,question_id) references public.questions(room_id,id) on delete cascade,
  foreign key (room_id,participant_id) references public.participants(room_id,id) on delete cascade
);
create index notes_question_idx on public.notes(room_id,question_id,created_at,id);
create index notes_participant_idx on public.notes(room_id,participant_id);
create index notes_visible_idx on public.notes(question_id,created_at desc,id desc) where moderation_status='approved';

create table postit3k_private.rate_limits (
  user_id uuid not null references auth.users(id) on delete cascade,
  action text not null check (action in ('join','submit','receipt','read','create')),
  window_start timestamptz not null,
  attempts integer not null check (attempts > 0),
  last_allowed_at timestamptz not null,
  primary key (user_id,action)
);
create index rate_limits_expiry_idx on postit3k_private.rate_limits(window_start);

alter table postit3k_private.rate_limits enable row level security;
alter table postit3k_private.facilitators enable row level security;
alter table public.rooms enable row level security;
alter table public.questions enable row level security;
alter table public.participants enable row level security;
alter table public.notes enable row level security;
revoke all on postit3k_private.rate_limits,postit3k_private.facilitators,
  public.rooms,public.questions,public.participants,public.notes from public,anon,authenticated,service_role;

create function postit3k_private.is_facilitator() returns boolean
language sql stable security definer set search_path = '' as $$
  select (auth.jwt()->'is_anonymous') is not distinct from 'false'::jsonb
    and exists (select from postit3k_private.facilitators where user_id=auth.uid());
$$;

create function postit3k_private.owns_room(p_room uuid, p_open boolean default false) returns boolean
language sql stable security definer set search_path = '' as $$
  select postit3k_private.is_facilitator() and exists (
    select from public.rooms r where r.id=p_room and r.facilitator_id=auth.uid()
      and coalesce(r.closed_at,r.expires_at) >
        case when p_open then statement_timestamp() else statement_timestamp()-interval '168 hours' end
  );
$$;

-- The row lock serializes rate accounting across rooms. Return normal JSON
-- errors so rejected requests still commit their counters through PostgREST.
create function postit3k_private.allow_attempt(p_action text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare v postit3k_private.rate_limits; t timestamptz := clock_timestamp(); lim integer;
begin
  if auth.uid() is null then return false; end if;
  lim := case p_action when 'join' then 6 when 'submit' then 20 when 'receipt' then 30 when 'read' then 60 when 'create' then 10 else 0 end;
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

-- Generate the code on the server. Reject the small biased tail of the
-- 32-bit range and let the unique index arbitrate simultaneous creators.
create function postit3k_private.create_room(p_title text,p_mode text,p_max integer,p_show boolean,p_expires timestamptz)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.rooms; candidate bigint;
begin
  if not postit3k_private.is_facilitator() then return jsonb_build_object('error','forbidden'); end if;
  if not postit3k_private.allow_attempt('create') then return jsonb_build_object('error','rate_limited'); end if;
  for i in 1..32 loop
    candidate := ('x'||left(gen_random_uuid()::text,8))::bit(32)::bigint;
    continue when candidate >= 4294000000;
    insert into public.rooms(joining_code,facilitator_id,title,participation_mode,max_participants,show_responses,expires_at)
      values (lpad((candidate%1000000)::text,6,'0'),auth.uid(),btrim(p_title),p_mode,p_max,p_show,
              p_expires)
      on conflict (joining_code) do nothing returning * into r;
    if found then return to_jsonb(r); end if;
  end loop;
  return jsonb_build_object('error','code_allocation_failed');
end;
$$;

-- Ownership and allowed columns are enforced by RLS and column grants.
-- An update holds the same room lock as join_room. Never reopen or extend
-- a closed/expired room. FK-driven active-question clearing remains possible.
create function postit3k_private.room_rules() returns trigger
language plpgsql security definer set search_path = '' as $$
declare t timestamptz := clock_timestamp(); ceiling_at timestamptz;
begin
  if tg_op='INSERT' or new.expires_at is distinct from old.expires_at then
    select new.created_at + make_interval(hours => s.max_lifetime_hours)
      into strict ceiling_at from postit3k_private.room_settings s where s.singleton;
    if tg_op='INSERT' and new.expires_at is null then
      new.expires_at:=least(new.created_at+interval '24 hours',ceiling_at);
    end if;
    if new.expires_at is null or new.expires_at<=t or new.expires_at>ceiling_at then
      raise exception 'Expiry outside permitted room lifetime' using errcode='23514';
    end if;
  end if;
  if tg_op='INSERT' then return new; end if;
  if old.closed_at is not null or old.expires_at<=t then
    if new.active_question_id is null and old.active_question_id is not null
       and (to_jsonb(new)-'active_question_id')=(to_jsonb(old)-'active_question_id') then return new; end if;
    raise exception 'Room has closed or expired';
  end if;
  if new.expires_at<=t then raise exception 'Expiry must be in the future'; end if;
  if new.status='closed' then new.closed_at:=t; end if;
  if (new.max_participants<old.max_participants or new.participation_mode<>old.participation_mode)
     and current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Membership changes require read committed isolation';
  end if;
  if new.max_participants<old.max_participants and new.max_participants <
     (select count(*) from public.participants where room_id=old.id) then
    raise exception 'Capacity cannot be below current membership';
  end if;
  if new.participation_mode is distinct from old.participation_mode then
    -- Anonymous history stays nameless on re-entry to named mode.
    update public.participants set display_name=null where room_id=old.id and display_name is not null;
    update public.notes set display_name=null where room_id=old.id and display_name is not null;
  end if;
  return new;
end;
$$;
create trigger rooms_before_write before insert or update on public.rooms
for each row execute function postit3k_private.room_rules();

-- RLS reads a statement snapshot. Recheck current room state under a lock
-- for direct child writes. A child row may already be locked, so fail fast
-- instead of waiting in reverse order behind a room-first operation.
create function postit3k_private.guard_child_write() returns trigger
language plpgsql security definer set search_path = '' as $$
declare r public.rooms; mode_now text;
begin
  -- BEFORE INSERT runs before the RLS WITH CHECK. Reject foreign rooms
  -- before locking or disclosing the room's current state.
  if tg_op='INSERT' and not postit3k_private.owns_room(new.room_id,true) then
    raise exception 'Question creation denied' using errcode='42501';
  end if;
  if tg_op='DELETE' then
    -- Deleting an active question also updates the parent via SET NULL.
    select * into r from public.rooms where id=old.room_id for update nowait;
    if not found then return old; end if; -- parent deletion cascades
  else
    select * into r from public.rooms where id=new.room_id for share nowait;
  end if;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then
    raise exception 'Room unavailable for edits' using errcode='23514';
  end if;
  if tg_op='DELETE' then return old; end if;
  if tg_table_name='notes' then
    select display_mode into mode_now from public.questions
      where room_id=r.id and id=new.question_id for share nowait;
    if not found or (mode_now='hidden' and new.moderation_status='approved') then
      raise exception 'Cannot approve before reveal' using errcode='23514';
    end if;
  elsif tg_op='UPDATE' then
    if old.revealed_at is not null and
       (new.revealed_at is distinct from old.revealed_at or new.question_text is distinct from old.question_text) then
      raise exception 'Revealed question is final' using errcode='23514';
    end if;
  end if;
  return new;
end;
$$;
create trigger questions_guard before insert or update or delete on public.questions
for each row execute function postit3k_private.guard_child_write();
create trigger notes_guard before update of moderation_status on public.notes
for each row execute function postit3k_private.guard_child_write();

create function postit3k_private.join_room(p_code text,p_display_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r public.rooms; p public.participants; nm text;
begin
  if auth.uid() is null or (auth.jwt()->'is_anonymous') is distinct from 'true'::jsonb then
    return jsonb_build_object('error','anonymous_session_required'); end if;
  if not postit3k_private.allow_attempt('join') then return jsonb_build_object('error','rate_limited'); end if;
  if p_code is null or octet_length(p_code)<>6 or p_code !~ '^[0-9]{6}$' then
    return jsonb_build_object('error','room_unavailable'); end if;
  -- A fresh READ COMMITTED snapshot for the count after acquiring this lock
  -- is required. Fail closed if the REST role's isolation is changed.
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Joining requires read committed isolation'; end if;
  select * into r from public.rooms where joining_code=p_code for update;
  if not found or r.status<>'open' or r.expires_at<=clock_timestamp() then
    return jsonb_build_object('error','room_unavailable'); end if;
  select * into p from public.participants where room_id=r.id and user_id=auth.uid();
  if p.id is null and (select count(*) from public.participants where room_id=r.id)>=r.max_participants then
    return jsonb_build_object('error','room_unavailable'); end if;
  if r.participation_mode='named' and p.display_name is null then
    if p_display_name is null or octet_length(p_display_name)>320 or char_length(p_display_name)>80
       or p_display_name !~ '[^[:space:]]' then
      return jsonb_build_object('error','display_name_required_max_80'); end if;
    nm:=btrim(p_display_name);
  end if;
  if p.id is null then
    insert into public.participants(room_id,user_id,display_name) values(r.id,auth.uid(),nm) returning * into p;
  elsif nm is not null then
    update public.participants set display_name=nm where id=p.id returning * into p;
  end if;
  return jsonb_build_object('room_id',r.id,'participant_id',p.id,'display_name',p.display_name);
end;
$$;

create function postit3k_private.submit_response(p_room uuid,p_question uuid,p_submission uuid,p_text text,p_colour text)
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

-- Only this operation can move a hidden question to live. A reveal closes
-- collection. The independent show_responses switch is never turned on here.
create function postit3k_private.reveal_responses(p_room uuid,p_question uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r public.rooms; affected integer;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  select * into r from public.rooms where id=p_room and facilitator_id=auth.uid() for update;
  if not found or r.status<>'open' or r.expires_at<=clock_timestamp() or r.active_question_id is distinct from p_question then
    return jsonb_build_object('error','question_unavailable'); end if;
  update public.questions set submission_status='closed',display_mode='live',revealed_at=clock_timestamp()
    where id=p_question and room_id=r.id and display_mode='hidden';
  if not found then return jsonb_build_object('error','question_unavailable'); end if;
  update public.notes set moderation_status='approved'
    where room_id=r.id and question_id=p_question and moderation_status='held';
  get diagnostics affected = row_count;
  return jsonb_build_object('revealed',affected);
end;
$$;

-- Bounded snapshot. The cursor is the oldest (created_at,id) on the
-- previous page. A cursor is valid only for the same active question.
create function postit3k_private.room_state(p_room uuid,p_question uuid,p_before timestamptz,p_before_id uuid,p_limit integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.rooms; q public.questions; p public.participants; ns jsonb:='[]'::jsonb;
begin
  if auth.uid() is null or (auth.jwt()->'is_anonymous') is distinct from 'true'::jsonb then
    return jsonb_build_object('error','anonymous_session_required'); end if;
  if not postit3k_private.allow_attempt('read') then return jsonb_build_object('error','rate_limited'); end if;
  if p_limit is null or p_limit not between 1 and 50 or (p_before is null)<>(p_before_id is null)
     or (p_before is not null and p_question is null) then return jsonb_build_object('error','invalid_page'); end if;
  -- Non-members never acquire a lock on a room. Re-read membership after
  -- locking to see name changes and catch removal during the wait.
  if not exists (select from public.participants where room_id=p_room and user_id=auth.uid()) then
    return jsonb_build_object('error','room_unavailable'); end if;
  select * into r from public.rooms where id=p_room for share;
  select * into p from public.participants where room_id=p_room and user_id=auth.uid() for share;
  if p.id is null or r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then
    return jsonb_build_object('error','room_unavailable'); end if;
  if p_question is not null and r.active_question_id is distinct from p_question then
    return jsonb_build_object('error','question_changed'); end if;
  select * into q from public.questions where id=r.active_question_id and room_id=r.id for share;
  if r.show_responses and q.display_mode in ('live','moderated')
     and (r.participation_mode='anonymous' or p.display_name is not null) then
    select coalesce(jsonb_agg(to_jsonb(page) order by page.created_at desc,page.id desc),'[]'::jsonb) into ns
    from (
      select n.id,n.response_text,n.colour,n.created_at,
             case when r.participation_mode='named' then n.display_name end as display_name
      from public.notes n where n.room_id=r.id and n.question_id=q.id and n.moderation_status='approved'
        and (p_before is null or (n.created_at,n.id)<(p_before,p_before_id))
      order by n.created_at desc,n.id desc limit p_limit
    ) page;
  end if;
  return jsonb_build_object('room_id',r.id,'title',r.title,'participation_mode',r.participation_mode,
    'name_required',r.participation_mode='named' and p.display_name is null,
    'show_responses',r.show_responses,'expires_at',r.expires_at,
    'question',case when q.id is not null then jsonb_build_object('id',q.id,'question_text',q.question_text,
      'submission_status',q.submission_status,'display_mode',q.display_mode,'revealed_at',q.revealed_at) end,'notes',ns);
end;
$$;

-- Admin-only scheduled work. Expiry is an automatic closure even if no job
-- was running at the time. Delete a bounded batch with FK cascades.
create function postit3k_private.cleanup() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare removed integer; stale integer;
begin
  with due as (
    select id from public.rooms where coalesce(closed_at,expires_at)<=statement_timestamp()-interval '168 hours'
    order by coalesce(closed_at,expires_at) limit 100 for update skip locked
  )
  delete from public.rooms r using due where r.id=due.id;
  get diagnostics removed = row_count;
  with unused as (
    select user_id,action from postit3k_private.rate_limits where window_start<statement_timestamp()-interval '24 hours'
    order by window_start limit 5000 for update skip locked
  )
  delete from postit3k_private.rate_limits x using unused u where x.user_id=u.user_id and x.action=u.action;
  get diagnostics stale = row_count;
  return jsonb_build_object('rooms_removed',removed,'counters_removed',stale);
end;
$$;

-- Intentional Data API entry points. Sensitive operations perform their
-- own checks even if invoked directly by a role with private schema usage.
create function public.create_room(p_title text,p_mode text default 'anonymous',p_max integer default 100,
  p_show boolean default false,p_expires timestamptz default null) returns jsonb
language sql security invoker set search_path = '' as $$
  select postit3k_private.create_room(p_title,p_mode,p_max,p_show,p_expires);
$$;
create function public.join_room(p_code text,p_display_name text default null) returns jsonb
language sql security invoker set search_path = '' as $$
  select postit3k_private.join_room(p_code,p_display_name);
$$;
create function public.submit_response(p_room uuid,p_question uuid,p_submission uuid,p_text text,p_colour text default 'yellow')
returns jsonb language sql security invoker set search_path = '' as $$
  select postit3k_private.submit_response(p_room,p_question,p_submission,p_text,p_colour);
$$;
create function public.room_state(p_room uuid,p_question uuid default null,p_before timestamptz default null,
  p_before_id uuid default null,p_limit integer default 25) returns jsonb
language sql security invoker set search_path = '' as $$
  select postit3k_private.room_state(p_room,p_question,p_before,p_before_id,p_limit);
$$;
create function public.reveal_responses(p_room uuid,p_question uuid) returns jsonb
language sql security invoker set search_path = '' as $$
  select postit3k_private.reveal_responses(p_room,p_question);
$$;

-- Facilitators can inspect their retained rooms, but edits stop at closure.
-- No client inserts rooms/notes/members or changes owners, codes or receipts.
grant select on public.rooms,public.questions to authenticated;
grant update(title,status,participation_mode,active_question_id,expires_at,show_responses,max_participants)
  on public.rooms to authenticated;
grant insert(room_id,question_text,display_order,submission_status,display_mode) on public.questions to authenticated;
grant update(question_text,display_order,submission_status),delete on public.questions to authenticated;
grant select(room_id,display_name,joined_at) on public.participants to authenticated;
grant select(id,room_id,question_id,response_text,colour,moderation_status,created_at,display_name),
  update(moderation_status) on public.notes to authenticated;

create policy rooms_owner_select on public.rooms for select to authenticated
  using (postit3k_private.owns_room(id));
create policy rooms_owner_update on public.rooms for update to authenticated
  using (postit3k_private.owns_room(id,true))
  with check (facilitator_id=(select auth.uid()) and (select postit3k_private.is_facilitator()));
create policy questions_owner_select on public.questions for select to authenticated
  using (postit3k_private.owns_room(room_id));
create policy questions_owner_insert on public.questions for insert to authenticated
  with check (postit3k_private.owns_room(room_id,true));
create policy questions_owner_update on public.questions for update to authenticated
  using (postit3k_private.owns_room(room_id,true)) with check (postit3k_private.owns_room(room_id,true));
create policy questions_owner_delete on public.questions for delete to authenticated
  using (postit3k_private.owns_room(room_id,true));
create policy participants_owner_select on public.participants for select to authenticated
  using (postit3k_private.owns_room(room_id));
create policy notes_owner_select on public.notes for select to authenticated
  using (postit3k_private.owns_room(room_id));
create policy notes_owner_moderate on public.notes for update to authenticated
  using (postit3k_private.owns_room(room_id,true))
  with check (postit3k_private.owns_room(room_id,true) and moderation_status in ('approved','rejected'));

revoke all on all functions in schema postit3k_private from public,anon,authenticated,service_role;
grant execute on function
  postit3k_private.is_facilitator(),postit3k_private.owns_room(uuid,boolean),
  postit3k_private.create_room(text,text,integer,boolean,timestamptz),
  postit3k_private.join_room(text,text),postit3k_private.submit_response(uuid,uuid,uuid,text,text),
  postit3k_private.room_state(uuid,uuid,timestamptz,uuid,integer),
  postit3k_private.reveal_responses(uuid,uuid) to authenticated;
revoke all on function
  public.create_room(text,text,integer,boolean,timestamptz),public.join_room(text,text),
  public.submit_response(uuid,uuid,uuid,text,text),public.room_state(uuid,uuid,timestamptz,uuid,integer),
  public.reveal_responses(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function
  public.create_room(text,text,integer,boolean,timestamptz),public.join_room(text,text),
  public.submit_response(uuid,uuid,uuid,text,text),public.room_state(uuid,uuid,timestamptz,uuid,integer),
  public.reveal_responses(uuid,uuid) to authenticated;

-- Publication-wide option. DELETE cannot use RLS. Do not send old rows.
alter publication supabase_realtime set (publish = 'insert, update');
alter publication supabase_realtime add table public.notes
  (id,room_id,question_id,response_text,colour,moderation_status,created_at,display_name);
comment on schema postit3k_private is 'Internal PostIt3K objects. Exclude from Data API exposed schemas.';