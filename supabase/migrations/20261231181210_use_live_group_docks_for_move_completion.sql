create function dock_private.move_group_dock_ids(p_group jsonb,p_building integer)
returns jsonb language sql stable set search_path=''
as $$
  select coalesce(
    (select to_jsonb(g.dock_ids) from public.dock_groups g
     where g.id::text=p_group->>'id' and g.building=p_building
       and (p_group->>'kind') is distinct from 'dock_choices'),
    p_group->'dock_ids','[]'::jsonb
  );
$$;
revoke execute on function dock_private.move_group_dock_ids(jsonb,integer) from public,anon;
grant execute on function dock_private.move_group_dock_ids(jsonb,integer) to authenticated;

CREATE OR REPLACE FUNCTION dock_private.validate_group_move()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare g public.dock_groups; candidate_count integer; available_count integer; title text; ids jsonb;
begin
 if new.move_to_group->>'kind'='dock_choices' and new.instruction_type in ('Move','Swap') and new.move_to_building is not null then
  if (new.instruction_type,new.move_to_building,new.move_to_dock_number,new.move_to_group)
    is not distinct from (old.instruction_type,old.move_to_building,old.move_to_dock_number,old.move_to_group) then return new; end if;
  if current_user not in ('postgres','supabase_admin') and not dock_private.can('request_moves') then
   raise exception 'Move request access required' using errcode='42501';
  end if;
  if new.move_to_dock_number is not null or jsonb_typeof(new.move_to_group->'dock_ids') is distinct from 'array'
     or new.instruction_type='Swap' and (new.status='Open Dock' or new.is_hidden) then
   raise exception 'Choose valid destination docks';
  end if;
  select count(distinct candidate.value) into candidate_count
  from jsonb_array_elements_text(new.move_to_group->'dock_ids') candidate;
  select count(*),jsonb_agg(d.id order by d.building,d.dock_number),
   string_agg('B'||d.building||' '||case when d.building=200 and d.dock_number between 56 and 58 then 'Wall '||(59-d.dock_number) else 'D'||d.dock_number end,
     ', ' order by d.building,d.dock_number)
  into available_count,ids,title
  from public.docks d
  where new.move_to_group->'dock_ids' ? d.id::text and d.id<>new.id and not d.is_hidden
    and (new.instruction_type='Move' or (d.status<>'Open Dock' and d.instruction_type is null and d.move_to_building is null));
  if candidate_count<2 or available_count<>candidate_count then raise exception 'Choose at least two eligible destination docks';end if;
  new.move_to_group:=jsonb_build_object('kind','dock_choices','dock_ids',ids,'title',title);
  return new;
 end if;
 if new.instruction_type is distinct from 'Move' or new.move_to_building is null then new.move_to_group:=null;end if;
 if new.move_to_group is distinct from old.move_to_group and new.move_to_group is not null then
 if current_user not in ('postgres','supabase_admin') and not dock_private.can('request_moves') then raise exception 'Move request access required' using errcode='42501';end if;
 select * into g from public.dock_groups where id=(new.move_to_group->>'id')::uuid;
 if not found or g.building<>new.move_to_building then raise exception 'Grouping is unavailable for this building';end if;
 new.move_to_group:=jsonb_build_object('id',g.id,'title',g.title,'dock_ids',g.dock_ids);
 end if;
 if new.move_to_group is not null and new.move_to_dock_number is not null
 and (new.move_to_building,new.move_to_dock_number,new.move_to_group)
   is distinct from (old.move_to_building,old.move_to_dock_number,old.move_to_group)
 and not exists(select 1 from public.docks d where d.building=new.move_to_building and d.dock_number=new.move_to_dock_number
   and dock_private.move_group_dock_ids(new.move_to_group,new.move_to_building) ? d.id::text) then raise exception 'Choose a destination dock in the requested grouping';end if;
 return new;
end $function$;

