-- Move responders may lock a visible dock for revision checks even when
-- their role has no general dock update permission.
create function dock_private.lock_dock_for_move_response(p_dock_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  snapshot jsonb;
begin
  if not coalesce(dock_private.can('view_board') and dock_private.can('respond_moves'),false) then
    raise exception 'Driver action permission required' using errcode='42501';
  end if;
  select to_jsonb(d) into snapshot from public.docks d where id=p_dock_id for update;
  return snapshot;
end $$;

revoke all on function dock_private.lock_dock_for_move_response(uuid) from public,anon;
grant execute on function dock_private.lock_dock_for_move_response(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.guarded_dock_action(p_action text, p_args jsonb, p_expected jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare ids uuid[];rid uuid;current_row jsonb;snapshots jsonb:='{}';result jsonb;result_rows jsonb;h public.dock_history%rowtype;conflict boolean:=false;reason text;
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
 if coalesce(cardinality(ids),0) not between 1 and 100 then raise exception 'No docks selected';end if;
 for rid in select distinct x from unnest(ids) x where x is not null order by x loop
  if p_action in ('respond_dock_activity','complete_seal_check') then
   current_row:=dock_private.lock_dock_for_move_response(rid);
  else
   select to_jsonb(d) into current_row from public.docks d where id=rid for update;
  end if;
  if current_row is null then raise exception 'Dock unavailable or permission denied' using errcode='42501';end if;
  snapshots:=jsonb_set(snapshots,array[rid::text],current_row);
  if not (p_expected ? rid::text) or (p_expected->>rid::text)::bigint is distinct from (current_row->>'edit_revision')::bigint then conflict:=true;end if;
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
