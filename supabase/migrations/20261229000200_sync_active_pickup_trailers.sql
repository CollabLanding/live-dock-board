create function dock_private.publish_yard_pickup_trailers()
returns void language plpgsql security definer set search_path to ''
as $sync$
declare secret text; snapshot jsonb;
begin
 select decrypted_secret into secret from vault.decrypted_secrets where name='transfer_trailer_bridge';
 if secret is null then raise exception 'Yard trailer sync is not configured';end if;
 select jsonb_build_object('kind','yard_pickup_trailers','observed_at',clock_timestamp(),'docks',
   coalesce(jsonb_agg(jsonb_build_object('building',d.building,'dock_number',d.dock_number,
    'trailer_number',d.trailer_number) order by d.building,d.dock_number),'[]'::jsonb))
 into snapshot from public.docks d where not d.is_hidden and d.trailer_number is not null;
 perform net.http_post(
   url:='https://nqdadzlvtmsybcnntkny.supabase.co/rest/v1/rpc/receive_yard_pickup_trailers',
   headers:=jsonb_build_object('Content-Type','application/json','apikey','sb_publishable_1p6DHlwjQ2Wn7tVDCJYMsg_hW7sx5tP'),
   body:=jsonb_build_object('p_snapshot',snapshot,'p_signature',
    pg_catalog.encode(extensions.hmac(snapshot::text,secret,'sha256'),'hex')),
   timeout_milliseconds:=8000);
end
$sync$;
revoke all on function dock_private.publish_yard_pickup_trailers() from public,anon,authenticated;

select cron.schedule('yard-pickup-trailer-sync','15 seconds','select dock_private.publish_yard_pickup_trailers()');
