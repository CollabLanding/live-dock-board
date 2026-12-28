-- Guard writes against intervening changes that affect the fields the action depends on.
create function edit_private.dock_fields_unchanged(p_id uuid,p_expected bigint,p_current bigint,p_fields text[])
returns boolean
language sql stable security definer set search_path to ''
as $function$
 select coalesce(auth.uid() is not null and p_expected>=0 and p_current>p_expected
   and count(distinct a.current_revision)=p_current-p_expected
   and bool_and(jsonb_typeof(a.requested)='object' and not (a.requested ?| p_fields)),false)
 from public.edit_attempts a
 where a.table_name='docks' and a.record_id=p_id and a.outcome='applied' and a.operation='update'
   and a.current_revision>p_expected and a.current_revision<=p_current;
$function$;
revoke all on function edit_private.dock_fields_unchanged(uuid,bigint,bigint,text[]) from public,anon;
grant execute on function edit_private.dock_fields_unchanged(uuid,bigint,bigint,text[]) to authenticated;

CREATE OR REPLACE FUNCTION public.guarded_edit(p_table text, p_ids uuid[], p_expected jsonb, p_patch jsonb DEFAULT '{}'::jsonb, p_operation text DEFAULT 'update'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare rid uuid; row_json jsonb; snapshots jsonb:='{}'; results jsonb:='[]'; cols text; conflict boolean:=false; reason text; rev bigint; relevant text[];
begin
 if auth.uid() is null then raise exception 'Sign in required' using errcode='42501';end if;
 if p_table not in ('docks') or p_operation not in ('update','delete') or coalesce(cardinality(p_ids),0) not between 1 and 100 then raise exception 'Invalid edit request';end if;
 select coalesce(array_agg(k) filter (where k not in ('updated_at','updated_by','updated_by_email')),array[]::text[]) into relevant
 from jsonb_object_keys(case when jsonb_typeof(p_patch)='object' then p_patch else '{}'::jsonb end) k;
 if relevant && (array['status','custom_status_text','empty_availability','trailer_number','is_hidden']||array['load_number','carrier','destination','scheduled_departure']) then relevant:=relevant||array['status','custom_status_text','empty_availability','trailer_number','is_hidden']||array['load_number','carrier','destination','scheduled_departure'];end if;
 if relevant && array['instruction_type','move_to_building','move_to_dock_number','move_to_group','move_instruction_at'] then relevant:=relevant||array['instruction_type','move_to_building','move_to_dock_number','move_to_group','move_instruction_at']||array['status','custom_status_text','empty_availability','trailer_number','is_hidden']||array['load_number','carrier','destination','scheduled_departure'];end if;
 for rid in select distinct x from unnest(p_ids) x order by x loop
  execute format('select to_jsonb(t) from public.%I t where id=$1 for update',p_table) into row_json using rid;
  if row_json is null then raise exception 'Record unavailable or permission denied' using errcode='42501';end if;
  snapshots:=jsonb_set(snapshots,array[rid::text],row_json);
  rev:=(row_json->>'edit_revision')::bigint;
  if (p_expected->>rid::text)::bigint is distinct from rev and
    (p_operation<>'update' or not edit_private.dock_fields_unchanged(rid,(p_expected->>rid::text)::bigint,rev,relevant))
  then conflict:=true;end if;
 end loop;
 if conflict then
  for rid in select distinct x from unnest(p_ids) x loop
   row_json:=snapshots->rid::text;
   perform edit_private.record_attempt(p_table,rid,'conflict',p_operation,(p_expected->>rid::text)::bigint,(row_json->>'edit_revision')::bigint,p_patch,row_json,'Record changed after it was opened; no changes applied.');
  end loop;
  return jsonb_build_object('ok',false,'conflict',true,'current',snapshots,'message','Another user changed this record after you opened it. Your attempt was recorded. Review the latest version before applying your changes.');
 end if;
 begin
  if p_operation='update' then
   if jsonb_typeof(p_patch)<>'object' or p_patch='{}'::jsonb then raise exception 'Empty edit';end if;
   if exists(select 1 from jsonb_object_keys(p_patch) k where k in ('id','created_at','created_by','created_by_name','move_number','edit_revision') or not exists(select 1 from information_schema.columns c where c.table_schema='public' and c.table_name=p_table and c.column_name=k)) then raise exception 'Protected or unknown field';end if;
   select string_agg(format('%I=(jsonb_populate_record(null::public.%I,$1)).%I',k,p_table,k),',') into cols from jsonb_object_keys(p_patch) k;
  end if;
  for rid in select distinct x from unnest(p_ids) x order by x loop
   if p_operation='delete' then execute format('delete from public.%I where id=$1 returning to_jsonb(%I.*)',p_table,p_table) into row_json using rid;
   else execute format('update public.%I set %s where id=$2 returning to_jsonb(%I.*)',p_table,cols,p_table) into row_json using p_patch,rid;end if;
   if row_json is null then raise exception 'Edit permission denied' using errcode='42501';end if;
   results:=results||jsonb_build_array(row_json);
  end loop;
 exception when others then
  reason:=sqlerrm;
  for rid in select distinct x from unnest(p_ids) x loop
   row_json:=snapshots->rid::text;
   perform edit_private.record_attempt(p_table,rid,'rejected',p_operation,(p_expected->>rid::text)::bigint,(row_json->>'edit_revision')::bigint,p_patch,row_json,reason);
  end loop;
  return jsonb_build_object('ok',false,'message',reason);
 end;
 return jsonb_build_object('ok',true,'rows',results);
end $function$;

CREATE OR REPLACE FUNCTION public.guarded_dock_action(p_action text, p_args jsonb, p_expected jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare ids uuid[];rid uuid;current_row jsonb;snapshots jsonb:='{}';result jsonb;result_rows jsonb;h public.dock_history%rowtype;conflict boolean:=false;reason text;relevant text[];
begin
 if auth.uid() is null then raise exception 'Sign in required' using errcode='42501';end if;
 if p_action not in ('set_docks_hidden','assign_dock_trailer','release_dock_trailer','complete_seal_check','respond_dock_activity','save_dock_details') then raise exception 'Invalid dock action';end if;
 -- Match the existing trailer-assignment lock order.
 if p_action in ('assign_dock_trailer','release_dock_trailer') then perform pg_advisory_xact_lock(7130132026);end if;
 if p_action='set_docks_hidden' then select array_agg(value::uuid) into ids from jsonb_array_elements_text(p_args->'p_dock_ids');
 elsif p_action='save_dock_details' then ids:=array[(p_args->>'p_id')::uuid];
 elsif p_action='respond_dock_activity' then
  select * into h from public.dock_history where id=(p_args->>'p_history_id')::bigint;
  if not found then raise exception 'Activity unavailable';end if;
  ids:=array[h.dock_id];
  if p_args->>'p_destination_dock_id' is not null then ids:=array_append(ids,(p_args->>'p_destination_dock_id')::uuid);
  elsif h.new_move_to_building is not null and h.new_move_to_dock_number is not null then
   select array_append(ids,id) into ids from public.docks where building=h.new_move_to_building and dock_number=h.new_move_to_dock_number limit 1;
  end if;
 else
  ids:=array[(p_args->>'p_dock_id')::uuid];
  if p_action='assign_dock_trailer' then
   select ids||coalesce(array_agg(id),'{}'::uuid[]) into ids from public.docks where trailer_number=p_args->>'p_trailer_number';
  end if;
 end if;
 relevant:=case p_action
  when 'set_docks_hidden' then array['is_hidden']
  when 'save_dock_details' then array['notes','is_hidden']
  when 'assign_dock_trailer' then array['status','custom_status_text','empty_availability','trailer_number','is_hidden']||array['instruction_type','move_to_building','move_to_dock_number','move_to_group','move_instruction_at']||array['load_number','carrier','destination','scheduled_departure']
  when 'release_dock_trailer' then array['status','custom_status_text','empty_availability','trailer_number','is_hidden']||array['instruction_type','move_to_building','move_to_dock_number','move_to_group','move_instruction_at']||array['load_number','carrier','destination','scheduled_departure']
  when 'respond_dock_activity' then case when p_args->>'p_status'='Done' then array['status','custom_status_text','empty_availability','trailer_number','is_hidden']||array['instruction_type','move_to_building','move_to_dock_number','move_to_group','move_instruction_at']||array['load_number','carrier','destination','scheduled_departure']
     else array['instruction_type','move_to_building','move_to_dock_number','move_to_group','move_instruction_at']||array['is_hidden','move_timer_paused_at','move_timer_paused_ms'] end
  else array['status','custom_status_text','empty_availability','trailer_number','is_hidden']||array['instruction_type','move_to_building','move_to_dock_number','move_to_group','move_instruction_at']||array['load_number','carrier','destination','scheduled_departure'] end;
 if coalesce(cardinality(ids),0) not between 1 and 100 then raise exception 'No docks selected';end if;
 for rid in select distinct x from unnest(ids) x where x is not null order by x loop
  if p_action in ('respond_dock_activity','complete_seal_check') then
   current_row:=dock_private.lock_dock_for_move_response(rid);
  else
   select to_jsonb(d) into current_row from public.docks d where id=rid for update;
  end if;
  if current_row is null then raise exception 'Dock unavailable or permission denied' using errcode='42501';end if;
  snapshots:=jsonb_set(snapshots,array[rid::text],current_row);
  if (p_expected->>rid::text)::bigint is distinct from (current_row->>'edit_revision')::bigint
    and (p_action='save_dock_details' or not edit_private.dock_fields_unchanged(rid,(p_expected->>rid::text)::bigint,(current_row->>'edit_revision')::bigint,relevant))
  then conflict:=true;end if;
 end loop;
 if conflict then
  for rid in select distinct x from unnest(ids) x where x is not null loop
   current_row:=snapshots->rid::text;
   perform edit_private.record_attempt('docks',rid,'conflict',p_action,(p_expected->>rid::text)::bigint,(current_row->>'edit_revision')::bigint,p_args,current_row,'Dock changed after it was opened; action not applied.');
  end loop;
  return jsonb_build_object('ok',false,'conflict',true,'current',snapshots,'message','Another user changed this dock. Your attempt was recorded. Review the latest version before trying again.');
 end if;
 begin
  case p_action
  when 'set_docks_hidden' then select coalesce(jsonb_agg(to_jsonb(d)),'[]') into result from public.set_docks_hidden(ids,(p_args->>'p_hidden')::boolean) d;
  when 'save_dock_details' then select to_jsonb(d) into result from public.save_dock_details((p_args->>'p_id')::uuid,p_args->>'p_notes',(p_args->>'p_is_hidden')::boolean,(p_args->>'p_expected_updated_at')::timestamptz) d;
  when 'assign_dock_trailer' then perform public.assign_dock_trailer((p_args->>'p_dock_id')::uuid,p_args->>'p_trailer_number');
  when 'release_dock_trailer' then perform public.release_dock_trailer((p_args->>'p_dock_id')::uuid,p_args->>'p_expected_trailer_number');
  when 'complete_seal_check' then result:=public.complete_seal_check((p_args->>'p_dock_id')::uuid);
  when 'respond_dock_activity' then result:=public.respond_dock_activity((p_args->>'p_history_id')::bigint,p_args->>'p_status',(p_args->>'p_destination_dock_id')::uuid);
  end case;
 exception when others then
  reason:=sqlerrm;
  for rid in select distinct x from unnest(ids) x where x is not null loop
   current_row:=snapshots->rid::text;
   perform edit_private.record_attempt('docks',rid,'rejected',p_action,(p_expected->>rid::text)::bigint,(current_row->>'edit_revision')::bigint,p_args,current_row,reason);
  end loop;
  return jsonb_build_object('ok',false,'message',reason);
 end;
 select coalesce(jsonb_agg(to_jsonb(d)),'[]') into result_rows from public.docks d where id=any(ids);
 return jsonb_build_object('ok',true,'result',result,'rows',result_rows);
end $function$;
