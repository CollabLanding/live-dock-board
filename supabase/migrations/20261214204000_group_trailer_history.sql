alter table public.trailer_change_history add column save_transaction bigint;

-- Recover split entries only when the original rows belong to the same transaction.
with pairs as (
  select trailer_id,xmin,min(id) as first_id
  from public.trailer_change_history
  where xmin::text::bigint>2
  group by trailer_id,xmin
  having count(*)=2
    and count(new_status)=1 and count(new_notes)=1
    and count(*) filter(where (new_status is null)<>(new_notes is null))=2
)
update public.trailer_change_history h set save_transaction=-p.first_id
from pairs p where h.trailer_id=p.trailer_id and h.xmin=p.xmin;

create unique index trailer_change_history_save_transaction_idx
  on public.trailer_change_history(trailer_id,save_transaction) where save_transaction>0;

create or replace function dock_private.log_trailer_change() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  old_status text:=case when old.is_downed then 'Downed' else old.category end;
  next_status text:=case when new.is_downed then 'Downed' else new.category end;
begin
  if (old_status,coalesce(old.notes,'')) is distinct from (next_status,coalesce(new.notes,'')) then
    insert into public.trailer_change_history as h
      (trailer_id,save_transaction,previous_status,new_status,previous_notes,new_notes)
    values
      (new.id,pg_catalog.txid_current(),old_status,next_status,coalesce(old.notes,''),coalesce(new.notes,''))
    on conflict (trailer_id,save_transaction) where save_transaction>0 do update
      set new_status=excluded.new_status,new_notes=excluded.new_notes;
  end if;
  return new;
end $$;

create view public.trailer_history_records with (security_invoker=true) as
select
  min(id) as id,trailer_id,min(changed_at) as changed_at,
  max(previous_status) as previous_status,max(new_status) as new_status,
  max(previous_notes) as previous_notes,max(new_notes) as new_notes
from public.trailer_change_history
group by trailer_id,coalesce(save_transaction,-id),save_transaction is not null;

revoke all on public.trailer_history_records from anon,authenticated;
grant select on public.trailer_history_records to authenticated;
