alter table public.docks drop constraint docks_check;
alter table public.docks add constraint docks_check check (
 (building=100 and side='Parking Lot' and dock_number between 1 and 31)
 or (building=200 and side='Parking Lot' and dock_number between 31 and 58)
 or (building=200 and side='Opposite Side' and dock_number between 1 and 30)
 or (building=300 and side='Opposite Side' and dock_number between 1 and 5)
) not valid;

update public.docks set side='Parking Lot'
where building=200 and dock_number=31 and side='Opposite Side';

alter table public.docks validate constraint docks_check;
