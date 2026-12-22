alter table public.dock_history
 add column transfer_move_number bigint,
 add column transfer_driver_name text;

do $migration$
declare
 def text:=pg_get_functiondef('public.receive_transfer_trailer_events(jsonb,text)'::regprocedure);
 declaration constant text:=$anchor$attachment_time timestamptz;$anchor$;
 existing_update constant text:=$anchor$updated_by=null, updated_by_email=null where id=d.id;$anchor$;
begin
 if strpos(def,declaration)=0 or strpos(def,existing_update)=0 then
  raise exception 'Unsupported transfer departure receiver definition';
 end if;
 def:=replace(def,declaration,declaration||' cleared_at timestamptz;');
 def:=replace(def,existing_update,$patch$updated_by=null, updated_by_email=null where id=d.id returning updated_at into cleared_at;
         if d.status is distinct from 'Open Dock' then
           update public.dock_history set transfer_move_number=e.move_number,transfer_driver_name=coalesce(e.driver,prior.driver)
           where id=(select h.id from public.dock_history h
             where h.dock_id=d.id and h.changed_at=cleared_at and h.old_status=d.status
                and h.new_status='Open Dock' and h.changed_by is null and h.changed_by_email is null
             order by h.id desc limit 1);
         end if;$patch$);
 execute def;
end
$migration$;
