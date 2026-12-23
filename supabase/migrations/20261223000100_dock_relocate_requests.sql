-- Relocate is a dock instruction so the trailer's actual status transfers intact.
alter table public.docks drop constraint docks_instruction_type_check,
  add constraint docks_instruction_type_check check (instruction_type in ('Move','Adjust','Seal Check','Swap','Relocate'));
alter table public.dock_history drop constraint dock_history_new_instruction_type_check,
  add constraint dock_history_new_instruction_type_check check (new_instruction_type in ('Move','Adjust','Seal Check','Swap','Relocate'));
alter table public.dock_history drop constraint dock_history_old_instruction_type_check,
  add constraint dock_history_old_instruction_type_check check (old_instruction_type in ('Move','Adjust','Seal Check','Swap','Relocate'));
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
if kind in ('Move','Relocate') and h.new_move_to_dock_number is null then
 if p_destination_dock_id is null then raise exception 'Choose a destination dock to complete this move';end if;
 select * into d from public.docks where id=p_destination_dock_id for update;
 if not found or d.id=s.id or d.status<>'Open Dock' or d.is_hidden then raise exception 'Choose an open destination dock';end if;
 if kind='Move' and d.building is distinct from h.new_move_to_building then raise exception 'Choose an open destination dock in the requested building';end if;
 if kind='Relocate' and (d.trailer_number is not null or d.instruction_type is not null or d.move_to_building is not null) then raise exception 'Choose an open destination dock without a trailer or active request';end if;
 if h.new_move_to_group is not null and not (h.new_move_to_group->'dock_ids' ? d.id::text) then raise exception 'Choose a destination dock in the requested grouping';end if;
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
CREATE OR REPLACE FUNCTION dock_private.complete_move_activity(p_history_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := auth.uid();
  v_email text := coalesce(auth.jwt() ->> 'email', '');
  v_now timestamptz := now();

  v_activity public.dock_history%rowtype;
  v_source public.docks%rowtype;
  v_destination public.docks%rowtype;
  v_destination_ids uuid[];

  v_type text;
  v_source_type text;
  v_transferred_status text;
  v_transferred_custom text;
begin
 if not dock_private.can('respond_moves') then raise exception 'Permission required: respond_moves' using errcode='42501';end if;
  if v_uid is null then
    raise exception 'Authentication required';
  end if;

  select *
  into v_activity
  from public.dock_history
  where id = p_history_id
  for update;

  if not found then
    raise exception 'Request activity % was not found', p_history_id;
  end if;

  v_type := coalesce(
    v_activity.new_instruction_type,
    case when v_activity.new_move_to_building is not null then 'Move' end
  );

  if v_activity.dock_id is null or v_type is null then
    raise exception 'Activity % is not an active request assignment', p_history_id;
  end if;

  if v_type = 'Seal Check' then
    raise exception 'Seal Check must be completed from the DONE button on the dock';
  end if;

  select *
  into v_source
  from public.docks
  where id = v_activity.dock_id
  for update;

  if not found then
    raise exception 'Source dock for activity % was not found', p_history_id;
  end if;

  v_source_type := coalesce(
    v_source.instruction_type,
    case when v_source.move_to_building is not null then 'Move' end
  );

  if v_source_type is distinct from v_type
     or v_source.move_to_building is distinct from v_activity.new_move_to_building
     or v_source.move_to_dock_number is distinct from v_activity.new_move_to_dock_number then
    raise exception 'This request is no longer the active instruction for the dock';
  end if;

  if v_source.move_to_group is distinct from v_activity.new_move_to_group then raise exception 'This grouping request is no longer active';end if;
  v_transferred_status := v_source.status;
  v_transferred_custom := v_source.custom_status_text;

  if v_type in ('Move','Relocate') then
    if v_activity.new_move_to_building is null then
      raise exception 'Move request is missing a destination building';
    end if;

    if v_activity.new_move_to_dock_number is null then raise exception 'Choose a destination dock before completing this move'; end if;

    -- Specific-dock Move: transfer the source status to the destination.
    if v_activity.new_move_to_dock_number is not null then
      select array_agg(id order by id)
      into v_destination_ids
      from public.docks
      where building = v_activity.new_move_to_building
        and dock_number = v_activity.new_move_to_dock_number;

      if coalesce(cardinality(v_destination_ids), 0) = 0 then
        raise exception 'Destination Building %, Dock % was not found',
          v_activity.new_move_to_building,
          v_activity.new_move_to_dock_number;
      end if;

      if cardinality(v_destination_ids) > 1 then
        raise exception 'Destination Building %, Dock % is ambiguous',
          v_activity.new_move_to_building,
          v_activity.new_move_to_dock_number;
      end if;

      select *
      into v_destination
      from public.docks
      where id = v_destination_ids[1]
      for update;

      if v_destination.id = v_source.id then
        raise exception 'Source and destination dock cannot be the same';
      end if;

      if v_type='Relocate' and (v_destination.status<>'Open Dock' or v_destination.is_hidden
          or v_destination.trailer_number is not null or v_destination.instruction_type is not null
          or v_destination.move_to_building is not null) then
        raise exception 'Choose an open destination dock without a trailer or active request';
      end if;

      update public.docks
      set
        status = v_transferred_status,
        trailer_number = v_source.trailer_number,
        custom_status_text = case
          when v_transferred_status = 'Custom' then v_transferred_custom
          else null
        end,
        updated_by = v_uid,
        updated_by_email = v_email
      where id = v_destination.id;
    end if;

    -- Corrected workflow: the trailer left the source dock, so it becomes OPEN.
    update public.docks
    set
      status = 'Open Dock',
      trailer_number = null,
      custom_status_text = null,
      instruction_type = null,
      move_to_building = null,
      move_to_dock_number = null,
      move_instruction_at = null,
      move_timer_paused_at = null,
      move_timer_paused_ms = 0,
      updated_by = v_uid,
      updated_by_email = v_email
    where id = v_source.id;

  elsif v_type = 'Swap' then
    -- Reject an old activity entry if this pair was requested again.
    if v_activity.activity_status = 'Done' or exists (
      select 1 from public.dock_history h
      where h.dock_id = v_source.id and h.id > v_activity.id
        and (h.new_instruction_type,h.new_move_to_building,h.new_move_to_dock_number)
          is distinct from (h.old_instruction_type,h.old_move_to_building,h.old_move_to_dock_number)
    ) then
      raise exception 'This swap is no longer the active request';
    end if;

    select * into strict v_destination
    from public.docks
    where building = v_activity.new_move_to_building
      and dock_number = v_activity.new_move_to_dock_number
    for update;

    if v_source.id = v_destination.id or v_source.is_hidden or v_destination.is_hidden
       or v_source.status = 'Open Dock' or v_destination.status = 'Open Dock'
       or v_destination.instruction_type is not null or v_destination.move_to_building is not null then
      raise exception 'Both docks must still be occupied and visible, and the destination must have no active request';
    end if;

    -- A single statement exchanges both assignments under the deferred trailer uniqueness constraint.
    update public.docks d
    set status = other.status,
        trailer_number = other.trailer_number,
        custom_status_text = other.custom_status_text,
        load_number = other.load_number,
        carrier = other.carrier,
        destination = other.destination,
        scheduled_departure = other.scheduled_departure,
        instruction_type = null,
        move_to_building = null,
        move_to_dock_number = null,
        move_to_group = null,
        move_instruction_at = null,
        move_timer_paused_at = null,
        move_timer_paused_ms = 0,
        updated_by = v_uid,
        updated_by_email = v_email
    from public.docks other
    where (d.id,other.id) in ((v_source.id,v_destination.id),(v_destination.id,v_source.id));

  elsif v_type = 'Adjust' then
    -- Adjust completes at the same dock; retain the dock's trailer status.
    update public.docks
    set
      instruction_type = null,
      move_to_building = null,
      move_to_dock_number = null,
      move_instruction_at = null,
      move_timer_paused_at = null,
      move_timer_paused_ms = 0,
      updated_by = v_uid,
      updated_by_email = v_email
    where id = v_source.id;

  else
    raise exception 'Unsupported request type: %', v_type;
  end if;

  update public.dock_history
  set
    activity_status = 'Done',
    activity_status_changed_at = v_now,
    activity_status_changed_by = v_uid,
    activity_status_changed_by_email = v_email,
    activity_last_at = v_now
  where id = p_history_id;

  return jsonb_build_object(
    'request_type', v_type,
    'source_dock_id', v_source.id,
    'source_new_status', case v_type when 'Move' then 'Open Dock' when 'Relocate' then 'Open Dock' when 'Swap' then v_destination.status else v_source.status end,
    'destination_dock_id', case
      when v_type in ('Move','Swap','Relocate') and v_activity.new_move_to_dock_number is not null then v_destination.id
      else null
    end,
    'transferred_status', case when v_type in ('Move','Swap','Relocate') then v_transferred_status else null end
  );
end;
$function$;
