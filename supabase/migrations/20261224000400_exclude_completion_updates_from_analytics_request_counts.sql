create or replace function public.get_yard_analytics(
 p_metric text, p_start date, p_end date, p_building integer default null,
 p_dock integer default null, p_offset integer default 0
)
returns table (
 record_id bigint, started_at timestamptz, ended_at timestamptz,
 building integer, dock_number integer, category text, detail text, username text
)
language plpgsql stable security definer set search_path to ''
as $analytics$
declare
 first_at timestamptz := p_start::timestamp at time zone 'America/Chicago';
 last_at timestamptz := least((p_end+1)::timestamp at time zone 'America/Chicago',statement_timestamp());
begin
 if auth.uid() is null or coalesce(dock_private.role(),'') not in ('Owner','Admin') then
  raise exception 'Analytics access required' using errcode='42501';
 end if;
 if p_start is null or p_end is null or p_end<p_start or p_end-p_start>365 then
  raise exception 'Choose a date range of up to 366 days';
 end if;

 if p_metric='dock-hours' then
  return query
  with selected as (
   select d.id,d.building,d.dock_number from public.docks d
   where (p_building is null or d.building=p_building)
     and (p_dock is null or d.dock_number=p_dock)
  ), events as (
   select coalesce(seed.id,0) as id,d.building,d.dock_number,first_at as at,
     seed.new_status as status,seed.new_custom_status_text as custom,null::text as actor
   from selected d left join lateral (
    select h.id,h.new_status,h.new_custom_status_text from public.dock_history h
    where h.dock_id=d.id and h.changed_at<first_at and h.new_status is not null
    order by h.changed_at desc,h.id desc limit 1
   ) seed on true
   union all
   select h.id,d.building,d.dock_number,h.changed_at,h.new_status,h.new_custom_status_text,
     coalesce(nullif(split_part(h.changed_by_email,'@',1),''),h.transfer_driver_name)
   from selected d join public.dock_history h on h.dock_id=d.id
   where h.changed_at>=first_at and h.changed_at<last_at and h.new_status is not null
    and (h.old_status,h.old_custom_status_text) is distinct from (h.new_status,h.new_custom_status_text)
  ), periods as (
   select e.*,lead(e.at,1,last_at) over(partition by e.building,e.dock_number order by e.at,e.id) as until
   from events e
  )
  select e.id,e.at,e.until,e.building,e.dock_number,coalesce(e.status,'Unknown'),e.custom,e.actor
  from periods e where e.until>e.at
  order by e.at desc,e.building,e.dock_number,e.id desc offset greatest(p_offset,0) limit 500;

 elsif p_metric='dock-changes' then
  return query
  select h.id,h.changed_at,null::timestamptz,h.building,h.dock_number,h.new_status,
   concat(coalesce(h.old_custom_status_text,h.old_status,'Unknown'),' → ',coalesce(h.new_custom_status_text,h.new_status,'Unknown')),
   coalesce(nullif(split_part(h.changed_by_email,'@',1),''),h.transfer_driver_name)
  from public.dock_history h
  where h.changed_at>=first_at and h.changed_at<last_at and h.new_status is not null
   and (p_building is null or h.building=p_building) and (p_dock is null or h.dock_number=p_dock)
   and (h.old_status,h.old_custom_status_text) is distinct from (h.new_status,h.new_custom_status_text)
  order by h.changed_at desc,h.id desc offset greatest(p_offset,0) limit 500;

 elsif p_metric in ('request-count','request-time') then
  return query
  select h.id,case when p_metric='request-time' then h.activity_status_changed_at else h.changed_at end,
   case when h.activity_status='Done' then h.activity_status_changed_at end,
   h.building,h.dock_number,coalesce(h.new_instruction_type,case when h.new_move_to_building is not null then 'Move' else 'Need An Empty' end),
   case when p_metric='request-time' then extract(epoch from h.activity_status_changed_at-h.changed_at)::text else coalesce(h.activity_status,'Requested') end,
   nullif(split_part(case when p_metric='request-time' then h.activity_status_changed_by_email else h.changed_by_email end,'@',1),'')
  from public.dock_history h
  where (p_building is null or h.building=p_building) and (p_dock is null or h.dock_number=p_dock)
   and ((p_metric='request-count' and h.changed_at>=first_at and h.changed_at<last_at)
    or (p_metric='request-time' and h.activity_status='Done' and h.activity_status_changed_at>=first_at
       and h.activity_status_changed_at<last_at and h.activity_status_changed_at>=h.changed_at))
   and ((h.new_status='Need An Empty' and h.old_status is distinct from h.new_status)
    or ((h.new_instruction_type is not null or h.new_move_to_building is not null)
      and (h.old_instruction_type,h.old_move_to_building,h.old_move_to_dock_number,h.old_move_to_group)
      is distinct from (h.new_instruction_type,h.new_move_to_building,h.new_move_to_dock_number,h.new_move_to_group)))
   -- Choosing a dock while completing a general move logs an instruction update, not a new request.
   and not (p_metric='request-count' and h.old_instruction_type in ('Move','Relocate')
    and h.new_instruction_type=h.old_instruction_type and h.old_move_to_dock_number is null
    and h.new_move_to_dock_number is not null and exists (
     select 1 from public.dock_history completed
     where completed.dock_id=h.dock_id and completed.id<>h.id and completed.activity_status='Done'
      and completed.activity_status_changed_at=h.changed_at
    ))
  order by 2 desc,h.id desc offset greatest(p_offset,0) limit 500;

 elsif p_metric='trailer-activity' then
  return query
  select t.id,t.changed_at,null::timestamptz,t.building,t.dock_number,t.action,t.trailer_number,
   nullif(split_part(t.changed_by_email,'@',1),'')
  from public.trailer_activity t
  where t.changed_at>=first_at and t.changed_at<last_at
   and (p_building is null or t.building=p_building) and (p_dock is null or t.dock_number=p_dock)
  order by t.changed_at desc,t.id desc offset greatest(p_offset,0) limit 500;
 else
  raise exception 'Unknown Analytics metric';
 end if;
end
$analytics$;
revoke all on function public.get_yard_analytics(text,date,date,integer,integer,integer) from public,anon;
grant execute on function public.get_yard_analytics(text,date,date,integer,integer,integer) to authenticated;
