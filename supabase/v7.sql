-- ---------- Versjon 7: bookmakeren kan slette deltakere ----------
-- Sletter deltakeren med alle bettene og nøkkelen. Kjøres etter v6.sql. Kan kjøres flere ganger.
create or replace function fb_delete_player(p_room text, p_pin text, p_player bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fb_auth(p_room, p_pin);
  delete from fb_players where id = p_player and room = p_room;
  if not found then raise exception 'Fant ikke deltakeren.'; end if;
  update fb_rooms set updated_at = now() where id = p_room;
end $$;

grant execute on function fb_delete_player(text, text, bigint) to anon, authenticated;
