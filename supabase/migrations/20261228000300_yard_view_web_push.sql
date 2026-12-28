create extension if not exists pg_net with schema extensions;

create table dock_private.yard_push_config (
 singleton boolean primary key default true check(singleton),
 webhook_secret text not null default encode(extensions.gen_random_bytes(32),'hex'),
 public_key text,
 private_key text
);
insert into dock_private.yard_push_config default values;
create table dock_private.yard_push_subscriptions (
 endpoint text primary key,
 user_id uuid not null references auth.users(id) on delete cascade,
 session_id uuid not null references auth.sessions(id) on delete cascade,
 subscription jsonb not null,
 chat boolean not null,
 requests boolean not null
);
alter table dock_private.yard_push_config enable row level security;
alter table dock_private.yard_push_subscriptions enable row level security;
revoke all on dock_private.yard_push_config,dock_private.yard_push_subscriptions from public,anon,authenticated;

create function public.manage_yard_push(p_subscription jsonb default null,p_remove boolean default false,
 p_chat boolean default null,p_requests boolean default null)
returns jsonb language plpgsql security definer set search_path to ''
as $push$
declare uid uuid:=auth.uid(); sid uuid; endpoint_url text:=p_subscription->>'endpoint';
 public_vapid text; saved dock_private.yard_push_subscriptions%rowtype;
begin
 if uid is null or not public.is_latest_board_session() then
  raise exception 'Sign in to manage notifications' using errcode='42501';
 end if;
 sid:=(auth.jwt()->>'session_id')::uuid;
 if p_remove then
  delete from dock_private.yard_push_subscriptions where endpoint=endpoint_url and user_id=uid;
  return jsonb_build_object('enabled',false);
 end if;
 if not dock_private.can('chat') and not dock_private.can('view_activity') then
  raise exception 'Notification access required' using errcode='42501';
 end if;
 select c.public_key into public_vapid from dock_private.yard_push_config c;
 if p_chat is not null or p_requests is not null then
  if public_vapid is null or length(endpoint_url)>2048 or endpoint_url is null
   or endpoint_url !~ '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)*push\.apple\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)+notify\.windows\.com)/'
   or coalesce(p_subscription->'keys'->>'p256dh','') !~ '^[A-Za-z0-9_-]{87}$'
   or coalesce(p_subscription->'keys'->>'auth','') !~ '^[A-Za-z0-9_-]{22}$' then
   raise exception 'Push setup is unavailable for this device';
  end if;
  insert into dock_private.yard_push_subscriptions(endpoint,user_id,session_id,subscription,chat,requests)
  values(endpoint_url,uid,sid,p_subscription,coalesce(p_chat,false) and dock_private.can('chat'),
    coalesce(p_requests,false) and dock_private.can('view_activity'))
  on conflict(endpoint) do update set user_id=excluded.user_id,session_id=excluded.session_id,
    subscription=excluded.subscription,chat=excluded.chat,requests=excluded.requests;
 end if;
 select * into saved from dock_private.yard_push_subscriptions
 where endpoint=endpoint_url and user_id=uid and session_id=sid;
 return jsonb_build_object('publicKey',public_vapid,'enabled',saved.endpoint is not null,
  'chat',coalesce(saved.chat,true),'requests',coalesce(saved.requests,true),
  'canChat',dock_private.can('chat'),'canRequests',dock_private.can('view_activity'));
end
$push$;
revoke all on function public.manage_yard_push(jsonb,boolean,boolean,boolean) from public,anon;
grant execute on function public.manage_yard_push(jsonb,boolean,boolean,boolean) to authenticated;

create function public.yard_push_dispatch(p_secret text,p_kind text,p_event_id text default null,
 p_endpoint text default null,p_public_key text default null,p_private_key text default null)
