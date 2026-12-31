alter table public.docks drop constraint docks_building_check, drop constraint docks_check;
alter table public.docks
  add constraint docks_building_check check (building in (100,200,300,400)),
  add constraint docks_check check (
    (building=100 and side='Parking Lot' and dock_number between 1 and 31)
    or (building=200 and side='Parking Lot' and dock_number between 31 and 58)
    or (building=200 and side='Opposite Side' and dock_number between 1 and 30)
    or (building=300 and side='Opposite Side' and dock_number between 1 and 5)
    or (building=400 and side='Opposite Side' and dock_number between 1 and 7)
  );

insert into public.docks(building,side,dock_number,status)
select 400,'Opposite Side',number,'Open Dock' from generate_series(1,7) number
on conflict(building,side,dock_number) do nothing;

create or replace function dock_private.trailer_dock_location(p_building integer,p_dock integer)
returns text language sql immutable set search_path=''
as $$
  select (case when p_building=400 then 'Allen' else 'Building '||p_building end)||' · '||case
    when p_building=200 and p_dock between 56 and 58 then 'Wall '||(59-p_dock)
    else 'Dock '||p_dock end;
$$;
