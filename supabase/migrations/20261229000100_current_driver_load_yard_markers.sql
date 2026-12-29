alter table dock_private.transfer_trailer_moves add column transfer_status text;

CREATE OR REPLACE FUNCTION public.receive_transfer_trailer_events(p_events jsonb, p_signature text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 secret text; e record; prior dock_private.transfer_trailer_moves%rowtype;
 d public.docks%rowtype; attachment bigint; attachment_time timestamptz; cleared_at timestamptz; loaded_at timestamptz; arrival_entry_id bigint; trailer_to_attach text;
begin
 select decrypted_secret into secret from vault.decrypted_secrets where name='transfer_trailer_bridge';
 if secret is null or p_signature is distinct from
   pg_catalog.encode(extensions.hmac(p_events::text,secret,'sha256'),'hex') then
   raise exception 'Invalid transfer event signature' using errcode='42501';
 end if;
 if jsonb_typeof(p_events) is distinct from 'array' or jsonb_array_length(p_events)>50 then
   raise exception 'Invalid transfer event batch';
 end if;
 perform pg_advisory_xact_lock(67359821);
 -- Follow the same lock order as manual trailer assignments.
 if exists (select 1 from jsonb_array_elements(p_events) item
   where item->>'transfer_status'='Delivered' and item->>'trailer_number' is not null) then
   perform pg_advisory_xact_lock(7130132026);
 end if;
 for e in select * from jsonb_to_recordset(p_events) as x(
  event_id bigint, transfer_id uuid, event_type text, building int, dock_number int,
  move_number bigint, driver text, destination text, scheduled_date date, occurred timestamptz, origin text, transfer_status text,
  arrival_confirmed boolean, load_number text, trailer_number text)
  order by event_id
 loop
   if e.event_type in ('inbound_plan','inbound_remove') then
     insert into dock_private.inbound_transfer_docks as current_plan
       (transfer_id,event_id,dock_id,move_number,driver,origin,destination,scheduled_date,transfer_status,active)
     select e.transfer_id,e.event_id,(select id from public.docks where building=e.building and dock_number=e.dock_number),
       e.move_number,e.driver,e.origin,e.destination,e.scheduled_date,e.transfer_status,e.event_type='inbound_plan'
     on conflict(transfer_id) do update set event_id=excluded.event_id,dock_id=excluded.dock_id,
       move_number=excluded.move_number,driver=excluded.driver,origin=excluded.origin,destination=excluded.destination,
       scheduled_date=excluded.scheduled_date,transfer_status=excluded.transfer_status,
       active=excluded.active and (current_plan.applied_arrival_at is null or excluded.transfer_status='In Transit'),
       applied_arrival_at=case when excluded.active and excluded.transfer_status='In Transit' then null
         else current_plan.applied_arrival_at end,
       arrival_history_id=case when excluded.active and excluded.transfer_status='In Transit' then null
         else current_plan.arrival_history_id end
     where current_plan.event_id<excluded.event_id;
     if not found then continue; end if;
     if e.arrival_confirmed and e.transfer_status in ('On Site','Delivered')
         and e.occurred is not null and not exists (
           select 1 from dock_private.inbound_transfer_docks
           where transfer_id=e.transfer_id and applied_arrival_at is not null
         ) then
       update public.docks
       set status='Loaded',load_number=coalesce(e.load_number,e.move_number::text),
         destination=e.destination,updated_by=null,updated_by_email=null
       where building=e.building and dock_number=e.dock_number and status='Open Dock'
         and not is_hidden and trailer_number is null and instruction_type is null
         and move_to_building is null and updated_at<=e.occurred
       returning id,updated_at into d.id,loaded_at;
       if found then
         arrival_entry_id:=null;
         update public.dock_history set transfer_move_number=e.move_number,transfer_driver_name=e.driver
         where id=(select h.id from public.dock_history h
           where h.dock_id=d.id and h.changed_at=loaded_at
             and h.old_status='Open Dock' and h.new_status='Loaded'
           order by h.id desc limit 1)
         returning id into arrival_entry_id;
         update dock_private.inbound_transfer_docks
         set active=false,applied_arrival_at=e.occurred,arrival_history_id=arrival_entry_id
         where transfer_id=e.transfer_id;
       end if;
     end if;
     trailer_to_attach:=nullif(upper(btrim(e.trailer_number)),'');
     if e.arrival_confirmed and e.transfer_status='Delivered' and trailer_to_attach is not null then
       update public.docks target
       set trailer_number=trailer_to_attach,updated_by=null,updated_by_email=null
       from dock_private.inbound_transfer_docks plan
       join public.dock_history arrived on arrived.id=plan.arrival_history_id
       where plan.transfer_id=e.transfer_id and target.id=arrived.dock_id and target.id=plan.dock_id
         and target.status='Loaded' and not target.is_hidden and target.trailer_number is null
         and target.instruction_type is null and target.move_to_building is null
         and target.load_number is not distinct from coalesce(e.load_number,e.move_number::text)
         and exists (select 1 from public.trailers catalog where catalog.number=trailer_to_attach)
         and not exists (select 1 from public.docks other where other.trailer_number=trailer_to_attach)
         and not exists (select 1 from public.dock_history later where later.dock_id=target.id and later.id>arrived.id)
         and not exists (select 1 from public.trailer_activity later where later.dock_id=target.id and later.changed_at>=arrived.changed_at)
       returning arrived.id into arrival_entry_id;
       if found then
         update public.dock_history set trailer_number=trailer_to_attach where id=arrival_entry_id;
         update dock_private.inbound_transfer_docks set arrival_history_id=null where transfer_id=e.transfer_id;
       end if;
     end if;
     continue;
   end if;
   select * into prior from dock_private.transfer_trailer_moves where transfer_id=e.transfer_id;
   if prior.event_id>=e.event_id then continue; end if;
   if e.event_type='outbound_status' then
     update dock_private.transfer_trailer_moves set transfer_status=e.transfer_status,event_id=e.event_id
     where transfer_id=e.transfer_id and state='planned';
   elsif e.event_type='plan' then
     if prior.departed_at is not null then continue; end if;
     if prior.state='planned' and (prior.building,prior.dock_number)=(e.building,e.dock_number) then
       update dock_private.transfer_trailer_moves set event_id=e.event_id,driver=e.driver,
         destination=e.destination,scheduled_date=e.scheduled_date,updated_at=e.occurred,
         transfer_status=coalesce(e.transfer_status,prior.transfer_status) where transfer_id=e.transfer_id;
       continue;
     end if;
     select * into d from public.docks where building=e.building and dock_number=e.dock_number for update;
     select id,changed_at into attachment,attachment_time from public.trailer_activity
       where dock_id=d.id order by id desc limit 1;
     insert into dock_private.transfer_trailer_moves
       values(e.transfer_id,e.event_id,d.id,e.building,e.dock_number,e.move_number,e.driver,e.destination,
         e.scheduled_date,case when attachment_time<=e.occurred then d.trailer_number end,attachment,
         'planned',null,null,e.occurred,e.transfer_status)
     on conflict(transfer_id) do update set event_id=excluded.event_id,dock_id=excluded.dock_id,
       building=excluded.building,dock_number=excluded.dock_number,driver=excluded.driver,
       destination=excluded.destination,scheduled_date=excluded.scheduled_date,trailer_number=excluded.trailer_number,
       assignment_event=excluded.assignment_event,state='planned',updated_at=excluded.updated_at,
       transfer_status=excluded.transfer_status;
   elsif e.event_type='depart' then
     if prior.departed_at is not null then continue; end if;
     if prior.state='planned' and (prior.building,prior.dock_number)=(e.building,e.dock_number) then
       select * into d from public.docks where id=prior.dock_id for update;
       select id into attachment from public.trailer_activity where dock_id=d.id order by id desc limit 1;
       if d.id is not null and d.trailer_number is not distinct from prior.trailer_number
           and attachment is not distinct from prior.assignment_event
           and d.instruction_type is null
           and (prior.trailer_number is not null or d.updated_at<=e.occurred) then
         update public.docks set status='Open Dock', trailer_number=null, load_number=null, carrier=null,
           destination=null, scheduled_departure=null, custom_status_text=null,
           updated_by=null, updated_by_email=null where id=d.id returning updated_at into cleared_at;
         if d.status is distinct from 'Open Dock' then
           update public.dock_history set transfer_move_number=e.move_number,transfer_driver_name=coalesce(e.driver,prior.driver)
           where id=(select h.id from public.dock_history h
             where h.dock_id=d.id and h.changed_at=cleared_at and h.old_status=d.status
                and h.new_status='Open Dock' and h.changed_by is null and h.changed_by_email is null
             order by h.id desc limit 1);
         end if;
         update dock_private.transfer_trailer_moves set event_id=e.event_id,state='departed',
           departed_at=e.occurred,updated_at=e.occurred,destination=e.destination,driver=e.driver where transfer_id=e.transfer_id;
         continue;
       end if;
     end if;
     insert into dock_private.transfer_trailer_moves
       (transfer_id,event_id,building,dock_number,move_number,driver,destination,scheduled_date,state,updated_at)
       values(e.transfer_id,e.event_id,e.building,e.dock_number,e.move_number,e.driver,e.destination,
         e.scheduled_date,'review',e.occurred)
     on conflict(transfer_id) do update set event_id=excluded.event_id,state='review',updated_at=excluded.updated_at;
   elsif e.event_type='arrive' then
     update dock_private.transfer_trailer_moves set event_id=e.event_id,
       state=case when departed_at is not null then 'arrived' else state end,
       arrived_at=case when departed_at is not null then coalesce(arrived_at,e.occurred) end,updated_at=e.occurred
       where transfer_id=e.transfer_id;
   elsif e.event_type in ('cancel','remove') then
     update dock_private.transfer_trailer_moves set event_id=e.event_id,
       state=case when departed_at is null then 'removed'
                  when e.event_type='cancel' and arrived_at is null then 'cancelled_after_departure'
                  else state end,updated_at=e.occurred
       where transfer_id=e.transfer_id;
   end if;
 end loop;
end
$function$;

CREATE OR REPLACE FUNCTION public.get_yard_inbound_transfers()
 RETURNS TABLE(dock_id uuid, move_number bigint, driver text, origin text, destination text, transfer_status text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select i.dock_id,i.move_number,i.driver,i.origin,i.destination,i.transfer_status
 from dock_private.inbound_transfer_docks i
 where (dock_private.can('view_board') or dock_private.can('view_activity'))
   and i.active and i.transfer_status<>'Planned' and i.dock_id is not null and i.scheduled_date=(now() at time zone 'America/Chicago')::date
 order by i.move_number;
$function$;

CREATE OR REPLACE FUNCTION public.get_yard_transfer_trailers()
 RETURNS TABLE(dock_id uuid, building integer, dock_number integer, move_number bigint, driver text, destination text, trailer_number text, state text, departed_at timestamp with time zone, arrived_at timestamp with time zone, updated_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select m.dock_id,m.building,m.dock_number,m.move_number,m.driver,m.destination,m.trailer_number,
   m.state,m.departed_at,m.arrived_at,m.updated_at
 from dock_private.transfer_trailer_moves m
 where (dock_private.can('view_board') or dock_private.can('view_activity'))
   and ((m.state='planned' and m.transfer_status<>'Planned' and m.scheduled_date=(now() at time zone 'America/Chicago')::date)
     or (m.state not in ('removed','planned') and m.updated_at>now()-interval '30 days'))
 order by (m.state='planned') desc,m.updated_at desc limit 200
$function$;
create table dock_private.yard_driver_active_load (
 driver text not null,
 scheduled_date date not null,
 transfer_id uuid,
 event_id bigint not null,
 primary key(driver,scheduled_date)
);
alter table dock_private.yard_driver_active_load enable row level security;
revoke all on dock_private.yard_driver_active_load from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.receive_transfer_trailer_events(p_events jsonb, p_signature text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 secret text; e record; prior dock_private.transfer_trailer_moves%rowtype;
 d public.docks%rowtype; attachment bigint; attachment_time timestamptz; cleared_at timestamptz; loaded_at timestamptz; arrival_entry_id bigint; trailer_to_attach text;
begin
 select decrypted_secret into secret from vault.decrypted_secrets where name='transfer_trailer_bridge';
 if secret is null or p_signature is distinct from
   pg_catalog.encode(extensions.hmac(p_events::text,secret,'sha256'),'hex') then
   raise exception 'Invalid transfer event signature' using errcode='42501';
 end if;
 if jsonb_typeof(p_events) is distinct from 'array' or jsonb_array_length(p_events)>50 then
   raise exception 'Invalid transfer event batch';
 end if;
 perform pg_advisory_xact_lock(67359821);
 -- Follow the same lock order as manual trailer assignments.
 if exists (select 1 from jsonb_array_elements(p_events) item
   where item->>'transfer_status'='Delivered' and item->>'trailer_number' is not null) then
   perform pg_advisory_xact_lock(7130132026);
 end if;
 for e in select * from jsonb_to_recordset(p_events) as x(
  event_id bigint, transfer_id uuid, event_type text, building int, dock_number int,
  move_number bigint, driver text, destination text, scheduled_date date, occurred timestamptz, origin text, transfer_status text,
  arrival_confirmed boolean, load_number text, trailer_number text)
  order by event_id
 loop
   if e.event_type='driver_active_load' then
     insert into dock_private.yard_driver_active_load as active(driver,scheduled_date,transfer_id,event_id)
     values(e.driver,e.scheduled_date,e.transfer_id,e.event_id)
     on conflict(driver,scheduled_date) do update set transfer_id=excluded.transfer_id,event_id=excluded.event_id
     where active.event_id<excluded.event_id;
     continue;
   end if;
   if e.event_type in ('inbound_plan','inbound_remove') then
     insert into dock_private.inbound_transfer_docks as current_plan
       (transfer_id,event_id,dock_id,move_number,driver,origin,destination,scheduled_date,transfer_status,active)
     select e.transfer_id,e.event_id,(select id from public.docks where building=e.building and dock_number=e.dock_number),
       e.move_number,e.driver,e.origin,e.destination,e.scheduled_date,e.transfer_status,e.event_type='inbound_plan'
     on conflict(transfer_id) do update set event_id=excluded.event_id,dock_id=excluded.dock_id,
       move_number=excluded.move_number,driver=excluded.driver,origin=excluded.origin,destination=excluded.destination,
       scheduled_date=excluded.scheduled_date,transfer_status=excluded.transfer_status,
       active=excluded.active and (current_plan.applied_arrival_at is null or excluded.transfer_status='In Transit'),
       applied_arrival_at=case when excluded.active and excluded.transfer_status='In Transit' then null
         else current_plan.applied_arrival_at end,
       arrival_history_id=case when excluded.active and excluded.transfer_status='In Transit' then null
         else current_plan.arrival_history_id end
     where current_plan.event_id<excluded.event_id;
     if not found then continue; end if;
     if e.arrival_confirmed and e.transfer_status in ('On Site','Delivered')
         and e.occurred is not null and not exists (
           select 1 from dock_private.inbound_transfer_docks
           where transfer_id=e.transfer_id and applied_arrival_at is not null
         ) then
       update public.docks
       set status='Loaded',load_number=coalesce(e.load_number,e.move_number::text),
         destination=e.destination,updated_by=null,updated_by_email=null
       where building=e.building and dock_number=e.dock_number and status='Open Dock'
         and not is_hidden and trailer_number is null and instruction_type is null
         and move_to_building is null and updated_at<=e.occurred
       returning id,updated_at into d.id,loaded_at;
       if found then
         arrival_entry_id:=null;
         update public.dock_history set transfer_move_number=e.move_number,transfer_driver_name=e.driver
         where id=(select h.id from public.dock_history h
           where h.dock_id=d.id and h.changed_at=loaded_at
             and h.old_status='Open Dock' and h.new_status='Loaded'
           order by h.id desc limit 1)
         returning id into arrival_entry_id;
         update dock_private.inbound_transfer_docks
         set active=false,applied_arrival_at=e.occurred,arrival_history_id=arrival_entry_id
         where transfer_id=e.transfer_id;
       end if;
     end if;
     trailer_to_attach:=nullif(upper(btrim(e.trailer_number)),'');
     if e.arrival_confirmed and e.transfer_status='Delivered' and trailer_to_attach is not null then
       update public.docks target
       set trailer_number=trailer_to_attach,updated_by=null,updated_by_email=null
       from dock_private.inbound_transfer_docks plan
       join public.dock_history arrived on arrived.id=plan.arrival_history_id
       where plan.transfer_id=e.transfer_id and target.id=arrived.dock_id and target.id=plan.dock_id
         and target.status='Loaded' and not target.is_hidden and target.trailer_number is null
         and target.instruction_type is null and target.move_to_building is null
         and target.load_number is not distinct from coalesce(e.load_number,e.move_number::text)
         and exists (select 1 from public.trailers catalog where catalog.number=trailer_to_attach)
         and not exists (select 1 from public.docks other where other.trailer_number=trailer_to_attach)
         and not exists (select 1 from public.dock_history later where later.dock_id=target.id and later.id>arrived.id)
         and not exists (select 1 from public.trailer_activity later where later.dock_id=target.id and later.changed_at>=arrived.changed_at)
       returning arrived.id into arrival_entry_id;
       if found then
         update public.dock_history set trailer_number=trailer_to_attach where id=arrival_entry_id;
         update dock_private.inbound_transfer_docks set arrival_history_id=null where transfer_id=e.transfer_id;
       end if;
     end if;
     continue;
   end if;
   select * into prior from dock_private.transfer_trailer_moves where transfer_id=e.transfer_id;
   if prior.event_id>=e.event_id then continue; end if;
   if e.event_type='outbound_status' then
     update dock_private.transfer_trailer_moves set transfer_status=e.transfer_status,event_id=e.event_id
     where transfer_id=e.transfer_id and state='planned';
   elsif e.event_type='plan' then
     if prior.departed_at is not null then continue; end if;
     if prior.state='planned' and (prior.building,prior.dock_number)=(e.building,e.dock_number) then
       update dock_private.transfer_trailer_moves set event_id=e.event_id,driver=e.driver,
         destination=e.destination,scheduled_date=e.scheduled_date,updated_at=e.occurred,
         transfer_status=coalesce(e.transfer_status,prior.transfer_status) where transfer_id=e.transfer_id;
       continue;
     end if;
     select * into d from public.docks where building=e.building and dock_number=e.dock_number for update;
     select id,changed_at into attachment,attachment_time from public.trailer_activity
       where dock_id=d.id order by id desc limit 1;
     insert into dock_private.transfer_trailer_moves
       values(e.transfer_id,e.event_id,d.id,e.building,e.dock_number,e.move_number,e.driver,e.destination,
         e.scheduled_date,case when attachment_time<=e.occurred then d.trailer_number end,attachment,
         'planned',null,null,e.occurred,e.transfer_status)
     on conflict(transfer_id) do update set event_id=excluded.event_id,dock_id=excluded.dock_id,
       building=excluded.building,dock_number=excluded.dock_number,driver=excluded.driver,
       destination=excluded.destination,scheduled_date=excluded.scheduled_date,trailer_number=excluded.trailer_number,
       assignment_event=excluded.assignment_event,state='planned',updated_at=excluded.updated_at,
       transfer_status=excluded.transfer_status;
   elsif e.event_type='depart' then
     if prior.departed_at is not null then continue; end if;
     if prior.state='planned' and (prior.building,prior.dock_number)=(e.building,e.dock_number) then
       select * into d from public.docks where id=prior.dock_id for update;
       select id into attachment from public.trailer_activity where dock_id=d.id order by id desc limit 1;
       if d.id is not null and d.trailer_number is not distinct from prior.trailer_number
           and attachment is not distinct from prior.assignment_event
           and d.instruction_type is null
           and (prior.trailer_number is not null or d.updated_at<=e.occurred) then
         update public.docks set status='Open Dock', trailer_number=null, load_number=null, carrier=null,
           destination=null, scheduled_departure=null, custom_status_text=null,
           updated_by=null, updated_by_email=null where id=d.id returning updated_at into cleared_at;
         if d.status is distinct from 'Open Dock' then
           update public.dock_history set transfer_move_number=e.move_number,transfer_driver_name=coalesce(e.driver,prior.driver)
           where id=(select h.id from public.dock_history h
             where h.dock_id=d.id and h.changed_at=cleared_at and h.old_status=d.status
                and h.new_status='Open Dock' and h.changed_by is null and h.changed_by_email is null
             order by h.id desc limit 1);
         end if;
         update dock_private.transfer_trailer_moves set event_id=e.event_id,state='departed',
           departed_at=e.occurred,updated_at=e.occurred,destination=e.destination,driver=e.driver where transfer_id=e.transfer_id;
         continue;
       end if;
     end if;
     insert into dock_private.transfer_trailer_moves
       (transfer_id,event_id,building,dock_number,move_number,driver,destination,scheduled_date,state,updated_at)
       values(e.transfer_id,e.event_id,e.building,e.dock_number,e.move_number,e.driver,e.destination,
         e.scheduled_date,'review',e.occurred)
     on conflict(transfer_id) do update set event_id=excluded.event_id,state='review',updated_at=excluded.updated_at;
   elsif e.event_type='arrive' then
     update dock_private.transfer_trailer_moves set event_id=e.event_id,
       state=case when departed_at is not null then 'arrived' else state end,
       arrived_at=case when departed_at is not null then coalesce(arrived_at,e.occurred) end,updated_at=e.occurred
       where transfer_id=e.transfer_id;
   elsif e.event_type in ('cancel','remove') then
     update dock_private.transfer_trailer_moves set event_id=e.event_id,
       state=case when departed_at is null then 'removed'
                  when e.event_type='cancel' and arrived_at is null then 'cancelled_after_departure'
                  else state end,updated_at=e.occurred
       where transfer_id=e.transfer_id;
   end if;
 end loop;
end
$function$;

CREATE OR REPLACE FUNCTION public.get_yard_inbound_transfers()
 RETURNS TABLE(dock_id uuid, move_number bigint, driver text, origin text, destination text, transfer_status text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select i.dock_id,i.move_number,i.driver,i.origin,i.destination,i.transfer_status
 from dock_private.inbound_transfer_docks i
 where (dock_private.can('view_board') or dock_private.can('view_activity'))
   and i.active and i.transfer_status<>'Planned'
   and exists(select 1 from dock_private.yard_driver_active_load a
     where a.driver=lower(btrim(i.driver)) and a.scheduled_date=i.scheduled_date and a.transfer_id=i.transfer_id)
   and i.dock_id is not null and i.scheduled_date=(now() at time zone 'America/Chicago')::date
 order by i.move_number;
$function$;

CREATE OR REPLACE FUNCTION public.get_yard_transfer_trailers()
 RETURNS TABLE(dock_id uuid, building integer, dock_number integer, move_number bigint, driver text, destination text, trailer_number text, state text, departed_at timestamp with time zone, arrived_at timestamp with time zone, updated_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select m.dock_id,m.building,m.dock_number,m.move_number,m.driver,m.destination,m.trailer_number,
   m.state,m.departed_at,m.arrived_at,m.updated_at
 from dock_private.transfer_trailer_moves m
 where (dock_private.can('view_board') or dock_private.can('view_activity'))
   and ((m.state='planned' and m.transfer_status<>'Planned'
      and exists(select 1 from dock_private.yard_driver_active_load a
        where a.driver=lower(btrim(m.driver)) and a.scheduled_date=m.scheduled_date and a.transfer_id=m.transfer_id)
      and m.scheduled_date=(now() at time zone 'America/Chicago')::date)
     or (m.state not in ('removed','planned') and m.updated_at>now()-interval '30 days'))
 order by (m.state='planned') desc,m.updated_at desc limit 200
$function$;
