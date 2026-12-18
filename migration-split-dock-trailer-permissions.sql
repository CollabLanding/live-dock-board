do $migration$
declare
  target regprocedure;
  definition text;
  old_field constant text := 'new.status,new.custom_status_text,new.trailer_number,new.load_number';
  new_field constant text := 'new.status,new.custom_status_text,new.load_number';
  anchor constant text := 'if (new.instruction_type,';
begin
  foreach target in array array[
    'dock_private.assign_trailer(uuid,text)'::regprocedure,
    'dock_private.release_trailer(uuid,text)'::regprocedure
  ] loop
    definition:=pg_get_functiondef(target);
    if strpos(definition, 'can(''assign_trailers'')')=0 then
      if strpos(definition,'can(''update_status'')')=0 then raise exception 'Unexpected trailer access guard in %',target; end if;
      execute replace(replace(definition,'can(''update_status'')','can(''assign_trailers'')'),'Dock status access required','Trailer assignment access required');
    end if;
  end loop;
  definition:=pg_get_functiondef('dock_private.enforce_dock_update()'::regprocedure);
  if strpos(definition,'can(''assign_trailers'')')=0 then
    if strpos(definition,old_field)=0 or strpos(definition,replace(old_field,'new.','old.'))=0 or strpos(definition,anchor)=0 then
      raise exception 'Unexpected dock update guard';
    end if;
    definition:=replace(replace(definition,old_field,new_field),replace(old_field,'new.','old.'),replace(new_field,'new.','old.'));
    execute replace(definition,anchor,$guard$if new.trailer_number is distinct from old.trailer_number
 and not (new.status='Open Dock' and old.status is distinct from new.status and new.trailer_number is null)
 and not dock_private.can('assign_trailers') then
 raise exception 'Trailer assignment access required' using errcode='42501';
end if;
$guard$||anchor);
  end if;
end
$migration$;

create function dock_private.enforce_trailer_status_permission() returns trigger
language plpgsql set search_path='' as $function$
begin
  if auth.uid() is null then return new; end if;
  if tg_op='INSERT' then
    if new.category='Active' and new.is_downed is not true then return new; end if;
  elsif (new.category,new.is_downed) is not distinct from (old.category,old.is_downed) then
    return new;
  end if;
  if not dock_private.can('edit_trailer_status') then
    raise exception 'Trailer status access required' using errcode='42501';
  end if;
  return new;
end
$function$;
revoke all on function dock_private.enforce_trailer_status_permission() from public,anon,authenticated;
create trigger enforce_trailer_status_permission before insert or update of category,is_downed on public.trailers
 for each row execute function dock_private.enforce_trailer_status_permission();

update dock_private.role_permissions
set permissions=permissions||jsonb_build_object(
  'assign_trailers',coalesce((permissions->>'update_status')::boolean,false),
  'edit_trailer_status',role='Admin')
where not permissions ? 'assign_trailers';

update dock_private.permission_config c
set catalog=(select jsonb_agg(feature order by position) from (
  select case when f->>'key'='update_status' then f||'{"label":"Change dock status and details"}'::jsonb else f end as feature,ordinality*3 as position
  from jsonb_array_elements(c.catalog) with ordinality x(f,ordinality)
  union all
  select '{"key":"assign_trailers","label":"Assign and release trailers at docks","fixed":false,"adminOnly":false,"dependencies":["view_board"]}'::jsonb,ordinality*3+1
  from jsonb_array_elements(c.catalog) with ordinality x(f,ordinality) where f->>'key'='update_status'
  union all
  select '{"key":"edit_trailer_status","label":"Change trailer group and status","fixed":false,"adminOnly":true,"dependencies":[]}'::jsonb,ordinality*3+2
  from jsonb_array_elements(c.catalog) with ordinality x(f,ordinality) where f->>'key'='update_status'
) features),revision=revision+1
where not exists(select from jsonb_array_elements(c.catalog) f where f->>'key'='assign_trailers');
