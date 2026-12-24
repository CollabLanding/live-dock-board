alter table dock_private.dock_note_history add column changed_by_username text;

create or replace function dock_private.record_dock_note_history()
returns trigger language plpgsql security definer set search_path to ''
as $function$
begin
 insert into dock_private.dock_note_history(dock_id,previous_notes,new_notes,changed_by_username)
 values(new.id,old.notes,new.notes,
   nullif(split_part(coalesce(nullif(auth.jwt()->>'email',''),(select email from auth.users where id=auth.uid())),'@',1),''));
 return null;
end
$function$;

CREATE OR REPLACE FUNCTION public.get_dock_history_entries(p_dock_id uuid, p_offset integer DEFAULT 0)
 RETURNS TABLE(changed_at timestamp with time zone, kind text, previous_value text, new_value text, username text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if auth.uid() is null or coalesce(dock_private.role(),'') not in ('Owner','Admin') then
   raise exception 'Dock history access required' using errcode='42501';
 end if;
 return query
 select h.at,h.kind,h.before_value,h.after_value,h.username from (
   select s.changed_at as at,'Status'::text as kind,
     case when s.old_status='Custom' then coalesce(s.old_custom_status_text,s.old_status) else s.old_status end as before_value,
     case when s.new_status='Custom' then coalesce(s.new_custom_status_text,s.new_status) else s.new_status end as after_value,s.id,
     coalesce(nullif(split_part(coalesce(nullif(s.changed_by_email,''),u.email),'@',1),''),nullif(s.transfer_driver_name,'')) as username
   from public.dock_history s left join auth.users u on u.id=s.changed_by
   where s.dock_id=p_dock_id and (s.old_status,s.old_custom_status_text) is distinct from (s.new_status,s.new_custom_status_text)
   union all
   select n.changed_at,'Note',n.previous_notes,n.new_notes,n.id,n.changed_by_username
   from dock_private.dock_note_history n where n.dock_id=p_dock_id
 ) h order by h.at desc,h.kind,h.id desc offset greatest(p_offset,0) limit 51;
end
$function$;
revoke all on function public.get_dock_history_entries(uuid,integer) from public,anon;
grant execute on function public.get_dock_history_entries(uuid,integer) to authenticated;
