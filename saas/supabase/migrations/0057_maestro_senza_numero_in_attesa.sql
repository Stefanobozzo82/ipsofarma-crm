-- 0057 — Documenti Maestro letti "senza numero" mentre li stai creando.
-- Un ordine letto dalla sincronizzazione quando in Maestro aveva ancora
-- numero 0 veniva scartato per sempre ("ignorato"): così sono mancati
-- OC 281, OC 283 e OF 283 del novembre 2026. Ora resta "in attesa" e viene
-- riletto finché non ha il numero.
do $x$
declare d text; old text := $o$v_esito := 'ignorato'; v_motivo := 'documento senza numero in Maestro (n. 0)';$o$;
  nw text := $n$v_esito := 'in_attesa'; v_motivo := 'documento senza numero in Maestro (n. 0): lo rileggo quando avrà il numero';$n$;
begin
  select pg_get_functiondef('public.maestro_import'::regproc) into d;
  if position(nw in d) > 0 then return; end if;
  if position(old in d) = 0 then raise exception 'maestro_import: testo da sostituire non trovato'; end if;
  execute replace(d, old, nw);
end $x$;
