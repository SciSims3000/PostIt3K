-- RC4 question planner; additive, after facilitator tools. No new table grants.
-- Existing rounds are treated as started. Planned questions are closed until
-- explicitly activated by the owner; no automatic sharing/voting on revisit.
alter table public.questions add column planned boolean not null default false;
alter table public.questions add constraint questions_planned_closed check
  (not planned or (submission_status='closed' and workflow_mode='collect' and timer_ends_at is null and revealed_at is null));

-- All planned prompts are validated before any room creation; atomic batch.
create function public.postit_create_planned_board(p_text text,p_identity text,p_display text,p_more text[])
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb; rid uuid;
begin
  if not postit3k_private.is_facilitator() then return jsonb_build_object('error','forbidden'); end if;
  if p_more is null or cardinality(p_more)>29 or exists(select from unnest(p_more) x(t)
    where t is null or char_length(btrim(t)) not between 1 and 2000 or t !~ '[^[:space:]]') then
    return jsonb_build_object('error','invalid_plan'); end if;
  result:=public.postit_create_board(p_text,p_identity,p_display);
  if result?'error' then return result; end if;
  rid:=(result->>'room_id')::uuid;
  insert into public.questions(room_id,question_text,display_order,display_mode,submission_status,planned)
    select rid,btrim(t),ord::integer,p_display,'closed',true
    from unnest(p_more) with ordinality x(t,ord);
  return result;
end; $$;

-- Append without publishing or changing the active question.
create function public.postit_append_question(p_room uuid,p_current uuid,p_text text,p_display text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.rooms; qid uuid; pos integer;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  if p_text is null or char_length(btrim(p_text)) not between 1 and 2000 or p_text !~ '[^[:space:]]'
      or p_display is null or p_display not in ('hidden','moderated') then return jsonb_build_object('error','invalid_question'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then return jsonb_build_object('error','room_unavailable'); end if;
  if r.active_question_id is distinct from p_current then return jsonb_build_object('error','question_changed'); end if;
  if (select count(*) from public.questions where room_id=r.id)>=30 then return jsonb_build_object('error','question_limit'); end if;
  select coalesce(max(display_order),-1)+1 into pos from public.questions where room_id=r.id;
  insert into public.questions(room_id,question_text,display_order,display_mode,submission_status,planned)
    values(r.id,btrim(p_text),pos,p_display,'closed',true) returning id into qid;
  return jsonb_build_object('question_id',qid);
end; $$;

-- Atomic switch. Close the outgoing round, clear its timer, and never show
-- old responses or reopen voting automatically on a revisit. A planned
-- round starts Collect; a visited round starts Organise with sharing off.
create function public.postit_select_question(p_room uuid,p_current uuid,p_target uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then return jsonb_build_object('error','room_unavailable'); end if;
  if r.active_question_id is distinct from p_current then return jsonb_build_object('error','question_changed'); end if;
  select * into q from public.questions where room_id=r.id and id=p_target for update;
  if q.id is null then return jsonb_build_object('error','question_unavailable'); end if;
  if q.id=r.active_question_id and not q.planned then return jsonb_build_object('question_id',q.id,'mode',q.workflow_mode); end if;
  update public.questions set submission_status='closed',timer_ends_at=null where id=r.active_question_id and room_id=r.id;
  update public.questions set planned=false,timer_ends_at=null,
    submission_status=case when q.planned then 'open' else 'closed' end,
    workflow_mode=case when q.planned then 'collect' else 'organise' end
    where id=q.id and room_id=r.id;
  update public.rooms set active_question_id=q.id,show_responses=false where id=r.id;
  return jsonb_build_object('question_id',q.id,'mode',case when q.planned then 'collect' else 'organise' end);
end; $$;

-- Preserve the original immediate new-question action, with the same
-- bounded planner rules and atomic append + activation.
create or replace function public.postit_next_question(p_room uuid,p_text text,p_display text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.rooms; result jsonb; qid uuid;
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() then return jsonb_build_object('error','room_unavailable'); end if;
  result:=public.postit_append_question(r.id,r.active_question_id,p_text,p_display);
  if result?'error' then return result; end if;
  qid:=(result->>'question_id')::uuid;
  return public.postit_select_question(r.id,r.active_question_id,qid);
end; $$;

revoke all on function public.postit_create_planned_board(text,text,text,text[]),
  public.postit_append_question(uuid,uuid,text,text),public.postit_select_question(uuid,uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function public.postit_create_planned_board(text,text,text,text[]),
  public.postit_append_question(uuid,uuid,text,text),public.postit_select_question(uuid,uuid,uuid)
  to authenticated;

-- The owner-only snapshot includes the sequence, not the participant snapshot.
create or replace function public.postit_host_state(p_room uuid,p_question uuid default null,p_before timestamptz default null,p_before_id uuid default null,p_limit integer default 100)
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
    'participation_mode',r.participation_mode,'question',to_jsonb(q),'notes',ns,
    'joined_count',(select count(*) from public.participants where room_id=r.id),
    'submission_count',(select count(*) from public.notes where room_id=r.id and question_id=q.id),
    'approved_count',(select count(*) from public.notes where room_id=r.id and question_id=q.id and moderation_status='approved'),
    'review_count',(select count(*) from public.notes where room_id=r.id and question_id=q.id and moderation_status in ('pending','held')),
    'rounds',(select coalesce(jsonb_agg(to_jsonb(x) order by x.display_order),'[]'::jsonb) from
      (select id,question_text,display_order,planned,display_mode,workflow_mode from public.questions where room_id=r.id) x),
    'server_time',clock_timestamp());
end; $$;
