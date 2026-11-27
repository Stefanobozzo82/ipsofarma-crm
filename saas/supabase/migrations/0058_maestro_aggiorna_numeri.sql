-- 0058 — Numeri cambiati in Maestro dopo la sincronizzazione.
-- Se in Maestro si rinumera un documento già importato (es. il DDT Tirrenia
-- passato da 379 a 380 il 27/11/2026), il gestionale teneva il numero vecchio
-- e il nuovo documento con quel numero restava in conflitto. Ora, a ogni
-- sincronizzazione, il numero si allinea a Maestro insieme ai riferimenti che
-- lo citano per numero (ordini, DDT, note di credito). Se il numero nuovo è
-- già usato da un altro documento non si tocca nulla: si riprova al giro dopo.
create or replace function public.maestro_aggiorna_numeri(p_company_id uuid)
returns jsonb
language plpgsql
set search_path to 'public'
as $function$
declare r record; v_cur text; v_new text; v_base text; v_tab text; v_used boolean;
  v_rinum jsonb := '[]'::jsonb; v_saltati jsonb := '[]'::jsonb;
begin
  for r in
    select l.tabella, l.numreg, l.doc_tipo, l.doc_id, h.dati
    from maestro_import_log l
    join maestro_records h on h.company_id = l.company_id and h.tabella = l.tabella
      and h.dati->>'NUMREG' = l.numreg::text and not h.deleted
    where l.company_id = p_company_id and l.esito in ('importato', 'presente') and l.doc_id is not null
      and l.tabella in ('BOLLE', 'VENDITE', 'ORDINICL', 'ORDINI', 'ACQUISTI')
      and l.doc_tipo in ('ddt', 'fatture_cliente', 'note_credito', 'ordini_cliente', 'ordini_fornitore',
                         'fatture_fornitore', 'note_credito_fornitore')
  loop
    v_tab := r.doc_tipo;
    execute format('select num from public.%I where id = $1 and company_id = $2', v_tab) into v_cur using r.doc_id, p_company_id;
    continue when v_cur is null;
    if r.tabella = 'ACQUISTI' then
      -- Numero del fornitore: si confronta senza badare a "\" e "/" e al
      -- suffisso "-2" aggiunto per i doppioni.
      v_new := nullif(btrim(r.dati->>'NUMERO'), '');
      continue when v_new is null;
      continue when translate(v_new, '\', '/') = translate(regexp_replace(v_cur, '-[0-9]+$', ''), '\', '/')
                 or translate(v_new, '\', '/') = translate(v_cur, '\', '/');
      v_new := translate(v_new, '\', '/');
    else
      -- PREFISSO/ANNO/NNNN: stesso prefisso e anno, numero da Maestro.
      continue when coalesce(r.dati->>'NUMFAT', '') !~ '^[0-9]+$' or (r.dati->>'NUMFAT')::int = 0;
      continue when v_cur !~ '^[A-Z]+/[0-9]{4}/';
      v_base := split_part(v_cur, '/', 1) || '/' || split_part(v_cur, '/', 2) || '/' || lpad(r.dati->>'NUMFAT', 4, '0');
      continue when regexp_replace(v_cur, '-(M|[0-9]+)$', '') = v_base;
      v_new := v_base;
    end if;
    execute format('select exists (select 1 from public.%I where company_id = $1 and num = $2 and id <> $3)', v_tab)
      into v_used using p_company_id, v_new, r.doc_id;
    if v_used then
      v_saltati := v_saltati || jsonb_build_object('da', v_cur, 'a', v_new);
      continue;
    end if;
    -- Prima i riferimenti per numero, poi il documento (il controllo sulle
    -- note di credito blocca la rinumerazione di una fattura ancora citata
    -- col numero vecchio).
    update ordini_cliente set extra = replace(extra::text, to_jsonb(v_cur)::text, to_jsonb(v_new)::text)::jsonb
      where company_id = p_company_id and strpos(extra::text, to_jsonb(v_cur)::text) > 0;
    update ordini_fornitore set extra = replace(extra::text, to_jsonb(v_cur)::text, to_jsonb(v_new)::text)::jsonb,
        ftf_ids = replace(ftf_ids::text, to_jsonb(v_cur)::text, to_jsonb(v_new)::text)::jsonb
      where company_id = p_company_id and (strpos(extra::text, to_jsonb(v_cur)::text) > 0 or strpos(ftf_ids::text, to_jsonb(v_cur)::text) > 0);
    update ddt set extra = replace(extra::text, to_jsonb(v_cur)::text, to_jsonb(v_new)::text)::jsonb
      where company_id = p_company_id and strpos(extra::text, to_jsonb(v_cur)::text) > 0;
    update ddt_fornitore set extra = replace(extra::text, to_jsonb(v_cur)::text, to_jsonb(v_new)::text)::jsonb
      where company_id = p_company_id and strpos(extra::text, to_jsonb(v_cur)::text) > 0;
    update note_credito set extra = replace(extra::text, to_jsonb(v_cur)::text, to_jsonb(v_new)::text)::jsonb
      where company_id = p_company_id and strpos(extra::text, to_jsonb(v_cur)::text) > 0;
    update note_credito_fornitore set extra = replace(extra::text, to_jsonb(v_cur)::text, to_jsonb(v_new)::text)::jsonb
      where company_id = p_company_id and strpos(extra::text, to_jsonb(v_cur)::text) > 0;
    execute format('update public.%I set num = $1 where id = $2 and company_id = $3', v_tab) using v_new, r.doc_id, p_company_id;
    update maestro_import_log set doc_num = v_new
      where company_id = p_company_id and tabella = r.tabella and numreg = r.numreg;
    v_rinum := v_rinum || jsonb_build_object('da', v_cur, 'a', v_new);
  end loop;
  return jsonb_build_object('rinumerati', v_rinum, 'saltati', v_saltati);
end;
$function$;

-- Chiamata a ogni sincronizzazione, prima degli altri allineamenti.
do $x$
declare d text; old text := $o$  perform maestro_aggiorna_modificati(p_company_id);$o$;
  nw text := $n$  perform maestro_aggiorna_numeri(p_company_id);
  perform maestro_aggiorna_modificati(p_company_id);$n$;
begin
  select pg_get_functiondef('public.maestro_import'::regproc) into d;
  if position('maestro_aggiorna_numeri' in d) > 0 then return; end if;
  if position(old in d) = 0 then raise exception 'maestro_import: punto di aggancio non trovato'; end if;
  execute replace(d, old, nw);
end $x$;
