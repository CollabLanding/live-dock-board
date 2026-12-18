create table dock_private.dock_request_order (
 singleton boolean primary key default true check(singleton),
 request_ids bigint[] not null default '{}'
);
alter table dock_private.dock_request_order enable row level security;
insert into dock_private.dock_request_order default values;

create or replace function public.get_pending_dock_requests()
returns setof public.dock_history
language sql stable security definer set search_path='' as $function$
 with active as (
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
  where (d.instruction_type is not null or d.move_to_building is not null)
    and request.activity_status is distinct from 'Done'
   union
   select request.*
   from public.docks d
   cross join lateral (
     select h.* from public.dock_history h
     where h.dock_id=d.id and h.new_status='Need An Empty'
       and h.old_status is distinct from h.new_status
     order by h.changed_at desc,h.id desc limit 1
   ) request
   where d.status='Need An Empty' and request.activity_status is distinct from 'Done'
 )
 select a.* from active a cross join dock_private.dock_request_order q
 where dock_private.can('view_activity')
 order by array_position(q.request_ids,a.id) nulls last,a.changed_at,a.id;
$function$;

create function public.reorder_dock_requests(p_previous bigint[],p_order bigint[])
returns void language plpgsql security definer set search_path='' as $function$
declare current_order bigint[];
begin
 if not dock_private.can('view_activity') or not (dock_private.can('request_moves') or dock_private.can('respond_moves') or dock_private.can('update_status')) then
   raise exception 'Request reorder access required' using errcode='42501';
 end if;
 perform 1 from dock_private.dock_request_order where singleton for update;
 current_order:=array(select h.id from public.get_pending_dock_requests() h);
 if current_order is distinct from p_previous then raise exception 'Requests changed. Try reordering again.'; end if;
 if p_order is null or array(select unnest(p_order) order by 1) is distinct from
       array(select unnest(current_order) order by 1) then raise exception 'Invalid request order'; end if;
 update dock_private.dock_request_order set request_ids=p_order where singleton;
end
$function$;

create function public.respond_empty_dock_request(p_history_id bigint,p_status text)
returns void language plpgsql security definer set search_path='' as $function$
declare h public.dock_history; d public.docks; at timestamptz:=now(); actor uuid:=auth.uid(); email text:=auth.jwt()->>'email';
begin
 if not dock_private.can('respond_moves') then raise exception 'Request response access required' using errcode='42501'; end if;
 if p_status is null or p_status not in ('On It','Done','Need Clarification') then raise exception 'Invalid request response'; end if;
 select * into h from public.dock_history where id=p_history_id for update;
 if not found or h.new_status is distinct from 'Need An Empty' or h.old_status is not distinct from h.new_status
     or h.activity_status='Done'
     or (coalesce(h.old_instruction_type,case when h.old_move_to_building is not null then 'Move' end),
         h.old_move_to_building,h.old_move_to_dock_number,h.old_move_to_group)
        is distinct from
        (coalesce(h.new_instruction_type,case when h.new_move_to_building is not null then 'Move' end),
         h.new_move_to_building,h.new_move_to_dock_number,h.new_move_to_group)
     then raise exception 'This empty trailer request is no longer active'; end if;
 select * into d from public.docks where id=h.dock_id for update;
 if not found or d.status is distinct from 'Need An Empty' or p_history_id is distinct from
   (select id from public.dock_history where dock_id=d.id and new_status='Need An Empty'
     and old_status is distinct from new_status order by changed_at desc,id desc limit 1) then
   raise exception 'This empty trailer request is no longer active';
 end if;
 if p_status='Done' then
   update public.docks set status='Empty Trailer',custom_status_text=null,updated_by=actor,updated_by_email=email where id=d.id;
 end if;
 update public.dock_history set activity_status=p_status,activity_status_changed_at=at,activity_last_at=at,
   activity_status_changed_by=actor,activity_status_changed_by_email=email where id=h.id;
end
$function$;
revoke all on function public.reorder_dock_requests(bigint[],bigint[]),public.respond_empty_dock_request(bigint,text) from public,anon,authenticated;
grant execute on function public.reorder_dock_requests(bigint[],bigint[]),public.respond_empty_dock_request(bigint,text) to authenticated;
