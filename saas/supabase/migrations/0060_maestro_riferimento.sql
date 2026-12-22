-- 0060 — Maestro è il riferimento: documenti eliminati e stato dei pagamenti.
--
-- 1) Eliminazioni (era 0051, rimasta in sospeso): un documento eliminato in
--    Maestro viene eliminato anche nel gestionale, se nulla ne dipende
--    (maestro_documento_vincolato). Prima veniva solo segnalato e il numero
--    restava occupato: es. OC/OF 2026/0299 Tirrenia, rifatti in Maestro come
--    305, bloccavano l'import dei nuovi 299 (Villa del Sole CZ e B. Braun).
--    Il ciclo procede per tabella (ORDINI prima di ORDINICL), quindi un ordine
--    cliente legato solo a un ordine fornitore eliminato nello stesso giro
--    viene eliminato anch'esso.
--
-- 2) Pagato / incassato: lo stato di ogni fattura collegata a Maestro segue
--    Maestro in entrambe le direzioni (prima si aggiungevano solo i pagamenti
--    e mai si toglievano, e si saltavano le fatture con note di credito).
--    - fattura senza note di credito: pagamenti, pagata e data come in Maestro;
--    - fattura con note di credito collegate (es. stornata e "saldata" per
--      compensazione): pagata e data come in Maestro, i pagamenti già
--      registrati restano com'erano.
--    Se l'importo pagato/incassato coincide si tengono i pagamenti del
--    gestionale: hanno la data vera dalla banca, mentre Maestro conosce solo
--    la scadenza della rata saldata.

-- ---- 1) eliminazioni -----------------------------------------------------------
do $x$
declare d text;
  old text := $o$      v_vinc := coalesce(maestro_documento_vincolato(p_company_id, l.doc_tipo, l.doc_id),
                         'eliminazione automatica non ancora attiva');$o$;
  nw text := $n$      v_vinc := maestro_documento_vincolato(p_company_id, l.doc_tipo, l.doc_id);
      if v_vinc is null then
        begin
          execute format('delete from public.%I where company_id = $1 and id = $2', l.doc_tipo) using p_company_id, l.doc_id;
          update maestro_import_log set esito = 'ignorato', doc_id = null, contenuto = null, testata = null,
                 motivo = 'eliminato in Maestro il ' || to_char(now() at time zone 'Europe/Rome', 'DD/MM/YYYY HH24:MI')
                          || ': eliminato anche nel gestionale (' || coalesce(l.doc_num, '') || ')', updated_at = now()
          where company_id = l.company_id and tabella = l.tabella and numreg = l.numreg;
          v_eliminati := v_eliminati + 1;
          continue;
        exception when others then
          v_vinc := sqlerrm;
        end;
      end if;$n$;
begin
  select pg_get_functiondef('public.maestro_aggiorna_modificati'::regproc) into d;
  if position('eliminato anche nel gestionale' in d) > 0 then return; end if;
  if position(old in d) = 0 then raise exception 'maestro_aggiorna_modificati: punto di aggancio non trovato'; end if;
  execute replace(d, old, nw);
end $x$;

-- ---- 2) pagato / incassato come in Maestro ---------------------------------------
create or replace function public.maestro_sync_incassi(p_company_id uuid)
returns integer
language plpgsql
set search_path to 'public'
as $function$
declare r record; v_inc jsonb; v_before jsonb; v_after jsonb; v_n integer := 0; v_tab text; v_tot numeric; v_somma numeric;
  v_k integer; v_credit numeric; v_pag jsonb;
