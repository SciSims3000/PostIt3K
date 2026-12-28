-- Additive facilitator tools; apply after Phase 2 and hosted preflight.
-- Counts are owner-only, not presence tracking. No broader table grants.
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
    'server_time',clock_timestamp());
end; $$;


-- Owner may export approved results from retained rooms, including earlier
-- questions, but never held, pending, rejected notes, participant/voter IDs.
-- One atomic snapshot per room, bounded to avoid silent truncation.
create function public.postit_export_room(p_room uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r public.rooms; results jsonb; total bigint;
begin
  if not postit3k_private.owns_room(p_room,false) then return jsonb_build_object('error','forbidden'); end if;
  select * into r from public.rooms where id=p_room and facilitator_id=auth.uid() for share;
  if r.id is null or coalesce(r.closed_at,r.expires_at)<=clock_timestamp()-interval '168 hours' then
    return jsonb_build_object('error','room_unavailable'); end if;
  -- Limit and count in the same SELECT snapshot to prevent racing inserts
  -- from bypassing the cap. No partial export is returned.
  select count(*),coalesce(jsonb_agg(to_jsonb(x) order by x.round,x.created_at,x.id),'[]'::jsonb)
    into total,results from (
      select n.id,q.display_order+1 as round,q.question_text as question,n.response_text as idea,
        case when r.participation_mode='named' then n.display_name end as name,
        coalesce(p.group_name,'') as "group",n.colour,n.created_at,
        (select count(*) from postit3k_private.votes v where v.note_id=n.id) as votes
      from public.notes n join public.questions q on q.id=n.question_id and q.room_id=n.room_id
      left join postit3k_private.placements p on p.note_id=n.id
      where n.room_id=r.id and n.moderation_status='approved' and q.display_mode<>'hidden'
      order by q.display_order,n.created_at,n.id limit 5001
    ) x;
  if total>5000 then return jsonb_build_object('error','export_limit'); end if;
  return jsonb_build_object('room',r.title,'room_id',r.id,'created_at',r.created_at,'rows',results);
end; $$;

-- The retention rule matches the existing owner RLS. Do not expose codes
-- for closed or expired rooms, and do not list another facilitator's rooms.
create function public.postit_retained_rooms() returns jsonb
language plpgsql security definer set search_path='' as $$
declare results jsonb;
begin
  if not postit3k_private.is_facilitator() then return jsonb_build_object('error','forbidden'); end if;
  select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc,x.id),'[]'::jsonb) into results
  from (select id,title,created_at,
    case when status='open' and expires_at>clock_timestamp() then 'open' else 'closed' end as status,
    case when status='open' and expires_at>clock_timestamp() then joining_code end as joining_code
    from public.rooms where facilitator_id=auth.uid() and coalesce(closed_at,expires_at)>clock_timestamp()-interval '168 hours'
    order by created_at desc,id limit 20) x;
  return results;
end; $$;
revoke all on function public.postit_export_room(uuid),public.postit_retained_rooms() from public,anon,authenticated,service_role;
grant execute on function public.postit_export_room(uuid),public.postit_retained_rooms() to authenticated;

-- Atomic merge, scoped to the active Organise round.
create or replace function public.postit_group(p_room uuid,p_question uuid,p_action text,p_group text,p_new text default null,p_note uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.rooms; q public.questions; g text:=btrim(p_group); ng text:=btrim(p_new);
begin
  if not postit3k_private.owns_room(p_room,true) then return jsonb_build_object('error','forbidden'); end if;
  select * into r from public.rooms where id=p_room for update;
  if r.id is null or r.status<>'open' or r.expires_at<=clock_timestamp() or r.active_question_id is distinct from p_question then
    return jsonb_build_object('error','question_unavailable'); end if;
  select * into q from public.questions where id=p_question and room_id=r.id for update;
  if q.id is null or q.workflow_mode<>'organise' then return jsonb_build_object('error','organise_required'); end if;
  if p_action in ('add','rename') and (ng is null or ng !~ '[^[:space:]]' or char_length(ng) not between 1 and 45 or lower(ng)='ungrouped'
    or exists(select from unnest(q.board_groups) as x(name) where lower(name)=lower(ng))) then
    return jsonb_build_object('error','invalid_group'); end if;
  if p_action='add' and cardinality(q.board_groups)<12 then
    update public.questions set board_groups=array_append(board_groups,ng) where id=q.id;
  elsif p_action='rename' and g=any(q.board_groups) then
    update public.questions set board_groups=array_replace(board_groups,g,ng) where id=q.id;
    update postit3k_private.placements set group_name=ng where question_id=q.id and group_name=g;
  elsif p_action='merge' and g=any(q.board_groups) and ng=any(q.board_groups) and ng<>g then
    update postit3k_private.placements set group_name=ng where question_id=q.id and group_name=g;
    update public.questions set board_groups=array_remove(board_groups,g) where id=q.id;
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