returns jsonb language plpgsql security definer set search_path to ''
as $push$
declare cfg dock_private.yard_push_config; sender uuid; key_name text;
begin
 select * into cfg from dock_private.yard_push_config where webhook_secret=p_secret;
 if not found then return null; end if;
 if p_kind='initialize' then
  if coalesce(p_public_key,'') !~ '^[A-Za-z0-9_-]{87}$' or coalesce(p_private_key,'') !~ '^[A-Za-z0-9_-]{43}$' then
   raise exception 'Invalid notification configuration';
  end if;
  update dock_private.yard_push_config set public_key=p_public_key,private_key=p_private_key where public_key is null;
  return jsonb_build_object('ready',true);
 end if;
 if p_endpoint is not null then
  delete from dock_private.yard_push_subscriptions where endpoint=p_endpoint;
  return '{}'::jsonb;
 end if;
 if cfg.public_key is null then return null; end if;
 if p_kind='chat' then
  key_name:='chat';
  select m.user_id into sender from public.chat_messages m where id=p_event_id::bigint
    and m.created_at>=now()-interval '5 minutes' and m.message<>'__LIVE_TRAILER_BOARD_CLEAR_CHAT_V1__';
 elsif p_kind='requests' then
  key_name:='view_activity';
  select h.changed_by into sender from public.dock_history h join public.docks d on d.id=h.dock_id
  where h.id=p_event_id::bigint and h.changed_at>=now()-interval '5 minutes'
   and h.activity_status is distinct from 'Done' and not d.is_hidden and (
    (h.new_status='Need An Empty' and h.old_status is distinct from h.new_status and d.status='Need An Empty')
    or ((h.new_instruction_type is not null or h.new_move_to_building is not null)
      and (h.old_instruction_type,h.old_move_to_building,h.old_move_to_dock_number,h.old_move_to_group)
       is distinct from (h.new_instruction_type,h.new_move_to_building,h.new_move_to_dock_number,h.new_move_to_group)
      and (h.new_instruction_type,h.new_move_to_building,h.new_move_to_dock_number,h.new_move_to_group)
       is not distinct from (d.instruction_type,d.move_to_building,d.move_to_dock_number,d.move_to_group)));
 else return null;
 end if;
 if not found then return jsonb_build_object('subscriptions','[]'::jsonb);end if;
 return jsonb_build_object('publicKey',cfg.public_key,'privateKey',cfg.private_key,'subscriptions',(
  select coalesce(jsonb_agg(s.subscription),'[]'::jsonb)
  from dock_private.yard_push_subscriptions s
  join board_session_private.latest_session l on l.user_id=s.user_id and l.session_id=s.session_id
  join auth.sessions a on a.id=s.session_id and a.user_id=s.user_id and (a.not_after is null or a.not_after>now())
  left join dock_private.user_access u on u.user_id=s.user_id
  left join dock_private.role_permissions p on p.role=coalesce(u.role,'Driver')
  where s.user_id is distinct from sender and (case when p_kind='chat' then s.chat else s.requests end)
   and (u.role='Owner' or coalesce((p.permissions->>key_name)::boolean,false))
 ));
end
$push$;
revoke all on function public.yard_push_dispatch(text,text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.yard_push_dispatch(text,text,text,text,text,text) to service_role;

create function dock_private.queue_yard_push(p_kind text,p_id bigint)
returns void language plpgsql security definer set search_path to ''
as $push$
declare secret text;
begin
 if p_kind<>'initialize' and not exists (select 1 from dock_private.yard_push_subscriptions s
   where case when p_kind='chat' then s.chat else s.requests end) then return;end if;
 select c.webhook_secret into secret from dock_private.yard_push_config c
 where p_kind='initialize' or c.public_key is not null;
 if secret is null then return;end if;
 perform net.http_post(
  url:='https://wcbmyrtpmrwstbmkeqjt.supabase.co/functions/v1/yard-view-push',
  body:=jsonb_build_object('kind',p_kind,'eventId',p_id::text),
  headers:=jsonb_build_object('Content-Type','application/json','x-yard-push-secret',secret),
  timeout_milliseconds:=20000);
exception when others then
 raise warning 'Could not queue Yard View push';
end
$push$;
revoke all on function dock_private.queue_yard_push(text,bigint) from public,anon,authenticated;

create function dock_private.notify_yard_push()
returns trigger language plpgsql security definer set search_path to ''
as $push$
begin
 if tg_table_name='chat_messages' then
  if new.message<>'__LIVE_TRAILER_BOARD_CLEAR_CHAT_V1__' then perform dock_private.queue_yard_push('chat',new.id);end if;
 else
  if (new.new_status='Need An Empty' and new.old_status is distinct from new.new_status)
    or ((new.new_instruction_type is not null or new.new_move_to_building is not null)
     and (new.old_instruction_type,new.old_move_to_building,new.old_move_to_dock_number,new.old_move_to_group)
      is distinct from (new.new_instruction_type,new.new_move_to_building,new.new_move_to_dock_number,new.new_move_to_group))
   then perform dock_private.queue_yard_push('requests',new.id);end if;
 end if;
 return new;
end
$push$;
revoke all on function dock_private.notify_yard_push() from public,anon,authenticated;
create trigger notify_yard_chat_push after insert on public.chat_messages
 for each row execute function dock_private.notify_yard_push();
create trigger notify_yard_request_push after insert on public.dock_history
 for each row execute function dock_private.notify_yard_push();
