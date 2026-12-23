alter table public.docks add column empty_availability text
  check (empty_availability is null or (status='Empty Trailer' and empty_availability in ('In Use','Available')));
alter table public.dock_history
  add column old_empty_availability text,
  add column new_empty_availability text;

CREATE OR REPLACE FUNCTION dock_private.enforce_dock_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$begin
if current_user in ('postgres','supabase_admin') then return new;end if;
if new.id is distinct from old.id or (new.building,new.side,new.dock_number) is distinct from (old.building,old.side,old.dock_number) then raise exception 'Dock identity cannot be changed' using errcode='42501';end if;
if (new.status,new.custom_status_text,new.load_number,new.carrier,new.destination,new.notes,new.scheduled_departure) is distinct from (old.status,old.custom_status_text,old.load_number,old.carrier,old.destination,old.notes,old.scheduled_departure) and not dock_private.can('update_status') then raise exception 'Dock status access required' using errcode='42501';end if;
if new.status='Empty Trailer' and new.empty_availability is distinct from old.empty_availability
 and not dock_private.can('update_status') then
 raise exception 'Dock status access required' using errcode='42501';
end if;
if new.trailer_number is distinct from old.trailer_number
 and not (new.status='Open Dock' and old.status is distinct from new.status and new.trailer_number is null)
 and not dock_private.can('assign_trailers') then
 raise exception 'Trailer assignment access required' using errcode='42501';
end if;
if (new.instruction_type,new.move_to_building,new.move_to_dock_number,new.move_to_group,new.move_instruction_at,new.move_timer_paused_at,new.move_timer_paused_ms) is distinct from (old.instruction_type,old.move_to_building,old.move_to_dock_number,old.move_to_group,old.move_instruction_at,old.move_timer_paused_at,old.move_timer_paused_ms) and not dock_private.can('request_moves') then raise exception 'Move request access required' using errcode='42501';end if;
if new.is_hidden is distinct from old.is_hidden and not dock_private.can('hide_docks') then raise exception 'Hide dock access required' using errcode='42501';end if;
new.updated_by:=auth.uid();new.updated_by_email:=auth.jwt()->>'email';return new;end;$function$;

CREATE OR REPLACE FUNCTION public.touch_and_log_dock()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  new.updated_at := now();
  if new.status <> 'Empty Trailer' then new.empty_availability := null; end if;

  if old.status is not distinct from new.status
     and old.custom_status_text is not distinct from new.custom_status_text
     and old.empty_availability is not distinct from new.empty_availability
     and old.instruction_type is not distinct from new.instruction_type
     and old.move_to_building is not distinct from new.move_to_building
     and old.move_to_dock_number is not distinct from new.move_to_dock_number
     and old.move_instruction_at is not distinct from new.move_instruction_at
     and old.move_to_group is not distinct from new.move_to_group
  then
    return new;
  end if;

  insert into public.dock_history (
    dock_id,
    building,
    side,
    dock_number,
    old_status,
    new_status,
    trailer_number,
    load_number,
    changed_at,
    changed_by,
    changed_by_email,
    old_move_to_building,
    old_move_to_dock_number,
    new_move_to_building,
    new_move_to_dock_number,
    old_empty_availability,
    new_empty_availability,
    old_custom_status_text,
    new_custom_status_text,
    old_instruction_type,
    new_instruction_type,
    old_move_to_group,
    new_move_to_group
  )
  values (
    new.id,
    new.building,
    new.side,
    new.dock_number,
    old.status,
    new.status,
    new.trailer_number,
    new.load_number,
    now(),
    new.updated_by,
    new.updated_by_email,
    old.move_to_building,
    old.move_to_dock_number,
    new.move_to_building,
    new.move_to_dock_number,
    old.empty_availability,
    new.empty_availability,
    old.custom_status_text,
    new.custom_status_text,
    old.instruction_type,
    new.instruction_type,
    old.move_to_group,
    new.move_to_group
  );

  return new;
end;
$function$;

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
        empty_availability = v_source.empty_availability,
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
        empty_availability = other.empty_availability,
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
