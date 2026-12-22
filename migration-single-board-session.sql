create schema if not exists board_session_private;
revoke all on schema board_session_private from public,anon,authenticated;

create table board_session_private.latest_session (
 user_id uuid primary key,
 session_id uuid not null,
 signed_in_at timestamptz not null
);
alter table board_session_private.latest_session enable row level security;

create function board_session_private.remember_sign_in() returns trigger
language plpgsql security definer set search_path='' as $fn$
begin
 insert into board_session_private.latest_session as latest(user_id,session_id,signed_in_at)
 values(new.user_id,new.id,coalesce(new.created_at,statement_timestamp()))
 on conflict(user_id) do update set session_id=excluded.session_id,signed_in_at=excluded.signed_in_at
 where (latest.signed_in_at,latest.session_id)<(excluded.signed_in_at,excluded.session_id);
 return new;
end
$fn$;
revoke all on function board_session_private.remember_sign_in() from public,anon,authenticated;
create trigger board_remember_sign_in after insert on auth.sessions
 for each row execute function board_session_private.remember_sign_in();

insert into board_session_private.latest_session as latest(user_id,session_id,signed_in_at)
select distinct on (user_id) user_id,id,coalesce(created_at,'-infinity'::timestamptz)
from auth.sessions order by user_id,coalesce(created_at,'-infinity'::timestamptz) desc,id desc
on conflict(user_id) do update set session_id=excluded.session_id,signed_in_at=excluded.signed_in_at
where (latest.signed_in_at,latest.session_id)<(excluded.signed_in_at,excluded.session_id);

create function public.is_latest_board_session() returns boolean
language sql stable security definer set search_path='' as $fn$
 select exists(
   select from board_session_private.latest_session l join auth.sessions s on s.id=l.session_id
   where l.user_id=auth.uid() and s.user_id=l.user_id and l.session_id::text=auth.jwt()->>'session_id'
     and (s.not_after is null or s.not_after>now())
 );
$fn$;
revoke all on function public.is_latest_board_session() from public,anon,authenticated;
grant execute on function public.is_latest_board_session() to authenticated;

create function public.require_latest_board_session() returns void
language plpgsql stable security definer set search_path='' as $fn$
begin
 if auth.jwt()->>'role'='authenticated' and not public.is_latest_board_session() then
   raise sqlstate 'PT403' using message='Board session replaced';
 end if;
end
$fn$;
revoke all on function public.require_latest_board_session() from public;
grant execute on function public.require_latest_board_session() to anon,authenticated,service_role;

do $migration$
declare live_table record;
begin
 for live_table in
   select t.schemaname,t.tablename from pg_publication_tables t
   join pg_namespace n on n.nspname=t.schemaname
   join pg_class c on c.relnamespace=n.oid and c.relname=t.tablename
   where t.pubname='supabase_realtime' and t.schemaname='public' and c.relrowsecurity
 loop
   execute format('create policy board_latest_session on %I.%I as restrictive for select to authenticated using ((select public.is_latest_board_session()))',
     live_table.schemaname,live_table.tablename);
 end loop;
 if exists(select from pg_roles r,unnest(r.rolconfig) setting where r.rolname='authenticator' and setting like 'pgrst.db_pre_request=%') then
   raise exception 'A Data API pre-request hook already exists';
 end if;
end
$migration$;

alter role authenticator set pgrst.db_pre_request='public.require_latest_board_session';
notify pgrst,'reload config';
notify pgrst,'reload schema';
