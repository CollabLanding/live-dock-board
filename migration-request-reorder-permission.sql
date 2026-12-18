update dock_private.role_permissions
set permissions=permissions||jsonb_build_object('reorder_requests',
 role<>'Driver' and (coalesce((permissions->>'request_moves')::boolean,false)
 or coalesce((permissions->>'respond_moves')::boolean,false)
 or coalesce((permissions->>'update_status')::boolean,false)))
where not permissions ? 'reorder_requests';

update dock_private.permission_config c
set catalog=catalog||'[{"key":"reorder_requests","label":"Reorder requests","fixed":false,"adminOnly":false,"dependencies":["view_activity"]}]'::jsonb,
 revision=revision+1
where not exists(select from jsonb_array_elements(c.catalog) f where f->>'key'='reorder_requests');

do $migration$
declare
 def text:=pg_get_functiondef('public.reorder_dock_requests(bigint[],bigint[])'::regprocedure);
 old_guard constant text:=$guard$not (dock_private.can('request_moves') or dock_private.can('respond_moves') or dock_private.can('update_status'))$guard$;
begin
 if strpos(def,$guard$dock_private.can('reorder_requests')$guard$)>0 then return; end if;
 if strpos(def,old_guard)=0 then raise exception 'Unexpected request reorder guard'; end if;
 execute replace(def,old_guard,$guard$not dock_private.can('reorder_requests')$guard$);
end
$migration$;