CREATE OR REPLACE FUNCTION dock_private.respond(p_history_id bigint, p_status text, p_destination_dock_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare h public.dock_history%rowtype;s public.docks%rowtype;d public.docks%rowtype;now_at timestamptz:=now();actor_email text:=auth.jwt()->>'email';kind text;begin
if not dock_private.can('respond_moves') then raise exception 'Driver action permission required' using errcode='42501';end if;
if p_status is null or p_status not in ('On It','Done','Need Clarification') then raise exception 'Choose On It, Done, or Need Clarification';end if;
select * into h from public.dock_history where id=p_history_id for update;if not found then raise exception 'Move request not found';end if;
if h.activity_status='Done' then raise exception 'This request is already completed';end if;
select * into s from public.docks where id=h.dock_id for update;if not found then raise exception 'Source dock not found';end if;
kind:=coalesce(h.new_instruction_type,case when h.new_move_to_building is not null then 'Move' end);
if kind is null or (coalesce(s.instruction_type,case when s.move_to_building is not null then 'Move' end),s.move_to_building,s.move_to_dock_number) is distinct from (kind,h.new_move_to_building,h.new_move_to_dock_number) then raise exception 'This request is no longer active';end if;
if s.move_to_group is distinct from h.new_move_to_group then raise exception 'This grouping request is no longer active';end if;
if kind='Relocate' and (s.status='Open Dock' or s.is_hidden or exists (
 select 1 from public.dock_history newer where newer.dock_id=s.id and newer.id>h.id
 and (newer.old_instruction_type,newer.old_move_to_building,newer.old_move_to_dock_number,newer.old_move_to_group)
 is distinct from (newer.new_instruction_type,newer.new_move_to_building,newer.new_move_to_dock_number,newer.new_move_to_group)
)) then raise exception 'This Relocate request is no longer active';end if;
if p_status='Done' then
if kind='Seal Check' then return dock_private.complete_seal_check(s.id);end if;
if kind in ('Move','Swap') and h.new_move_to_group->>'kind'='dock_choices' then
 if p_destination_dock_id is null then raise exception 'Choose a destination dock to complete this request';end if;
 return dock_private.complete_move_activity(h.id,p_destination_dock_id);
end if;
if kind in ('Move','Relocate') and h.new_move_to_dock_number is null then
 if p_destination_dock_id is null then raise exception 'Choose a destination dock to complete this move';end if;
 select * into d from public.docks where id=p_destination_dock_id for update;
 if not found or d.id=s.id or d.status<>'Open Dock' or d.is_hidden then raise exception 'Choose an open destination dock';end if;
 if kind='Move' and d.building is distinct from h.new_move_to_building then raise exception 'Choose an open destination dock in the requested building';end if;
 if kind='Relocate' and (d.trailer_number is not null or d.instruction_type is not null or d.move_to_building is not null) then raise exception 'Choose an open destination dock without a trailer or active request';end if;
 if h.new_move_to_group is not null and (
   d.trailer_number is not null or d.instruction_type is not null or d.move_to_building is not null
   or not (dock_private.move_group_dock_ids(h.new_move_to_group,h.new_move_to_building) ? d.id::text)
 ) then raise exception 'Choose a destination dock in the requested grouping';end if;
 update public.docks set move_to_building=d.building,move_to_dock_number=d.dock_number,updated_by=auth.uid(),updated_by_email=actor_email where id=s.id;
 update public.dock_history set new_move_to_building=d.building,new_move_to_dock_number=d.dock_number where id=h.id;
end if;
return dock_private.complete_move_activity(h.id);
end if;
update public.dock_history set activity_status=p_status,activity_status_changed_at=now_at,activity_status_changed_by=auth.uid(),activity_status_changed_by_email=actor_email,activity_last_at=now_at where id=h.id;
if p_status='On It' and s.move_timer_paused_at is null then update public.docks set move_timer_paused_at=now_at,updated_by=auth.uid(),updated_by_email=actor_email where id=s.id;
elsif p_status='Need Clarification' and s.move_timer_paused_at is not null then update public.docks set move_timer_paused_ms=coalesce(s.move_timer_paused_ms,0)+greatest(0,round(extract(epoch from(now_at-s.move_timer_paused_at))*1000))::bigint,move_timer_paused_at=null,updated_by=auth.uid(),updated_by_email=actor_email where id=s.id;end if;
return jsonb_build_object('status',p_status);
end;$function$;
