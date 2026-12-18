create function public.get_pending_dock_requests()
returns setof public.dock_history
language sql stable security definer set search_path='' as $function$
  select request.*
  from public.docks d
  cross join lateral (
    select h.*
    from public.dock_history h
    where h.dock_id=d.id
      and coalesce(h.new_instruction_type,case when h.new_move_to_building is not null then 'Move' end)
        is not distinct from coalesce(d.instruction_type,case when d.move_to_building is not null then 'Move' end)
      and (h.new_move_to_building,h.new_move_to_dock_number,h.new_move_to_group)
        is not distinct from (d.move_to_building,d.move_to_dock_number,d.move_to_group)
      and (coalesce(h.old_instruction_type,case when h.old_move_to_building is not null then 'Move' end),
           h.old_move_to_building,h.old_move_to_dock_number,h.old_move_to_group)
        is distinct from
          (coalesce(h.new_instruction_type,case when h.new_move_to_building is not null then 'Move' end),
           h.new_move_to_building,h.new_move_to_dock_number,h.new_move_to_group)
    order by h.changed_at desc,h.id desc
    limit 1
  ) request
  where dock_private.can('view_activity')
    and (d.instruction_type is not null or d.move_to_building is not null)
    and request.activity_status is distinct from 'Done'
  order by request.changed_at,request.id;
$function$;
revoke all on function public.get_pending_dock_requests() from public,anon,authenticated;
grant execute on function public.get_pending_dock_requests() to authenticated;
