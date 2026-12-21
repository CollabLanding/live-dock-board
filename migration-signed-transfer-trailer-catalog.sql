create function public.get_transfer_bridge_trailer_catalog(p_time bigint,p_signature text)
returns jsonb language plpgsql stable security definer set search_path='' as $fn$
declare secret text;
begin
 select decrypted_secret into secret from vault.decrypted_secrets where name='transfer_trailer_bridge';
 if secret is null or p_time is null or abs(extract(epoch from now())-p_time)>120 or p_signature is distinct from
    encode(extensions.hmac('trailer-catalog:'||p_time::text,secret,'sha256'),'hex') then
   raise exception 'Invalid trailer catalog request' using errcode='42501';
 end if;
 return coalesce((select jsonb_agg(number order by number) from public.trailers),'[]'::jsonb);
end
$fn$;
revoke all on function public.get_transfer_bridge_trailer_catalog(bigint,text) from public,anon,authenticated;
grant execute on function public.get_transfer_bridge_trailer_catalog(bigint,text) to anon;
