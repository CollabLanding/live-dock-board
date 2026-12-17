create table dock_private.dock_note_history (
 id bigint generated always as identity primary key,
 dock_id uuid not null,
 changed_at timestamptz not null default now(),
 previous_notes text,
 new_notes text
);
alter table dock_private.dock_note_history enable row level security;
create index dock_note_history_by_dock on dock_private.dock_note_history(dock_id,changed_at,id);
create index if not exists dock_history_by_dock_time on public.dock_history(dock_id,changed_at,id);

create function dock_private.record_dock_note_history() returns trigger
language plpgsql security definer set search_path='' as $fn$
begin
 insert into dock_private.dock_note_history(dock_id,previous_notes,new_notes)
 values(new.id,old.notes,new.notes);
 return null;
end
$fn$;
revoke all on function dock_private.record_dock_note_history() from public,anon,authenticated;
create trigger record_dock_note_history after update on public.docks
 for each row when (old.notes is distinct from new.notes)
 execute function dock_private.record_dock_note_history();

create function public.get_dock_change_history(p_dock_id uuid,p_offset integer default 0)
returns table(changed_at timestamptz,kind text,previous_value text,new_value text)
language plpgsql stable security definer set search_path='' as $fn$
begin
 if auth.uid() is null or coalesce(dock_private.role(),'') not in ('Owner','Admin') then
   raise exception 'Dock history access required' using errcode='42501';
 end if;
 return query
 select h.at,h.kind,h.before_value,h.after_value from (
   select s.changed_at as at,'Status'::text as kind,
     case when s.old_status='Custom' then coalesce(s.old_custom_status_text,s.old_status) else s.old_status end as before_value,
     case when s.new_status='Custom' then coalesce(s.new_custom_status_text,s.new_status) else s.new_status end as after_value,s.id
   from public.dock_history s
   where s.dock_id=p_dock_id and (s.old_status,s.old_custom_status_text) is distinct from (s.new_status,s.new_custom_status_text)
   union all
   select n.changed_at,'Note',n.previous_notes,n.new_notes,n.id
   from dock_private.dock_note_history n where n.dock_id=p_dock_id
 ) h order by h.at,h.kind,h.id offset greatest(p_offset,0) limit 51;
end
$fn$;
revoke all on function public.get_dock_change_history(uuid,integer) from public,anon,authenticated;
grant execute on function public.get_dock_change_history(uuid,integer) to authenticated;
