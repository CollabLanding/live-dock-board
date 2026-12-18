create table dock_private.inbound_transfer_docks (
 transfer_id uuid primary key, event_id bigint not null, dock_id uuid,
 move_number bigint, driver text, origin text, destination text, scheduled_date date,
 transfer_status text, active boolean not null
);
alter table dock_private.inbound_transfer_docks enable row level security;

create or replace function public.receive_transfer_trailer_events(p_events jsonb,p_signature text)
returns void language plpgsql security definer set search_path='' as $fn$
declare
 secret text; e record; prior dock_private.transfer_trailer_moves%rowtype;
 d public.docks%rowtype; attachment bigint; attachment_time timestamptz;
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
 for e in select * from jsonb_to_recordset(p_events) as x(
  event_id bigint, transfer_id uuid, event_type text, building int, dock_number int,
  move_number bigint, driver text, destination text, scheduled_date date, occurred timestamptz, origin text, transfer_status text)
  order by event_id
 loop
   if e.event_type in ('inbound_plan','inbound_remove') then
     insert into dock_private.inbound_transfer_docks as current_plan
       (transfer_id,event_id,dock_id,move_number,driver,origin,destination,scheduled_date,transfer_status,active)
     select e.transfer_id,e.event_id,(select id from public.docks where building=e.building and dock_number=e.dock_number),
       e.move_number,e.driver,e.origin,e.destination,e.scheduled_date,e.transfer_status,e.event_type='inbound_plan'
     on conflict(transfer_id) do update set event_id=excluded.event_id,dock_id=excluded.dock_id,
       move_number=excluded.move_number,driver=excluded.driver,origin=excluded.origin,destination=excluded.destination,
       scheduled_date=excluded.scheduled_date,transfer_status=excluded.transfer_status,active=excluded.active
     where current_plan.event_id<excluded.event_id;
     continue;
   end if;
   select * into prior from dock_private.transfer_trailer_moves where transfer_id=e.transfer_id;
   if prior.event_id>=e.event_id then continue; end if;
   if e.event_type='plan' then
     if prior.departed_at is not null then continue; end if;
     if prior.state='planned' and (prior.building,prior.dock_number)=(e.building,e.dock_number) then
       update dock_private.transfer_trailer_moves set event_id=e.event_id,driver=e.driver,
         destination=e.destination,scheduled_date=e.scheduled_date,updated_at=e.occurred where transfer_id=e.transfer_id;
       continue;
     end if;
     select * into d from public.docks where building=e.building and dock_number=e.dock_number for update;
     select id,changed_at into attachment,attachment_time from public.trailer_activity
       where dock_id=d.id order by id desc limit 1;
     insert into dock_private.transfer_trailer_moves
       values(e.transfer_id,e.event_id,d.id,e.building,e.dock_number,e.move_number,e.driver,e.destination,
         e.scheduled_date,case when attachment_time<=e.occurred then d.trailer_number end,attachment,
         'planned',null,null,e.occurred)
     on conflict(transfer_id) do update set event_id=excluded.event_id,dock_id=excluded.dock_id,
       building=excluded.building,dock_number=excluded.dock_number,driver=excluded.driver,
       destination=excluded.destination,scheduled_date=excluded.scheduled_date,trailer_number=excluded.trailer_number,
       assignment_event=excluded.assignment_event,state='planned',updated_at=excluded.updated_at;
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
           updated_by=null, updated_by_email=null where id=d.id;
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
$fn$;

create function public.get_yard_inbound_transfers()
returns table(dock_id uuid,move_number bigint,driver text,origin text,destination text,transfer_status text)
language sql stable security definer set search_path='' as $fn$
 select i.dock_id,i.move_number,i.driver,i.origin,i.destination,i.transfer_status
 from dock_private.inbound_transfer_docks i
 where (dock_private.can('view_board') or dock_private.can('view_activity'))
   and i.active and i.dock_id is not null and i.scheduled_date=(now() at time zone 'America/Chicago')::date
 order by i.move_number;
$fn$;
revoke all on function public.get_yard_inbound_transfers() from public,anon,authenticated;
grant execute on function public.get_yard_inbound_transfers() to authenticated;
