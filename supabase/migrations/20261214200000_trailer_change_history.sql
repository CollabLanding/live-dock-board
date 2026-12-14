create table public.trailer_change_history (
  id bigint generated always as identity primary key,
  trailer_id uuid not null,
  changed_at timestamptz not null default clock_timestamp(),
  previous_status text,
  new_status text,
  previous_notes text,
  new_notes text
);

create index trailer_change_history_trailer_id_idx
  on public.trailer_change_history (trailer_id,id);

alter table public.trailer_change_history enable row level security;
revoke all on public.trailer_change_history from anon,authenticated;
grant select on public.trailer_change_history to authenticated;
create policy "Board users read trailer change history"
  on public.trailer_change_history for select to authenticated
  using ((select dock_private.can('view_board')) or (select dock_private.role()) in ('Owner','Admin'));

create function dock_private.log_trailer_change() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  old_status text := case when old.is_downed then 'Downed' else old.category end;
  next_status text := case when new.is_downed then 'Downed' else new.category end;
  status_changed boolean := old_status is distinct from next_status;
  notes_changed boolean := coalesce(old.notes,'') is distinct from coalesce(new.notes,'');
begin
  if status_changed or notes_changed then
    insert into public.trailer_change_history
      (trailer_id,previous_status,new_status,previous_notes,new_notes)
    values
      (new.id,case when status_changed then old_status end,
       case when status_changed then next_status end,
       case when notes_changed then coalesce(old.notes,'') end,
       case when notes_changed then coalesce(new.notes,'') end);
  end if;
  return new;
end $$;

revoke all on function dock_private.log_trailer_change() from public,anon,authenticated;
create trigger log_trailer_change after update of category,is_downed,notes on public.trailers
  for each row execute function dock_private.log_trailer_change();
