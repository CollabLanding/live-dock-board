alter table public.trailer_change_history
  add column previous_location text,
  add column new_location text,
  add column previous_dock_status text,
  add column new_dock_status text;
create index trailer_history_last_location_idx on public.trailer_change_history(trailer_id,id desc)
  where new_location is not null;
create index trailer_history_last_dock_status_idx on public.trailer_change_history(trailer_id,id desc)
  where new_dock_status is not null;

create function dock_private.trailer_dock_location(p_building integer,p_dock integer)
returns text language sql immutable set search_path=''
as $$
  select 'Building '||p_building||' · '||case
    when p_building=200 and p_dock between 56 and 58 then 'Wall '||(59-p_dock)
    else 'Dock '||p_dock end;
$$;

create function dock_private.trailer_dock_status(p_status text,p_custom text,p_availability text)
returns text language sql immutable set search_path=''
as $$
  select case p_status
    when 'Open Dock' then null
    when 'Custom' then coalesce(nullif(btrim(p_custom),''),'Custom')
    when 'Empty Trailer' then case when nullif(p_availability,'') is null then p_status else 'Empty - '||p_availability end
    else p_status end;
$$;

create function dock_private.write_trailer_location_history(
  p_trailer_id uuid,p_location text,p_status text,p_previous_status text default null
)
returns void language plpgsql security definer set search_path=''
as $$
declare
  previous_location text;
  previous_status text:=p_previous_status;
begin
  if p_location is not null then
    select h.new_location into previous_location from public.trailer_change_history h
    where h.trailer_id=p_trailer_id and h.new_location is not null order by h.id desc limit 1;
    if p_location is not distinct from previous_location then p_location:=null;end if;
  end if;
  if p_status is not null then
    if previous_status is null then
      select h.new_dock_status into previous_status from public.trailer_change_history h
      where h.trailer_id=p_trailer_id and h.new_dock_status is not null order by h.id desc limit 1;
    end if;
    if p_status is not distinct from previous_status then p_status:=null;end if;
  end if;
  if p_location is null and p_status is null then return;end if;
  insert into public.trailer_change_history as h
    (trailer_id,save_transaction,previous_location,new_location,previous_dock_status,new_dock_status)
  values(p_trailer_id,pg_catalog.txid_current(),
    case when p_location is not null then previous_location end,p_location,
    case when p_status is not null then previous_status end,p_status)
  on conflict(trailer_id,save_transaction) where save_transaction>0 do update
  set previous_location=case when h.new_location is not null then h.previous_location else excluded.previous_location end,
      new_location=coalesce(excluded.new_location,h.new_location),
      previous_dock_status=case when h.new_dock_status is not null then h.previous_dock_status else excluded.previous_dock_status end,
      new_dock_status=coalesce(excluded.new_dock_status,h.new_dock_status);
end;
$$;

create function dock_private.log_trailer_dock_history()
returns trigger language plpgsql security definer set search_path=''
as $$
declare
  trailer_id uuid;
  location text;
  old_status text;
begin
  if nullif(btrim(new.trailer_number),'') is null then return new;end if;
  select t.id into trailer_id from public.trailers t where t.number=new.trailer_number;
  if not found then return new;end if;
  if tg_op='INSERT' then
    location:=dock_private.trailer_dock_location(new.building,new.dock_number);
  elsif new.trailer_number is distinct from old.trailer_number then
    location:=dock_private.trailer_dock_location(new.building,new.dock_number);
  else
    if (new.building,new.dock_number) is distinct from (old.building,old.dock_number) then
      location:=dock_private.trailer_dock_location(new.building,new.dock_number);
    end if;
    old_status:=dock_private.trailer_dock_status(old.status,old.custom_status_text,old.empty_availability);
  end if;
  perform dock_private.write_trailer_location_history(trailer_id,location,
    dock_private.trailer_dock_status(new.status,new.custom_status_text,new.empty_availability),old_status);
  return new;
end;
$$;

create function dock_private.log_trailer_label_location()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
  if nullif(btrim(new.location_label),'') is not null
     and not exists (select 1 from public.docks d where d.trailer_number=new.number) then
    perform dock_private.write_trailer_location_history(new.id,btrim(new.location_label),null);
  end if;
  return new;
end;
$$;

revoke execute on function dock_private.write_trailer_location_history(uuid,text,text,text),
  dock_private.log_trailer_dock_history(),dock_private.log_trailer_label_location() from public,anon,authenticated;

create trigger log_trailer_dock_history
after insert or update of trailer_number,building,dock_number,status,custom_status_text,empty_availability on public.docks
for each row execute function dock_private.log_trailer_dock_history();

create trigger record_trailer_label_location
after insert or update of location_label on public.trailers
for each row execute function dock_private.log_trailer_label_location();

-- Seed a current snapshot only from an attached dock or a saved trailer location label.
insert into public.trailer_change_history(trailer_id,save_transaction,new_location,new_dock_status)
select t.id,pg_catalog.txid_current(),
  coalesce(d.location,nullif(btrim(t.location_label),'')),d.dock_status
from public.trailers t
left join lateral (
  select dock_private.trailer_dock_location(x.building,x.dock_number) as location,
         dock_private.trailer_dock_status(x.status,x.custom_status_text,x.empty_availability) as dock_status
  from public.docks x where x.trailer_number=t.number
  order by x.updated_at desc nulls last,x.id limit 1
) d on true
where d.location is not null or nullif(btrim(t.location_label),'') is not null;

create or replace view public.trailer_history_records with(security_invoker=true) as
select min(id) as id,trailer_id,min(changed_at) as changed_at,
  max(previous_status) as previous_status,max(new_status) as new_status,
  max(previous_notes) as previous_notes,max(new_notes) as new_notes,
  max(previous_location) as previous_location,max(new_location) as new_location,
  max(previous_dock_status) as previous_dock_status,max(new_dock_status) as new_dock_status
from public.trailer_change_history
group by trailer_id,coalesce(save_transaction,-id),(save_transaction is not null);
