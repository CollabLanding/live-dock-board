alter table public.dock_groups drop constraint dock_groups_building_check, drop constraint dock_groups_dock_ids_check;
alter table public.dock_groups
  add constraint dock_groups_building_check check(building in (100,200,300,400)),
  add constraint dock_groups_dock_ids_check check(cardinality(dock_ids)<=100);

create or replace function dock_private.validate_group()
returns trigger language plpgsql set search_path=''
as $$
begin
 new.title:=btrim(new.title);
 select coalesce(array_agg(distinct x order by x),'{}'::uuid[]) into new.dock_ids from unnest(new.dock_ids) x;
 if exists(select 1 from unnest(new.dock_ids)x left join public.docks d on d.id=x where d.id is null or d.building<>new.building) then
   raise exception 'Select docks in the selected building';
 end if;
 if tg_op='UPDATE' then new.revision:=old.revision+1;end if;
 new.updated_at:=now();
 return new;
end
$$;

create function public.save_dock_details_and_groups(
  p_id uuid,p_notes text,p_is_hidden boolean,p_expected_updated_at timestamptz,
  p_previous_groups uuid[],p_groups uuid[]
)
returns public.docks language plpgsql set search_path=''
as $$
declare
  saved public.docks;
  existing uuid[];
begin
  if auth.uid() is null or not public.is_latest_board_session()
    or coalesce(public.get_dock_access()->>'role','') not in ('Owner','Admin') then
    raise exception 'Admin access required' using errcode='42501';
  end if;
  if p_groups is null or p_previous_groups is null or array_position(p_groups,null) is not null
      or array_position(p_previous_groups,null) is not null then
    raise exception 'Invalid grouping selection';
  end if;
  saved:=public.save_dock_details(p_id,p_notes,p_is_hidden,p_expected_updated_at);
  if p_groups=p_previous_groups then return saved;end if;
  perform id from public.dock_groups where building=saved.building order by id for update;
  select coalesce(array_agg(id order by id),'{}'::uuid[]) into existing
  from public.dock_groups where building=saved.building and p_id=any(dock_ids);
  if existing is distinct from (select coalesce(array_agg(x order by x),'{}'::uuid[]) from unnest(p_previous_groups) x) then
    raise exception 'This dock grouping changed. Reopen the dock before saving.';
  end if;
  if exists(select 1 from unnest(p_groups) x where not exists(
    select 1 from public.dock_groups g where g.id=x and g.building=saved.building
  )) then
    raise exception 'A grouping is no longer available. Reopen the dock before saving.';
  end if;
  update public.dock_groups
  set dock_ids=case when id=any(p_groups) then array_append(dock_ids,p_id) else array_remove(dock_ids,p_id) end
  where building=saved.building and (p_id=any(dock_ids)) is distinct from (id=any(p_groups));
  return saved;
end;
$$;
revoke execute on function public.save_dock_details_and_groups(uuid,text,boolean,timestamptz,uuid[],uuid[]) from public,anon;
grant execute on function public.save_dock_details_and_groups(uuid,text,boolean,timestamptz,uuid[],uuid[]) to authenticated;
