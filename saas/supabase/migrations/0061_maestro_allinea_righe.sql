-- 0061 — Righe dei documenti uguali a Maestro.
-- I documenti che il gestionale aveva già (dal vecchio programma o creati a
-- mano) venivano abbinati a Maestro come "presente" senza toccarne le righe,
-- e maestro_aggiorna_modificati interviene solo quando cambia Maestro. Così
-- restavano differenze permanenti: quantità in confezioni invece che in pezzi
-- (OC 190: PL579T 5 contro 60), righe omaggio mancanti (OF 150), codici vuoti
-- (DDT 10), prezzi diversi.
-- Ora, a ogni sincronizzazione, le righe di preventivi, ordini clienti,
-- ordini fornitori e DDT collegati a Maestro diventano quelle di Maestro.
-- Dal gestionale si conservano, riga per riga sullo stesso codice:
--  - quantità evasa (qtyEv) e fatturata (qtyFatt): se la riga era tutta
--    evasa/fatturata resta tutta, altrimenti la parte già fatta (mai oltre la
--    nuova quantità); maestro_sync_evasione la completa poi con gli EVASI di
--    Maestro;
--  - lotto e scadenza, se Maestro non li ha.
-- Un documento "annullato" nel gestionale non si tocca.
create or replace function public.maestro_allinea_righe(p_company_id uuid)
returns jsonb
language plpgsql
set search_path to 'public'
as $function$
declare l record; v_tab text; v_lines text; v_m jsonb; v_g jsonb; v_new jsonb; v_r jsonb; v_cod text;
  v_oq numeric; v_oev numeric; v_ofa numeric; v_q numeric; v_lot jsonb; v_n integer := 0; v_err jsonb := '[]'::jsonb; v_doc jsonb;
  v_rest jsonb; v_e numeric; v_f numeric;
begin
  for l in
    select * from maestro_import_log
    where company_id = p_company_id and esito in ('importato', 'presente') and doc_id is not null
      and tabella in ('PREVENTI', 'ORDINICL', 'ORDINI', 'BOLLE')
      and doc_tipo in ('preventivi', 'ordini_cliente', 'ordini_fornitore', 'ddt')
  loop
    v_tab := l.doc_tipo;
    v_lines := case l.tabella when 'PREVENTI' then 'ARCART_P' when 'ORDINICL' then 'ARCART_L' when 'ORDINI' then 'ARCART_O' else 'ARCART_B' end;
    continue when not exists (select 1 from maestro_records m where m.company_id = p_company_id and m.tabella = l.tabella
                                and not m.deleted and m.dati->>'NUMREG' = l.numreg::text);
    v_m := maestro_righe(p_company_id, v_lines, l.numreg);
    continue when jsonb_array_length(v_m) = 0;
    execute format('select to_jsonb(t) from public.%I t where company_id = $1 and id = $2', v_tab) into v_doc using p_company_id, l.doc_id;
    continue when v_doc is null or v_doc#>>'{extra,annullato}' = 'true';
    v_g := case when jsonb_typeof(v_doc->'righe') = 'array' then v_doc->'righe' else '[]'::jsonb end;
    continue when maestro_contenuto(v_m) = maestro_contenuto(v_g);

    v_new := '[]'::jsonb; v_rest := '{}'::jsonb;
    for v_r in select r from jsonb_array_elements(v_m) r loop
      v_cod := coalesce(maestro_norm(v_r->>'cod'), '');
      v_q := coalesce(maestro_numero(v_r->>'qty'), 0);
      select sum(coalesce(maestro_numero(g->>'qty'), 0)), sum(coalesce(maestro_numero(g->>'qtyEv'), 0)), sum(coalesce(maestro_numero(g->>'qtyFatt'), 0))
        into v_oq, v_oev, v_ofa
      from jsonb_array_elements(v_g) g where coalesce(maestro_norm(g->>'cod'), '') = v_cod;
      if v_tab in ('ordini_cliente', 'ordini_fornitore') and v_q > 0 then
        -- Tutto evaso/fatturato: resta tutto. Altrimenti si distribuisce la
        -- parte già fatta sulle righe con lo stesso codice, senza duplicarla.
        v_e := case when coalesce(v_oq, 0) > 0 and coalesce(v_oev, 0) >= v_oq then v_q
                    else least(v_q, coalesce((v_rest->>('e' || v_cod))::numeric, coalesce(v_oev, 0))) end;
        v_f := case when coalesce(v_oq, 0) > 0 and coalesce(v_ofa, 0) >= v_oq then v_q
                    else least(v_q, coalesce((v_rest->>('f' || v_cod))::numeric, coalesce(v_ofa, 0))) end;
        v_rest := v_rest || jsonb_build_object('e' || v_cod, coalesce((v_rest->>('e' || v_cod))::numeric, coalesce(v_oev, 0)) - v_e,
                                               'f' || v_cod, coalesce((v_rest->>('f' || v_cod))::numeric, coalesce(v_ofa, 0)) - v_f);
        v_r := v_r || jsonb_build_object('qtyEv', v_e);
        if v_tab = 'ordini_fornitore' then v_r := v_r || jsonb_build_object('qtyFatt', v_f); end if;
      end if;
      if coalesce(v_r->>'lotto', '') = '' then
        select jsonb_build_object('lotto', g->>'lotto', 'scad', coalesce(g->>'scad', '')) into v_lot
        from jsonb_array_elements(v_g) g where coalesce(maestro_norm(g->>'cod'), '') = v_cod and coalesce(g->>'lotto', '') <> '' limit 1;
        if v_lot is not null then v_r := v_r || v_lot; end if;
        v_lot := null;
      end if;
      v_new := v_new || jsonb_build_array(v_r);
    end loop;

    begin
      execute format('update public.%I set righe = $3 where company_id = $1 and id = $2', v_tab) using p_company_id, l.doc_id, v_new;
      update maestro_import_log set contenuto = maestro_contenuto(v_m),
             motivo = 'righe allineate a Maestro il ' || to_char(now() at time zone 'Europe/Rome', 'DD/MM/YYYY HH24:MI'), updated_at = now()
        where company_id = l.company_id and tabella = l.tabella and numreg = l.numreg;
      v_n := v_n + 1;
    exception when others then
      v_err := v_err || jsonb_build_object('doc', l.doc_num, 'errore', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('allineati', v_n, 'errori', v_err);
end;
$function$;

-- A ogni sincronizzazione, prima di riportare le quantità evase da Maestro.
do $x$
declare d text; old text := $o$  v_evasioni := maestro_sync_evasione(p_company_id);$o$;
  nw text := $n$  perform maestro_allinea_righe(p_company_id);
  v_evasioni := maestro_sync_evasione(p_company_id);$n$;
begin
  select pg_get_functiondef('public.maestro_import'::regproc) into d;
  if position('maestro_allinea_righe' in d) > 0 then return; end if;
  if position(old in d) = 0 then raise exception 'maestro_import: punto di aggancio non trovato'; end if;
  execute replace(d, old, nw);
end $x$;
