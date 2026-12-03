-- 0059 — Fattura/nota fornitore eliminata in Maestro e registrata di nuovo.
-- Quando in Maestro si sbaglia il numero del fornitore, si cancella la
-- registrazione e la si rifà (nuovo NUMREG). Il gestionale importava la
-- nuova come documento a sé e teneva la vecchia, che restava un doppione
-- (es. B. Braun 571812714 / 5718127143 del 26/11/2026).
-- Ora, a ogni sincronizzazione: se una registrazione ACQUISTI eliminata in
-- Maestro ha esattamente una registrazione valida con le stesse righe, lo
-- stesso fornitore e la stessa data, il documento vecchio viene eliminato e i
-- suoi collegamenti (ordine, DDT, pagamenti, note di credito) passano al
-- nuovo. Nei casi dubbi non si tocca nulla e resta la segnalazione.
create or replace function public.maestro_sostituisci_doppioni(p_company_id uuid)
returns jsonb
language plpgsql
set search_path to 'public'
as $function$
declare l record; n record; o jsonb; nw jsonb; v_cnt integer; v_fatti jsonb := '[]'::jsonb; v_saltati jsonb := '[]'::jsonb;
  v_motivo text;
begin
  for l in
    select * from maestro_import_log
    where company_id = p_company_id and tabella = 'ACQUISTI' and esito in ('importato', 'presente') and doc_id is not null
      and doc_tipo in ('fatture_fornitore', 'note_credito_fornitore') and contenuto is not null
      and exists (select 1 from maestro_records m where m.company_id = p_company_id and m.tabella = 'ACQUISTI'
                    and m.deleted and m.dati->>'NUMREG' = maestro_import_log.numreg::text)
      and not exists (select 1 from maestro_records m where m.company_id = p_company_id and m.tabella = 'ACQUISTI'
                        and not m.deleted and m.dati->>'NUMREG' = maestro_import_log.numreg::text)
  loop
    select count(*) into v_cnt from maestro_import_log x
    where x.company_id = p_company_id and x.tabella = 'ACQUISTI' and x.numreg <> l.numreg and x.esito in ('importato', 'presente')
      and x.doc_tipo = l.doc_tipo and x.doc_id is not null and x.doc_id <> l.doc_id
      and x.contenuto = l.contenuto and x.doc_party = l.doc_party and x.doc_data = l.doc_data
      and exists (select 1 from maestro_records m where m.company_id = p_company_id and m.tabella = 'ACQUISTI'
                    and not m.deleted and m.dati->>'NUMREG' = x.numreg::text);
    continue when v_cnt <> 1;
    select x.* into n from maestro_import_log x
    where x.company_id = p_company_id and x.tabella = 'ACQUISTI' and x.numreg <> l.numreg and x.esito in ('importato', 'presente')
      and x.doc_tipo = l.doc_tipo and x.doc_id is not null and x.doc_id <> l.doc_id
      and x.contenuto = l.contenuto and x.doc_party = l.doc_party and x.doc_data = l.doc_data
      and exists (select 1 from maestro_records m where m.company_id = p_company_id and m.tabella = 'ACQUISTI'
                    and not m.deleted and m.dati->>'NUMREG' = x.numreg::text);

    execute format('select to_jsonb(t) from public.%I t where company_id = $1 and id = $2 for update', l.doc_tipo)
      into o using p_company_id, l.doc_id;
    execute format('select to_jsonb(t) from public.%I t where company_id = $1 and id = $2 for update', l.doc_tipo)
      into nw using p_company_id, n.doc_id;
    continue when o is null or nw is null;

    if l.doc_tipo = 'fatture_fornitore' then
      -- Pagamenti su entrambi: non si sceglie da soli.
      if (coalesce((o->>'paid')::boolean, false) or jsonb_array_length(coalesce(o->'pagamenti', '[]')) > 0)
         and (coalesce((nw->>'paid')::boolean, false) or jsonb_array_length(coalesce(nw->'pagamenti', '[]')) > 0) then
        v_saltati := v_saltati || jsonb_build_object('doc', o->>'num', 'motivo', 'pagamenti su entrambe');
        continue;
      end if;
      if (o->>'ddtf_id') is not null and (nw->>'ddtf_id') is not null and o->>'ddtf_id' <> nw->>'ddtf_id' then
        v_saltati := v_saltati || jsonb_build_object('doc', o->>'num', 'motivo', 'DDT diversi');
        continue;
      end if;
      -- Collegamenti e pagamenti passano al documento nuovo (prima si stacca il DDT dal vecchio).
      update fatture_fornitore set ddtf_id = null where company_id = p_company_id and id = l.doc_id;
      update fatture_fornitore f set
          of_id = coalesce(f.of_id, (o->>'of_id')::uuid),
          ddtf_id = coalesce(f.ddtf_id, (o->>'ddtf_id')::uuid),
          paid = case when coalesce(f.paid, false) or jsonb_array_length(coalesce(f.pagamenti, '[]')) > 0 then f.paid else coalesce((o->>'paid')::boolean, false) end,
          paid_date = case when coalesce(f.paid, false) or jsonb_array_length(coalesce(f.pagamenti, '[]')) > 0 then f.paid_date else (o->>'paid_date')::date end,
          pagamenti = case when coalesce(f.paid, false) or jsonb_array_length(coalesce(f.pagamenti, '[]')) > 0 then f.pagamenti else coalesce(o->'pagamenti', '[]') end
        where f.company_id = p_company_id and f.id = n.doc_id;
      update note_credito_fornitore set fattura_id = n.doc_id where company_id = p_company_id and fattura_id = l.doc_id;
      update note_credito_fornitore set extra = jsonb_set(extra, '{ftfId}', to_jsonb(nw->>'num'))
        where company_id = p_company_id and extra->>'ftfId' = o->>'num';
      -- Ordini fornitore: riferimenti per numero.
      update ordini_fornitore x set
          ftf_ids = (select coalesce(jsonb_agg(v order by i), '[]'::jsonb) from (
                       select distinct on (v) v, i from (
                         select case when e #>> '{}' = o->>'num' then to_jsonb(nw->>'num') else e end v, i
                         from jsonb_array_elements(x.ftf_ids) with ordinality t(e, i)) a order by v, i) b),
          extra = case when x.extra->>'ftfId' = o->>'num' then jsonb_set(x.extra, '{ftfId}', to_jsonb(nw->>'num')) else x.extra end
        where x.company_id = p_company_id and (x.ftf_ids @> jsonb_build_array(o->>'num') or x.extra->>'ftfId' = o->>'num');
      update ddt_fornitore x set extra = jsonb_set(x.extra, '{ftfId}', to_jsonb(nw->>'num'))
        where x.company_id = p_company_id and x.extra->>'ftfId' = o->>'num';
    end if;

    begin
      execute format('delete from public.%I where company_id = $1 and id = $2', l.doc_tipo) using p_company_id, l.doc_id;
    exception when others then
      v_saltati := v_saltati || jsonb_build_object('doc', o->>'num', 'motivo', sqlerrm);
      continue;
    end;
    v_motivo := 'eliminato in Maestro e registrato di nuovo come ' || coalesce(nw->>'num', '') || ' il '
                || to_char(now() at time zone 'Europe/Rome', 'DD/MM/YYYY HH24:MI') || ': doppione ' || coalesce(o->>'num', '')
                || ' eliminato anche nel gestionale';
    update maestro_import_log set esito = 'ignorato', doc_id = null, contenuto = null, testata = null, motivo = v_motivo, updated_at = now()
      where company_id = l.company_id and tabella = l.tabella and numreg = l.numreg;
    v_fatti := v_fatti || jsonb_build_object('eliminato', o->>'num', 'tenuto', nw->>'num');
  end loop;
  return jsonb_build_object('doppioni_eliminati', v_fatti, 'saltati', v_saltati);
end;
$function$;

-- Chiamata a ogni sincronizzazione, prima degli altri allineamenti.
do $x$
declare d text; old text := $o$  perform maestro_aggiorna_numeri(p_company_id);$o$;
  nw text := $n$  perform maestro_sostituisci_doppioni(p_company_id);
  perform maestro_aggiorna_numeri(p_company_id);$n$;
begin
  select pg_get_functiondef('public.maestro_import'::regproc) into d;
  if position('maestro_sostituisci_doppioni' in d) > 0 then return; end if;
  if position(old in d) = 0 then raise exception 'maestro_import: punto di aggancio non trovato'; end if;
  execute replace(d, old, nw);
end $x$;
