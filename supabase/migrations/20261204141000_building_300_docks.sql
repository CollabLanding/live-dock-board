-- Building 300 has five doors on its west (opposite) side.
alter table public.docks
  drop constraint docks_building_check,
  add constraint docks_building_check check(building in (100,200,300)),
  drop constraint docks_check,
  add constraint docks_check check(
    (building=100 and side='Parking Lot' and dock_number between 1 and 31)
    or (building=200 and side='Parking Lot' and dock_number between 32 and 58)
    or (building=200 and side='Opposite Side' and dock_number between 1 and 31)
    or (building=300 and side='Opposite Side' and dock_number between 1 and 5)
  );

alter table public.dock_groups
  drop constraint dock_groups_building_check,
  add constraint dock_groups_building_check check(building in (100,200,300));

insert into public.docks(building,side,dock_number,status)
select 300,'Opposite Side',dock_number,'Open Dock'
from generate_series(1,5) as dock_number
on conflict (building,side,dock_number) do nothing;