begin
  for r in
    select l.doc_id, l.numreg, m.dati
    from maestro_import_log l
    join maestro_records m on m.company_id = l.company_id and m.tabella = l.tabella and not m.deleted
                          and m.dati->>'NUMREG' = l.numreg::text
    where l.company_id = p_company_id and l.esito in ('importato', 'presente') and l.doc_id is not null
      and l.tabella in ('VENDITE', 'ACQUISTI')
  loop
    -- La tabella è quella dove il documento sta davvero: una nota di credito
    -- di Maestro può essere registrata nel gestionale come fattura negativa.
    v_tab := case when exists (select 1 from fatture_cliente where id = r.doc_id) then 'fatture_cliente'
                  when exists (select 1 from fatture_fornitore where id = r.doc_id) then 'fatture_fornitore' end;
    continue when v_tab is null;
    execute format('select jsonb_build_object(''pagamenti'', pagamenti, ''paid'', paid, ''paid_date'', paid_date, ''data'', data,
                      ''totale'', public.invoice_gross_total(righe))
                    from public.%I where company_id = $1 and id = $2 for update', v_tab)
      into v_before using p_company_id, r.doc_id;
    continue when v_before is null;
    v_inc := maestro_incassi(r.dati, (v_before->>'data')::date);
    v_credit := invoice_credit_total(p_company_id, case v_tab when 'fatture_cliente' then 'customer' else 'supplier' end, r.doc_id);

    if v_credit > 0 then
      -- Note di credito collegate: da Maestro solo lo stato (pagata e data).
      v_pag := coalesce(v_before->'pagamenti', '[]');
    else
      v_pag := v_inc->'pagamenti';
      v_tot := (v_before->>'totale')::numeric;
      if v_tot < 0 then
        -- Fattura negativa (nota di credito): gli importi hanno il suo segno.
        v_pag := coalesce((select jsonb_agg(p || jsonb_build_object('importo', -abs((p->>'importo')::numeric)))
                           from jsonb_array_elements(v_pag) p), '[]');
      end if;
      select sum((p->>'importo')::numeric) into v_somma from jsonb_array_elements(v_pag) p;
      if (v_inc->>'paid')::boolean and jsonb_array_length(v_pag) > 0 and v_somma <> v_tot and abs(v_somma - v_tot) < 1 then
        -- Saldata in Maestro: i centesimi di arrotondamento dell'IVA (calcolata
        -- in modo diverso dai due programmi) vanno sull'ultimo pagamento.
        v_k := jsonb_array_length(v_pag) - 1;
        v_pag := jsonb_set(v_pag, array[v_k::text, 'importo'], to_jsonb(round(((v_pag->v_k->>'importo')::numeric + v_tot - v_somma), 2)));
      end if;
      -- Stesso importo incassato/pagato: si tengono i pagamenti del gestionale,
      -- che hanno la data vera (dalla banca); Maestro conosce solo la
      -- scadenza della rata saldata.
      if abs(coalesce(v_somma, 0) - coalesce((select sum((p->>'importo')::numeric) from jsonb_array_elements(coalesce(v_before->'pagamenti', '[]')) p), 0)) <= 1 then
        v_pag := coalesce(v_before->'pagamenti', '[]');
      end if;
    end if;

    v_after := jsonb_build_object('pagamenti', v_pag, 'paid', (v_inc->>'paid')::boolean,
                                  'paid_date', case when not (v_inc->>'paid')::boolean then null
                                                    when v_pag = coalesce(v_before->'pagamenti', '[]') and coalesce((v_before->>'paid')::boolean, false)
                                                         and v_before->>'paid_date' is not null then v_before->>'paid_date'
                                                    else v_inc->>'paid_date' end);
    continue when v_after->'pagamenti' = coalesce(v_before->'pagamenti', '[]')
              and (v_after->>'paid')::boolean = coalesce((v_before->>'paid')::boolean, false)
              and (v_after->>'paid_date') is not distinct from (v_before->>'paid_date');
    execute format('update public.%I set pagamenti = $3, paid = $4, paid_date = $5 where company_id = $1 and id = $2', v_tab)
      using p_company_id, r.doc_id, v_after->'pagamenti', (v_after->>'paid')::boolean, (v_after->>'paid_date')::date;
    insert into invoice_payment_operations (company_id, request_id, actor_id, invoice_kind, invoice_id, action, payload, before_state, after_state, result, created_at)
    values (p_company_id, gen_random_uuid(), null, case v_tab when 'fatture_cliente' then 'customer' else 'supplier' end,
            r.doc_id, 'maestro_sync', jsonb_build_object('fonte', 'maestro', 'numreg', r.numreg),
            v_before - 'data' - 'totale', v_after, v_after, now());
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$function$;

-- ---- 3) segnalazioni di documenti eliminati in Maestro ----------------------------
-- Un documento rimasto "da verificare" o "in attesa" e poi eliminato in Maestro
-- (es. fattura negativa 390 Romolo, rifatta come nota di credito) non va più
-- segnalato.
create or replace function public.maestro_pulisci_segnalazioni(p_company_id uuid)
returns integer
language sql
set search_path to 'public'
as $function$
  with u as (
    update maestro_import_log l set esito = 'ignorato',
           motivo = 'eliminato in Maestro: segnalazione chiusa il ' || to_char(now() at time zone 'Europe/Rome', 'DD/MM/YYYY'),
           updated_at = now()
    where l.company_id = p_company_id and l.esito in ('conflitto', 'in_attesa') and l.doc_id is null
      and exists (select 1 from maestro_records m where m.company_id = l.company_id and m.tabella = l.tabella
                    and m.deleted and m.dati->>'NUMREG' = l.numreg::text)
      and not exists (select 1 from maestro_records m where m.company_id = l.company_id and m.tabella = l.tabella
                        and not m.deleted and m.dati->>'NUMREG' = l.numreg::text)
    returning 1)
  select count(*)::integer from u;
$function$;

do $x$
declare d text; old text := $o$  perform maestro_sostituisci_doppioni(p_company_id);$o$;
  nw text := $n$  perform maestro_pulisci_segnalazioni(p_company_id);
  perform maestro_sostituisci_doppioni(p_company_id);$n$;
begin
  select pg_get_functiondef('public.maestro_import'::regproc) into d;
  if position('maestro_pulisci_segnalazioni' in d) > 0 then return; end if;
  if position(old in d) = 0 then raise exception 'maestro_import: punto di aggancio non trovato'; end if;
  execute replace(d, old, nw);
end $x$;
