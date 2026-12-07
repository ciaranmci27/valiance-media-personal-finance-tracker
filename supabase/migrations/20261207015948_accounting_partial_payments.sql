-- Partial payments, end to end. A deposit smaller than the client's only open invoice is suggested as part of it (never linked on its own).
-- A payment the invoicing app shows that no deposit explains is flagged as soon as it is a week old, also while the invoice is only
-- part paid, and the owner can book it as paid to them personally. A deposit linked to an invoice whose payment the invoicing app
-- already holds (recorded there by hand) is no longer pushed back as a second payment.
BEGIN;

DROP FUNCTION IF EXISTS accounting.unsettled_invoices();

CREATE OR REPLACE FUNCTION accounting.unsettled_invoices()
 RETURNS TABLE(invoice_id uuid, party_id uuid, paid_date date, outstanding_cents bigint, linked_cents bigint, unexplained_cents bigint, paid_in_full boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Invoices issued since the accrual start whose payments at the source, the latest a week old or more, are more than the books' links
 -- explain: paid in full, or only part paid so far. Unexplained is what the source shows paid beyond what the links cover. A payment
 -- the books took back from the source counts for nothing, even before the next pull refreshes the mirror.
 SELECT o.invoice_id,o.party_id,pd.paid,o.outstanding_cents,i.total_cents-o.outstanding_cents,
  least(pd.cents,i.total_cents)-(i.total_cents-o.outstanding_cents),i.status='paid' AND pd.cents>=i.total_cents
 FROM accounting.open_invoices() o JOIN accounting.invoices i ON i.id=o.invoice_id
 CROSS JOIN LATERAL (SELECT max((pay->>'paid_date')::date) paid,coalesce(sum((pay->>'amount_cents')::bigint),0) cents FROM jsonb_array_elements(i.payments) pay
  WHERE NOT EXISTS(SELECT 1 FROM accounting.invoice_payments q WHERE q.id::text=pay->>'external_id' AND q.removed_at IS NOT NULL)) pd
 WHERE least(pd.cents,i.total_cents)>i.total_cents-o.outstanding_cents AND i.issue_date>=(SELECT s.accrual_start FROM accounting.settings s WHERE s.id=1)
  AND pd.paid<=(now() AT TIME ZONE coalesce((SELECT p.books_timezone FROM public.business_profile p WHERE p.id=1),'America/Phoenix'))::date-7
$function$
;

CREATE OR REPLACE FUNCTION accounting.invoice_candidates(entry uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE dep record; remaining bigint; reason text; picked uuid[]; n integer:=0; auto boolean:=false;
BEGIN
 -- Only a deposit into a bank or cash account can pay an invoice: never a transfer, a discarded draft or a reversed entry.
 SELECT e.id,e.entry_date,e.payee_id,
  (SELECT sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype IN ('bank','cash')) bank_cents,
  (SELECT -sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype NOT IN ('bank','cash','card') AND l.amount_cents<0) credit_cents
 INTO dep FROM accounting.journal_entries e
 WHERE e.id=entry AND e.status<>'discarded' AND e.reverses_entry_id IS NULL AND e.transfer_group_id IS NULL AND e.pair_entry_id IS NULL
  AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=e.id);
 IF dep.id IS NULL OR coalesce(dep.bank_cents,0)<=0 OR coalesce(dep.credit_cents,0)<=0 THEN RETURN NULL; END IF;
 remaining:=dep.credit_cents-coalesce((SELECT sum(p.amount_cents) FROM accounting.live_invoice_payments() p WHERE p.entry_id=entry),0);
 IF remaining<=0 THEN RETURN NULL; END IF;
 IF dep.payee_id IS NOT NULL THEN
  -- The deposit's client has an open invoice for exactly what is left. Two of the same amount suggest the oldest and never link on their own.
  SELECT count(*),(array_agg(o.invoice_id ORDER BY o.issue_date,o.number,o.invoice_id))[1:1],bool_and(o.auto_link) INTO n,picked,auto
  FROM accounting.open_invoices() o WHERE o.party_id=dep.payee_id AND o.outstanding_cents=remaining AND o.issue_date<=dep.entry_date;
  IF n>=1 THEN reason:='exact_client'; auto:=n=1 AND coalesce(auto,false);
  ELSE
   -- Two to six of the client's invoices, the six oldest, that together come to exactly what is left.
   WITH RECURSIVE pool AS (
    SELECT row_number() OVER (ORDER BY o.issue_date,o.number,o.invoice_id)::integer n,o.invoice_id,o.outstanding_cents
    FROM (SELECT * FROM accounting.open_invoices() x WHERE x.party_id=dep.payee_id AND x.issue_date<=dep.entry_date ORDER BY x.issue_date,x.number,x.invoice_id LIMIT 6) o),
   sets(last_n,path,ids,total) AS (
    SELECT p.n,ARRAY[p.n],ARRAY[p.invoice_id],p.outstanding_cents FROM pool p WHERE p.outstanding_cents<remaining
    UNION ALL
    SELECT p.n,s.path||p.n,s.ids||p.invoice_id,s.total+p.outstanding_cents FROM sets s JOIN pool p ON p.n>s.last_n WHERE s.total+p.outstanding_cents<=remaining)
   SELECT count(*) OVER (),s.ids INTO n,picked FROM sets s WHERE s.total=remaining AND cardinality(s.ids)>=2 ORDER BY s.path LIMIT 1;
   IF coalesce(n,0)>=1 THEN reason:='sum_client'; auto:=false; END IF;
  END IF;
  IF reason IS NULL THEN
   -- Less than what is owed on the client's only open invoice: part of it. Suggested for what is left, never linked on its own.
   SELECT count(*),(array_agg(o.invoice_id))[1:1] INTO n,picked FROM accounting.open_invoices() o WHERE o.party_id=dep.payee_id AND o.issue_date<=dep.entry_date;
   IF n=1 AND (SELECT o.outstanding_cents FROM accounting.open_invoices() o WHERE o.invoice_id=picked[1])>remaining THEN reason:='partial_client'; END IF;
   auto:=false;
  END IF;
 ELSE
  -- An unknown payer: only one open invoice anywhere at exactly this amount is worth suggesting.
  SELECT count(*),(array_agg(o.invoice_id))[1:1] INTO n,picked FROM accounting.open_invoices() o WHERE o.outstanding_cents=remaining AND o.issue_date<=dep.entry_date;
  IF n=1 THEN reason:='exact_amount'; END IF;
  auto:=false;
 END IF;
 IF reason IS NULL THEN RETURN NULL; END IF;
 -- Each invoice's amount is what linking it applies: everything owed on it, or for part of an invoice what is left of the deposit.
 RETURN jsonb_build_object('reason',reason,'auto',coalesce(auto,false),'ambiguous',coalesce(n,0)>1,'remaining_cents',remaining::text,
  'invoices',(SELECT coalesce(jsonb_agg(jsonb_build_object('invoice_id',o.invoice_id,'number',o.number,'project_name',o.project_name,'issue_date',o.issue_date,
   'amount_cents',CASE WHEN reason='partial_client' THEN remaining ELSE o.outstanding_cents END::text,'outstanding_cents',o.outstanding_cents::text) ORDER BY o.issue_date,o.number,o.invoice_id),'[]')
   FROM accounting.open_invoices() o WHERE o.invoice_id=ANY(picked)));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.invoice_push_plan(source uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- What the source still has to hear, due now: a payment to record or one to remove, with what the mirror last said about the invoice.
 -- A payment the source already holds under this link's id is recorded, and a source already paid in full needs nothing recorded.
 -- Payments recorded at the source by hand (no link's id) are the same money the deposits are: the source should show the larger of
 -- them and the links, so a link records only what takes the links past them, in link order, and nothing when that is zero. A link's
 -- share depends only on the links made before it (and settlements, which explain hand payments), never on whether they were sent
 -- yet, so a retry asks for the same amount.
 SELECT coalesce(jsonb_agg(jsonb_build_object('link_id',p.id,'action',CASE p.sync_state WHEN 'pending' THEN 'record' ELSE 'remove' END,
   'invoice_external_id',i.external_id,'project_ref',i.project_ref,
   'amount_cents',CASE WHEN p.sync_state='pending' THEN r.record_cents ELSE p.amount_cents END::text,'paid_date',e.entry_date,
   'external_payment_id',p.external_payment_id,'attempts',p.attempts,
   'recorded_payment_id',(SELECT pay->>'id' FROM jsonb_array_elements(i.payments) pay WHERE pay->>'external_id'=p.id::text LIMIT 1),
   -- Payments the books themselves already took back count for nothing, even before the next pull refreshes the mirror.
   'source_outstanding_cents',CASE WHEN p.sync_state='pending' AND r.record_cents=0 THEN 0 ELSE greatest(i.total_cents-coalesce((SELECT sum((pay->>'amount_cents')::bigint) FROM jsonb_array_elements(i.payments) pay
    WHERE NOT EXISTS(SELECT 1 FROM accounting.invoice_payments q WHERE q.id::text=pay->>'external_id' AND q.removed_at IS NOT NULL)),0),0) END::text)
   ORDER BY p.created_at,p.id),'[]')
 FROM accounting.invoice_payments p
 JOIN accounting.invoices i ON i.id=p.invoice_id
 JOIN accounting.journal_entries e ON e.id=p.entry_id
 CROSS JOIN LATERAL (SELECT coalesce(sum((pay->>'amount_cents')::bigint),0) cents FROM jsonb_array_elements(i.payments) pay
  WHERE NOT EXISTS(SELECT 1 FROM accounting.invoice_payments q WHERE q.id::text=pay->>'external_id')) hand
 CROSS JOIN LATERAL (SELECT coalesce(sum(q.amount_cents),0) cents FROM accounting.live_invoice_payments() l JOIN accounting.invoice_payments q ON q.id=l.id
  WHERE l.invoice_id=i.id AND l.id<>p.id AND (q.matched_by='settle' OR (q.created_at,q.id)<(p.created_at,p.id))) before
 CROSS JOIN LATERAL (SELECT greatest(hand.cents,before.cents+p.amount_cents)-greatest(hand.cents,before.cents) record_cents) r
 WHERE i.source_id=source AND p.sync_state IN ('pending','removing') AND (p.next_attempt_at IS NULL OR p.next_attempt_at<=now())
$function$
;

CREATE OR REPLACE FUNCTION accounting.invoice_command(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE t text:=c->>'type'; key uuid:=coalesce((c->>'id')::uuid,gen_random_uuid());
 actor uuid:=CASE WHEN current_setting('role',true)='service_role' AND current_setting('accounting.actor_kind',true)='worker' THEN NULL ELSE accounting.require_owner() END;
 v integer; source accounting.invoice_sources; link accounting.invoice_payments; dep record; x jsonb; n integer:=0;
 base text; accounts jsonb; outstanding bigint; total bigint:=0; capacity bigint; candidate jsonb; linked jsonb:='[]'; from_date date; to_date date; books_today date;
 new_account_map jsonb; new_party_map jsonb;
 inv accounting.invoices; settled accounting.journal_entries; party uuid; paid_on date; book_on date; debit_account uuid; memo_text text; settle_entry uuid; settle_link uuid; allowance bigint; undo_reason text; settle_cents bigint; source_paid bigint;
BEGIN
 -- Connections and links are the owner's: an API key's drafts-only path never reaches them.
 IF current_setting('accounting.actor_kind',true)='api' THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
 IF t='invoice_source.save' THEN
  IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  SELECT * INTO source FROM accounting.invoice_sources WHERE id=key;
  IF (c->>'expected_version')::integer IS DISTINCT FROM coalesce(source.version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF length(btrim(coalesce(c->>'name',source.name,''))) NOT BETWEEN 1 AND 120 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  base:=rtrim(btrim(coalesce(c->>'base_url',source.base_url,'')),'/');
  IF base !~ '^https://[^[:space:]/?#]+(/[^[:space:]?#]*[^[:space:]?#/])?$' OR length(base)>500 THEN RAISE EXCEPTION 'ACCT_INVALID_SOURCE_URL'; END IF;
  IF EXISTS(SELECT 1 FROM accounting.invoice_sources s WHERE s.base_url=base AND s.id<>key) THEN RAISE EXCEPTION 'ACCT_SOURCE_EXISTS'; END IF;
  IF source.id IS NULL AND nullif(c->>'api_key_encrypted','') IS NULL THEN RAISE EXCEPTION 'ACCT_SOURCE_KEY_REQUIRED'; END IF;
  IF c ? 'status' AND coalesce(c->>'status','') NOT IN ('active','paused','disconnected') THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  IF c ? 'auto_link' AND jsonb_typeof(c->'auto_link') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  -- Each line type goes to one revenue account (a reimbursement may reduce an expense instead, and sales tax is owed, so it goes to a
  -- liability), never a suspense or accrual account.
  IF c ? 'account_map' THEN
   IF jsonb_typeof(c->'account_map') IS DISTINCT FROM 'object' OR EXISTS(
    SELECT 1 FROM jsonb_each(c->'account_map') m LEFT JOIN accounting.accounts a ON a.id::text=lower(m.value#>>'{}')
    WHERE m.key NOT IN ('hourly','fixed','recurring','reimbursement','tax') OR jsonb_typeof(m.value) IS DISTINCT FROM 'string' OR a.id IS NULL OR a.is_archived
     OR NOT ((m.key<>'tax' AND a.type='income') OR (m.key='reimbursement' AND a.type='expense') OR (m.key='tax' AND a.type='liability'))
     OR coalesce(a.system_purpose,'') IN ('uncategorized_income','uncategorized_expense','accounts_receivable','unbilled_revenue','deferred_revenue','invoice_adjustments')) THEN RAISE EXCEPTION 'ACCT_INVALID_ACCOUNT_MAP'; END IF;
   SELECT coalesce(jsonb_object_agg(m.key,lower(m.value#>>'{}')),'{}') INTO new_account_map FROM jsonb_each(c->'account_map') m;
  END IF;
  -- A source project belongs to one client contact.
  IF c ? 'party_map' THEN
   IF jsonb_typeof(c->'party_map') IS DISTINCT FROM 'object' OR EXISTS(
    SELECT 1 FROM jsonb_each(c->'party_map') m LEFT JOIN accounting.parties p ON p.id::text=lower(m.value#>>'{}')
    WHERE length(m.key) NOT BETWEEN 1 AND 200 OR jsonb_typeof(m.value) IS DISTINCT FROM 'string' OR p.id IS NULL OR p.is_archived OR NOT ('client'=ANY(p.roles))) THEN RAISE EXCEPTION 'ACCT_INVALID_PARTY_MAP'; END IF;
   SELECT coalesce(jsonb_object_agg(m.key,lower(m.value#>>'{}')),'{}') INTO new_party_map FROM jsonb_each(c->'party_map') m;
  END IF;
  accounts:=accounting.accrual_accounts();
  -- The proposed row is complete before any conflict check, so it carries every kept value forward itself.
  INSERT INTO accounting.invoice_sources(id,name,base_url,api_key_encrypted,key_version,account_map,party_map,auto_link,status)
  VALUES(key,btrim(coalesce(c->>'name',source.name)),base,coalesce(nullif(c->>'api_key_encrypted',''),source.api_key_encrypted),
   CASE WHEN nullif(c->>'api_key_encrypted','') IS NULL THEN coalesce(source.key_version,1) ELSE coalesce((c->>'key_version')::smallint,1) END,
   coalesce(new_account_map,source.account_map,'{}'),coalesce(new_party_map,source.party_map,'{}'),
   CASE WHEN c ? 'auto_link' THEN (c->>'auto_link')::boolean ELSE coalesce(source.auto_link,true) END,
   -- A new key clears an authentication failure; otherwise the worker's status stands unless the owner sets one.
   coalesce(c->>'status',CASE WHEN nullif(c->>'api_key_encrypted','') IS NOT NULL AND source.status='auth_failed' THEN 'active' END,source.status,'active'))
  ON CONFLICT(id) DO UPDATE SET name=excluded.name,base_url=excluded.base_url,api_key_encrypted=excluded.api_key_encrypted,key_version=excluded.key_version,
   account_map=excluded.account_map,party_map=excluded.party_map,auto_link=excluded.auto_link,status=excluded.status,
   last_error=CASE WHEN nullif(c->>'api_key_encrypted','') IS NOT NULL THEN '' ELSE accounting.invoice_sources.last_error END
  RETURNING version INTO v;
  -- The accrual view starts at the beginning of this year unless the owner already chose a month.
  books_today:=(SELECT (now() AT TIME ZONE p.books_timezone)::date FROM public.business_profile p WHERE p.id=1);
  UPDATE accounting.settings SET accrual_start=date_trunc('year',coalesce(books_today,current_date))::date,financial_revision=financial_revision+1 WHERE id=1 AND accrual_start IS NULL;
  RETURN jsonb_build_object('id',key,'version',v,'accounts',accounts);
 ELSIF t='invoice.link' THEN
  IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  IF jsonb_typeof(c->'allocations') IS DISTINCT FROM 'array' OR jsonb_array_length(c->'allocations') NOT BETWEEN 1 AND 20 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  -- The deposit: money into a bank or cash account, not a transfer, still standing. Its credit lines are what it can apply to invoices.
  SELECT e.id,e.entry_date,e.version,
   (SELECT sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype IN ('bank','cash')) bank_cents,
   (SELECT -sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype NOT IN ('bank','cash','card') AND l.amount_cents<0) credit_cents
  INTO dep FROM accounting.journal_entries e
  WHERE e.id=(c->>'entry_id')::uuid AND e.status<>'discarded' AND e.reverses_entry_id IS NULL AND e.transfer_group_id IS NULL AND e.pair_entry_id IS NULL
   AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=e.id);
  IF dep.id IS NULL OR coalesce(dep.bank_cents,0)<=0 OR coalesce(dep.credit_cents,0)<=0 THEN RAISE EXCEPTION 'ACCT_LINK_DEPOSIT_REQUIRED'; END IF;
  IF c ? 'expected_version' AND (c->>'expected_version')::integer IS DISTINCT FROM dep.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  PERFORM accounting.require_open(dep.entry_date);
  capacity:=dep.credit_cents-coalesce((SELECT sum(p.amount_cents) FROM accounting.live_invoice_payments() p WHERE p.entry_id=dep.id),0);
  FOR x IN SELECT value FROM jsonb_array_elements(c->'allocations') LOOP
   n:=n+1;
   IF jsonb_typeof(x) IS DISTINCT FROM 'object' OR coalesce(x->>'invoice_id','') !~ '^[0-9a-fA-F-]{36}$' OR coalesce(x->>'amount_cents','') !~ '^[1-9][0-9]{0,15}$' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
   IF EXISTS(SELECT 1 FROM accounting.invoice_payments p WHERE p.invoice_id=(x->>'invoice_id')::uuid AND p.entry_id=dep.id AND p.removed_at IS NULL) THEN RAISE EXCEPTION 'ACCT_LINK_EXISTS'; END IF;
   SELECT o.outstanding_cents INTO outstanding FROM accounting.open_invoices() o WHERE o.invoice_id=(x->>'invoice_id')::uuid;
   IF outstanding IS NULL THEN RAISE EXCEPTION 'ACCT_LINK_INVOICE_NOT_OPEN'; END IF;
   IF (x->>'amount_cents')::bigint>outstanding THEN RAISE EXCEPTION 'ACCT_LINK_EXCEEDS_INVOICE'; END IF;
   total:=total+(x->>'amount_cents')::bigint;
   IF total>capacity THEN RAISE EXCEPTION 'ACCT_LINK_EXCEEDS_DEPOSIT'; END IF;
   INSERT INTO accounting.invoice_payments(id,invoice_id,entry_id,amount_cents,matched_by,created_by)
   VALUES(md5(key::text||':'||n)::uuid,(x->>'invoice_id')::uuid,dep.id,(x->>'amount_cents')::bigint,'owner',actor);
   linked:=linked||jsonb_build_array(jsonb_build_object('id',md5(key::text||':'||n)::uuid,'invoice_id',x->>'invoice_id','amount_cents',x->>'amount_cents'));
  END LOOP;
  RETURN jsonb_build_object('id',key,'entry_id',dep.id,'links',linked);
 ELSIF t='invoice.unlink' THEN
  IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  SELECT * INTO link FROM accounting.invoice_payments WHERE id=key;
  IF NOT FOUND OR link.removed_at IS NOT NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  -- A settlement's link goes with the entry it made: undoing it reverses both.
  IF link.matched_by='settle' THEN RAISE EXCEPTION 'ACCT_SETTLE_UNDO_REQUIRED'; END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM link.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
  PERFORM accounting.require_open((SELECT e.entry_date FROM accounting.journal_entries e WHERE e.id=link.entry_id));
  -- Nothing reached the source: the link just ends. Otherwise the source is told to remove the payment it recorded.
  UPDATE accounting.invoice_payments SET removed_at=now(),removed_reason=btrim(c->>'reason'),
   sync_state=CASE WHEN external_payment_id IS NULL AND sync_state<>'synced' THEN 'removed' ELSE 'removing' END,attempts=0,next_attempt_at=NULL,last_error=''
  WHERE id=key RETURNING version INTO v;
  RETURN jsonb_build_object('id',key,'version',v);
 ELSIF t='invoice.settle' THEN
  -- Money the source shows paid that no deposit explains: paid to the owner personally (income, drawn straight to owner equity, for
  -- what the source shows paid beyond the links, also on a part paid invoice) or, on an invoice paid in full, a deposit a little short
  -- (linked, the rest written off). The books make one posted entry and link it themselves; the source already shows the payment,
  -- so the link is never pushed.
  IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  IF coalesce(c->>'mode','') NOT IN ('owner','shortfall') OR coalesce(c->>'invoice_id','') !~ '^[0-9a-fA-F-]{36}$' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  SELECT i.* INTO inv FROM accounting.invoices i JOIN accounting.invoice_sources s ON s.id=i.source_id WHERE i.id=(c->>'invoice_id')::uuid AND i.removed_at IS NULL AND s.status<>'disconnected';
  IF inv.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF c ? 'expected_version' AND (c->>'expected_version')::integer IS DISTINCT FROM inv.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  -- What the source shows paid; a payment the books took back from it counts for nothing.
  source_paid:=(SELECT coalesce(sum((pay->>'amount_cents')::bigint),0) FROM jsonb_array_elements(inv.payments) pay
   WHERE NOT EXISTS(SELECT 1 FROM accounting.invoice_payments q WHERE q.id::text=pay->>'external_id' AND q.removed_at IS NOT NULL));
  -- A write-off only finishes an invoice paid in full at the source; anything short of that is corrected there, and the next sync brings it back.
  IF c->>'mode'='shortfall' AND (inv.status<>'paid' OR source_paid<inv.total_cents) THEN RAISE EXCEPTION 'ACCT_SETTLE_NOT_PAID'; END IF;
  party:=(SELECT CASE WHEN s.party_map->>inv.project_ref ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN (s.party_map->>inv.project_ref)::uuid END FROM accounting.invoice_sources s WHERE s.id=inv.source_id);
  -- A short deposit is linked for the room it has left first, exactly as the owner would link it by hand.
  IF c->>'mode'='shortfall' AND c ? 'entry_id' THEN
   SELECT o.outstanding_cents INTO outstanding FROM accounting.open_invoices() o WHERE o.invoice_id=inv.id;
   IF outstanding IS NULL THEN RAISE EXCEPTION 'ACCT_SETTLE_NOTHING_OWED'; END IF;
   capacity:=coalesce((SELECT -sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=(c->>'entry_id')::uuid AND a.subtype NOT IN ('bank','cash','card') AND l.amount_cents<0),0)
    -coalesce((SELECT sum(p.amount_cents) FROM accounting.live_invoice_payments() p WHERE p.entry_id=(c->>'entry_id')::uuid),0);
   IF capacity<=0 THEN RAISE EXCEPTION 'ACCT_LINK_EXCEEDS_DEPOSIT'; END IF;
   linked:=accounting.invoice_command(jsonb_build_object('type','invoice.link','id',md5(key::text||':deposit')::uuid,'entry_id',c->>'entry_id',
    'allocations',jsonb_build_array(jsonb_build_object('invoice_id',inv.id,'amount_cents',least(capacity,outstanding)::text))))->'links';
  END IF;
  SELECT o.outstanding_cents INTO outstanding FROM accounting.open_invoices() o WHERE o.invoice_id=inv.id;
  IF outstanding IS NULL THEN
   IF jsonb_array_length(linked)>0 THEN RETURN jsonb_build_object('id',key,'links',linked); END IF;
   RAISE EXCEPTION 'ACCT_SETTLE_NOTHING_OWED';
  END IF;
  IF c->>'mode'='owner' THEN
   -- Only what the source shows paid beyond the links: a second payment to the owner on a part paid invoice is booked when it arrives.
   settle_cents:=least(source_paid,inv.total_cents)-(inv.total_cents-outstanding);
   IF settle_cents<=0 THEN RAISE EXCEPTION 'ACCT_SETTLE_NOT_PAID'; END IF;
   IF c ? 'account_id' THEN
    SELECT a.id INTO debit_account FROM accounting.accounts a WHERE a.id::text=lower(c->>'account_id') AND a.type='equity' AND a.subtype='owner_equity' AND NOT a.is_archived;
    IF debit_account IS NULL THEN RAISE EXCEPTION 'ACCT_OWNER_ACCOUNT_INVALID'; END IF;
   ELSE
    debit_account:=accounting.owner_draw_account();
    IF debit_account IS NULL THEN RAISE EXCEPTION 'ACCT_OWNER_ACCOUNT_REQUIRED'; END IF;
   END IF;
   paid_on:=(SELECT max((pay->>'paid_date')::date) FROM jsonb_array_elements(inv.payments) pay);
   memo_text:=coalesce(nullif(inv.number,''),'Invoice')||CASE WHEN settle_cents<outstanding THEN ' part paid ('||accounting.usd_text(settle_cents)||') to the owner personally' ELSE ' paid to the owner personally' END;
  ELSE
   IF EXISTS(SELECT 1 FROM accounting.live_invoice_payments() p JOIN accounting.invoice_payments q ON q.id=p.id WHERE p.invoice_id=inv.id AND q.matched_by='settle') THEN RAISE EXCEPTION 'ACCT_SETTLE_EXISTS'; END IF;
   -- A write-off finishes a payment the books hold, never stands in for one, and stays within the smaller of $5 or 1% of the invoice.
   SELECT max(je.entry_date) INTO paid_on FROM accounting.live_invoice_payments() p JOIN accounting.journal_entries je ON je.id=p.entry_id WHERE p.invoice_id=inv.id;
   IF paid_on IS NULL THEN RAISE EXCEPTION 'ACCT_SETTLE_DEPOSIT_REQUIRED'; END IF;
   allowance:=least(500,inv.total_cents/100);
   IF outstanding>allowance THEN RAISE EXCEPTION 'ACCT_SETTLE_OVER_CAP'; END IF;
   debit_account:=accounting.invoice_adjustments_account();
   memo_text:=coalesce(nullif(inv.number,''),'Invoice')||' short paid by '||accounting.usd_text(outstanding)||', written off';
   settle_cents:=outstanding;
  END IF;
  -- Dated when the money moved; a payment in a locked month is booked on the first open day, its real date in the memo.
  book_on:=accounting.first_open_day(paid_on);
  IF book_on<>paid_on THEN memo_text:=memo_text||' on '||to_char(paid_on,'Mon FMDD, YYYY'); END IF;
  settle_entry:=md5(key::text||':entry')::uuid;
  v:=(accounting.ledger_command(jsonb_build_object('type','draft.save','id',settle_entry,'expected_version',0,'entry_date',book_on,'memo',memo_text,
   'origin','internal','kind','income','payee_id',party,
   'lines',jsonb_build_array(jsonb_build_object('account_id',debit_account,'amount_cents',settle_cents::text,'memo',''))||accounting.invoice_revenue_split(inv.id,settle_cents)))->>'version')::integer;
  PERFORM accounting.ledger_command(jsonb_build_object('type','entry.post','id',settle_entry,'expected_version',v));
  settle_link:=md5(key::text||':settle')::uuid;
  INSERT INTO accounting.invoice_payments(id,invoice_id,entry_id,amount_cents,matched_by,sync_state,created_by) VALUES(settle_link,inv.id,settle_entry,settle_cents,'settle','synced',actor);
  RETURN jsonb_build_object('id',key,'entry_id',settle_entry,'link_id',settle_link,'amount_cents',settle_cents::text,'links',linked);
 ELSIF t='invoice.unsettle' THEN
  IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  SELECT * INTO link FROM accounting.invoice_payments WHERE id=key;
  IF NOT FOUND OR link.matched_by<>'settle' OR link.removed_at IS NOT NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM link.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  undo_reason:=coalesce(nullif(btrim(c->>'reason'),''),'Settlement undone');
  SELECT * INTO settled FROM accounting.journal_entries WHERE id=link.entry_id;
  -- The entry the settlement made is reversed, on its own day when that month is open, and every link on it ends with it.
  IF settled.status='posted' AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=settled.id) THEN
   PERFORM accounting.ledger_command(jsonb_build_object('type','entry.reverse','id',settled.id,'expected_version',settled.version,'reversal_date',accounting.first_open_day(settled.entry_date),'reason',undo_reason));
  END IF;
  UPDATE accounting.invoice_payments SET removed_at=now(),removed_reason=undo_reason,sync_state='removed',attempts=0,next_attempt_at=NULL,last_error=''
  WHERE entry_id=settled.id AND removed_at IS NULL;
  SELECT version INTO v FROM accounting.invoice_payments WHERE id=key;
  RETURN jsonb_build_object('id',key,'version',v,'entry_id',settled.id);
 ELSIF t='invoice.retry' THEN
  IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  SELECT * INTO link FROM accounting.invoice_payments WHERE id=key;
  IF NOT FOUND OR link.sync_state<>'failed' THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM link.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  -- A refused push goes back in line from the start: recorded again, removed again, or simply ended when nothing reached the source.
  UPDATE accounting.invoice_payments SET attempts=0,next_attempt_at=NULL,last_error='',
   sync_state=CASE WHEN removed_at IS NULL THEN 'pending' WHEN external_payment_id IS NULL THEN 'removed' ELSE 'removing' END
  WHERE id=key RETURNING version INTO v;
  RETURN jsonb_build_object('id',key,'version',v);
 ELSIF t='invoice.auto_link' THEN
  -- The exact matches a source allows, over deposits never linked before (an ended link is never redone), in open months from the accrual start.
  from_date:=coalesce((c->>'from')::date,(SELECT s.accrual_start FROM accounting.settings s WHERE s.id=1));
  to_date:=coalesce((c->>'to')::date,'2100-12-31'::date);
  IF from_date IS NOT NULL THEN
   FOR dep IN SELECT e.id FROM accounting.journal_entries e
    WHERE e.entry_date BETWEEN from_date AND to_date AND e.status<>'discarded'
     AND NOT EXISTS(SELECT 1 FROM accounting.invoice_payments p WHERE p.entry_id=e.id)
     AND NOT EXISTS(SELECT 1 FROM accounting.periods pr WHERE pr.status='locked' AND pr.month>=date_trunc('month',e.entry_date)::date)
     AND EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype IN ('bank','cash') AND l.amount_cents>0)
    ORDER BY e.entry_date,e.id LOOP
    candidate:=accounting.invoice_candidates(dep.id);
    IF coalesce((candidate->>'auto')::boolean,false) THEN
     n:=n+1;
     INSERT INTO accounting.invoice_payments(id,invoice_id,entry_id,amount_cents,matched_by,created_by)
     VALUES(md5(key::text||':'||n)::uuid,(candidate->'invoices'->0->>'invoice_id')::uuid,dep.id,(candidate->>'remaining_cents')::bigint,'rule',actor);
     linked:=linked||jsonb_build_array(jsonb_build_object('id',md5(key::text||':'||n)::uuid,'entry_id',dep.id,'invoice_id',candidate->'invoices'->0->>'invoice_id','amount_cents',candidate->>'remaining_cents'));
    END IF;
   END LOOP;
  END IF;
  RETURN jsonb_build_object('id',key,'links',linked,'count',jsonb_array_length(linked));
 END IF;
 RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND: %',t;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.receivables(view jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE start_at integer; page_size integer; wanted text; result jsonb;
BEGIN
 PERFORM accounting.require_reader();
 IF jsonb_typeof(view) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER'; END IF;
 start_at:=coalesce((view->>'offset')::integer,0); page_size:=coalesce((view->>'limit')::integer,100); wanted:=coalesce(view->>'status','open');
 IF start_at<0 OR page_size NOT BETWEEN 1 AND 200 OR wanted NOT IN ('open','all') THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER'; END IF;
 -- Every connection (never its key), the projects to map to clients, and invoices with what the books have linked to each.
 WITH linked AS (SELECT p.invoice_id,sum(p.amount_cents)::bigint cents FROM accounting.live_invoice_payments() p GROUP BY p.invoice_id),
 scoped AS (
  SELECT i.*,s.party_map->>i.project_ref party_text,coalesce(l.cents,0) linked_cents,
   (SELECT coalesce(sum((pay->>'amount_cents')::bigint),0) FROM jsonb_array_elements(i.payments) pay) source_paid_cents
  FROM accounting.invoices i JOIN accounting.invoice_sources s ON s.id=i.source_id LEFT JOIN linked l ON l.invoice_id=i.id
  WHERE (view->>'source_id' IS NULL OR i.source_id=(view->>'source_id')::uuid)
   AND (view->>'party_id' IS NULL OR s.party_map->>i.project_ref=lower(view->>'party_id'))
   AND (wanted='all' OR (i.removed_at IS NULL AND i.status IN ('issued','paid') AND i.total_cents>coalesce(l.cents,0)))),
 paged AS (SELECT * FROM scoped ORDER BY issue_date DESC,number DESC,id LIMIT page_size OFFSET start_at)
 SELECT jsonb_build_object(
  'revision',(SELECT financial_revision::text FROM accounting.settings WHERE id=1),
  'accrual_start',(SELECT accrual_start FROM accounting.settings WHERE id=1),
  'accounts',(SELECT coalesce(jsonb_object_agg(a.system_purpose,a.id),'{}') FROM accounting.accounts a WHERE a.system_purpose IN ('accounts_receivable','unbilled_revenue','deferred_revenue')),
  'sources',(SELECT coalesce(jsonb_agg(to_jsonb(s)-ARRAY['api_key_encrypted','key_version','lease_run_id','lease_until']||jsonb_build_object(
    'invoice_count',(SELECT count(*) FROM accounting.invoices i WHERE i.source_id=s.id AND i.removed_at IS NULL),
    'pending_pushes',(SELECT count(*) FROM accounting.invoice_payments p JOIN accounting.invoices i ON i.id=p.invoice_id WHERE i.source_id=s.id AND p.sync_state IN ('pending','removing')),
    'failed_pushes',(SELECT count(*) FROM accounting.invoice_payments p JOIN accounting.invoices i ON i.id=p.invoice_id WHERE i.source_id=s.id AND p.sync_state='failed'),
    'projects',(SELECT coalesce(jsonb_agg(jsonb_build_object('project_ref',pr.project_ref,'project_name',pr.project_name,'customer_name',pr.customer_name,'party_id',s.party_map->>pr.project_ref) ORDER BY pr.project_name,pr.project_ref),'[]')
     FROM (SELECT i.project_ref,max(i.project_name) project_name,max(i.customer_name) customer_name FROM accounting.invoices i WHERE i.source_id=s.id GROUP BY i.project_ref) pr)) ORDER BY s.created_at,s.id),'[]') FROM accounting.invoice_sources s),
  'total',(SELECT count(*) FROM scoped),
  -- On request: invoices paid at the source that no deposit explains, each with the near deposit it may be, and where a personal payment goes.
  'owner_account',CASE WHEN view->>'unsettled'='true' THEN (SELECT jsonb_build_object('id',a.id,'name',a.name) FROM accounting.accounts a WHERE a.id=accounting.owner_draw_account()) END,
  'owner_accounts',CASE WHEN view->>'unsettled'='true' THEN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.id,'name',a.name) ORDER BY a.name,a.id),'[]') FROM accounting.accounts a
   WHERE a.type='equity' AND a.subtype='owner_equity' AND NOT a.is_archived) END,
  'unsettled',CASE WHEN view->>'unsettled'='true' THEN (SELECT coalesce(jsonb_agg(jsonb_build_object('invoice_id',u.invoice_id,'version',i.version,'source_id',i.source_id,'external_id',i.external_id,
    'number',i.number,'project_ref',i.project_ref,'project_name',i.project_name,'customer_name',i.customer_name,'party_id',u.party_id,'party_name',(SELECT p.name FROM accounting.parties p WHERE p.id=u.party_id),
    'issue_date',i.issue_date,'paid_date',u.paid_date,'total_cents',i.total_cents::text,'linked_cents',u.linked_cents::text,'outstanding_cents',u.outstanding_cents::text,
    'unexplained_cents',u.unexplained_cents::text,'paid_in_full',u.paid_in_full,
    'deposit',CASE WHEN m.entry_id IS NOT NULL THEN jsonb_build_object('entry_id',m.entry_id,'entry_date',m.entry_date,'version',m.version,'amount_cents',m.capacity::text) END,
    -- A write-off only finishes an invoice paid in full; a part paid one just links its deposit.
    'writeoff_cents',CASE WHEN NOT u.paid_in_full THEN NULL WHEN m.entry_id IS NOT NULL THEN (u.outstanding_cents-m.capacity)::text WHEN u.linked_cents>0 AND u.outstanding_cents<=least(500,i.total_cents/100) THEN u.outstanding_cents::text END)
    ORDER BY u.paid_date,i.number,i.id),'[]')
   FROM accounting.unsettled_invoices() u JOIN accounting.invoices i ON i.id=u.invoice_id
   LEFT JOIN LATERAL (
    -- The client's deposit nearest the paid date, within two weeks, with room left that covers the unexplained payment to within the write-off allowance.
    SELECT d.id entry_id,d.entry_date,d.version,d.capacity FROM (
     SELECT je.id,je.entry_date,je.version,
      coalesce((SELECT -sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=je.id AND a.subtype NOT IN ('bank','cash','card') AND l.amount_cents<0),0)
      -coalesce((SELECT sum(p.amount_cents) FROM accounting.live_invoice_payments() p WHERE p.entry_id=je.id),0) capacity
     FROM accounting.journal_entries je
     WHERE je.payee_id=u.party_id AND je.entry_date BETWEEN u.paid_date-14 AND u.paid_date+14 AND je.status<>'discarded' AND je.reverses_entry_id IS NULL
      AND je.transfer_group_id IS NULL AND je.pair_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=je.id)
      AND EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=je.id AND a.subtype IN ('bank','cash') AND l.amount_cents>0)
      AND NOT EXISTS(SELECT 1 FROM accounting.periods pr WHERE pr.status='locked' AND pr.month>=date_trunc('month',je.entry_date)::date)) d
    WHERE d.capacity>0 AND d.capacity<=u.unexplained_cents AND u.unexplained_cents-d.capacity<=least(500,i.total_cents/100)
    ORDER BY abs(d.entry_date-u.paid_date),d.id LIMIT 1) m ON true) END,
  -- On request: deposits since the accrual start that were never linked and look like invoice payments, for the owner's review.
  'matches',CASE WHEN view->>'matches'='true' THEN (SELECT coalesce(jsonb_agg(m.row ORDER BY m.entry_date DESC,m.id),'[]') FROM (
   SELECT e.id,e.entry_date,jsonb_build_object('entry_id',e.id,'version',e.version,'entry_date',e.entry_date,'memo',e.memo,'payee_name',(SELECT p.name FROM accounting.parties p WHERE p.id=e.payee_id),
    'amount_cents',(SELECT sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype IN ('bank','cash'))::text,
    'suggestion',accounting.invoice_candidates(e.id)) row
   FROM accounting.journal_entries e
   WHERE e.entry_date>=(SELECT st.accrual_start FROM accounting.settings st WHERE st.id=1) AND e.status<>'discarded'
    AND NOT EXISTS(SELECT 1 FROM accounting.invoice_payments ip WHERE ip.entry_id=e.id)
    AND NOT EXISTS(SELECT 1 FROM accounting.periods pr WHERE pr.status='locked' AND pr.month>=date_trunc('month',e.entry_date)::date)
    AND EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype IN ('bank','cash') AND l.amount_cents>0)
    AND accounting.invoice_candidates(e.id) IS NOT NULL
   ORDER BY e.entry_date DESC,e.id LIMIT 200) m) END,
  'invoices',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'version',r.version,'source_id',r.source_id,'external_id',r.external_id,'number',r.number,
    'project_ref',r.project_ref,'project_name',r.project_name,'customer_name',r.customer_name,'party_id',r.party_text,'party_name',(SELECT p.name FROM accounting.parties p WHERE p.id::text=r.party_text),
    'issue_date',r.issue_date,'due_date',r.due_date,'status',r.status,'removed_at',r.removed_at,'lines',r.lines,
    'total_cents',r.total_cents::text,'linked_cents',r.linked_cents::text,'outstanding_cents',greatest(r.total_cents-r.linked_cents,0)::text,'source_paid_cents',r.source_paid_cents::text,
    'links',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id,'version',p.version,'entry_id',p.entry_id,'entry_date',e.entry_date,'amount_cents',p.amount_cents::text,'matched_by',p.matched_by,
      'sync_state',p.sync_state,'last_error',p.last_error,'live',accounting.invoice_payment_live(p.id)) ORDER BY e.entry_date,p.id),'[]')
     FROM accounting.invoice_payments p JOIN accounting.journal_entries e ON e.id=p.entry_id WHERE p.invoice_id=r.id AND p.removed_at IS NULL)) ORDER BY r.issue_date DESC,r.number DESC,r.id),'[]') FROM paged r)) INTO result;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.attention(params jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE zone text; today date; recon jsonb; info boolean; result jsonb;
BEGIN
 PERFORM accounting.require_reader();
 IF jsonb_typeof(params) IS DISTINCT FROM 'object' OR coalesce(params->>'include_info','true') NOT IN ('true','false') THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER'; END IF;
 info:=coalesce((params->>'include_info')::boolean,true);
 zone:=coalesce((SELECT books_timezone FROM public.business_profile WHERE id=1),'America/Phoenix');
 today:=(now() AT TIME ZONE zone)::date;
 recon:=accounting.reconciliation_status('{}'::jsonb);
 -- Each item's id is a hash of its kind and its subject, so the same issue keeps its id from one check to the next.
 -- Alerts are what justifies telling the owner now; info items are the standing backlog.
 WITH accounts AS (SELECT value AS r FROM jsonb_array_elements(recon->'accounts')),
 live AS (
  -- What the register lists: not discarded and not part of a reversed pair, with its one bank, card or cash line.
  SELECT e.id,e.entry_date,e.status,e.review_pending,e.memo,e.source_description,e.descriptor_key,e.transfer_group_id,e.created_at,m.bank_count,m.bank_amount,m.bank_account,m.debits,m.uncategorized,m.unbalanced
  FROM accounting.journal_entries e CROSS JOIN LATERAL (
   SELECT count(*) FILTER(WHERE a.subtype IN ('bank','card','cash')) AS bank_count,
    sum(l.amount_cents) FILTER(WHERE a.subtype IN ('bank','card','cash')) AS bank_amount,
    (min(l.account_id::text) FILTER(WHERE a.subtype IN ('bank','card','cash')))::uuid AS bank_account,
    coalesce(sum(l.amount_cents) FILTER(WHERE l.amount_cents>0),0) AS debits,
    coalesce(bool_or(a.subtype='uncategorized' OR coalesce(a.system_purpose,'') IN ('uncategorized_income','uncategorized_expense')),false) AS uncategorized,
    count(*)<2 OR coalesce(sum(l.amount_cents),0)<>0 AS unbalanced
   FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id) m
  WHERE e.status<>'discarded' AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)
 ), waiting AS (
  SELECT w.*,CASE WHEN w.bank_count=1 THEN abs(w.bank_amount) ELSE w.debits END AS magnitude FROM live w WHERE w.status='draft' OR (w.status='posted' AND w.review_pending)
 ), items AS (
  -- The books and the bank disagree: an alert once it has lasted a day, info before that (often a sync in flight).
  SELECT 'recon_gap' AS kind,CASE WHEN (x.r->>'off_since')::timestamptz<now()-interval '24 hours' THEN 'alert' ELSE 'info' END AS severity,
   (x.r->'account'->>'id')||':'||coalesce(extract(epoch FROM (x.r->>'off_since')::timestamptz)::text,'') AS subject,
   (x.r->'account'->>'name')||' does not match the bank' AS title,
   'The bank reports '||accounting.usd_text((x.r->>'bank_cents')::numeric)||' and the books show '||accounting.usd_text((x.r->>'bank_cents')::numeric+(x.r->>'gap_cents')::numeric)
    ||' for the same day, a difference of '||accounting.usd_text(abs((x.r->>'gap_cents')::numeric))||'. A transaction the feed missed, or one recorded twice, can cause this.' AS detail,
   x.r->'off_since' AS since,(x.r->>'gap_cents')::numeric AS amount,'/accounting?view=accounts' AS link
  FROM accounts x WHERE x.r->>'gap_cents' IS NOT NULL AND (x.r->>'gap_cents')::numeric<>0
  UNION ALL
  -- A bank feed that is disconnected or has not synced for a day: new bank activity is not reaching the books.
  SELECT 'feed_down','alert',c.id::text||':'||coalesce(extract(epoch FROM c.last_success_at)::text,'never'),
   c.name||CASE WHEN c.status<>'active' THEN ' bank feed needs reconnecting' ELSE ' bank feed has not synced for over a day' END,
   'Last successful sync: '||coalesce(to_char(c.last_success_at AT TIME ZONE zone,'Mon FMDD, YYYY HH24:MI'),'never')
    ||CASE WHEN c.last_error<>'' THEN '. Last error: '||left(c.last_error,200) ELSE '' END||'. New bank transactions do not reach the books until it syncs.',
   to_jsonb(coalesce(c.last_success_at,c.created_at)),NULL::numeric,'/accounting?view=manage&section=feeds'
  FROM accounting.bank_connections c
  WHERE EXISTS(SELECT 1 FROM accounting.bank_accounts b WHERE b.connection_id=c.id AND NOT b.is_closed)
   AND (c.status<>'active' OR coalesce(c.last_success_at,c.created_at)<now()-interval '24 hours')
  UNION ALL
  -- An invoice source whose key was refused, or that is connected but has not synced for a day: paid invoices stop reaching the books.
  -- A source the owner paused or disconnected never alerts.
  SELECT 'invoice_sync_down','alert',s.id::text||':'||coalesce(extract(epoch FROM s.last_synced_at)::text,'never'),
   s.name||CASE WHEN s.status='auth_failed' THEN ' refused the invoice sync key' ELSE ' invoices have not synced for over a day' END,
   'Last successful sync: '||coalesce(to_char(s.last_synced_at AT TIME ZONE zone,'Mon FMDD, YYYY HH24:MI'),'never')
    ||CASE WHEN s.last_error<>'' THEN '. Last error: '||left(s.last_error,200) ELSE '' END
    ||CASE WHEN s.status='auth_failed' THEN '. Paste a new key on the invoice sources screen.' ELSE '. New and paid invoices do not reach the books until it syncs.' END,
   to_jsonb(coalesce(s.last_synced_at,s.created_at)),NULL::numeric,'/accounting?view=manage&section=invoices'
  FROM accounting.invoice_sources s
  WHERE s.status='auth_failed' OR (s.status='active' AND coalesce(s.last_synced_at,s.created_at)<now()-interval '24 hours')
  UNION ALL
  -- A payment push the invoicing app refused. A new link leaves the invoice unpaid there; an unlinked
  -- one leaves the payment recorded there while the books no longer have it. Either waits for a retry.
  SELECT 'payment_push_failed','alert',p.id::text,
   'Payment for '||coalesce(nullif(i.number,''),'an invoice')
    ||CASE WHEN p.removed_at IS NULL THEN ' did not reach ' ELSE ' could not be removed from ' END||s.name,
   accounting.usd_text(p.amount_cents)
    ||CASE WHEN p.removed_at IS NULL THEN ' linked on '||to_char(e.entry_date,'Mon FMDD, YYYY')||' was refused'
      ELSE ' unlinked in the books is still recorded there' END
    ||CASE WHEN p.last_error<>'' THEN ': '||left(p.last_error,200) ELSE '' END||'. Retry it on the invoice sources screen.',
   to_jsonb(p.updated_at),p.amount_cents::numeric,'/accounting?view=manage&section=invoices'
  FROM accounting.invoice_payments p JOIN accounting.invoices i ON i.id=p.invoice_id JOIN accounting.invoice_sources s ON s.id=i.source_id
   JOIN accounting.journal_entries e ON e.id=p.entry_id
  WHERE p.sync_state='failed'
  UNION ALL
  -- One large transaction still waiting for review after two days.
  (SELECT 'large_unreviewed','alert',w.id::text,
   'Unreviewed '||accounting.usd_text(w.magnitude)||CASE WHEN w.uncategorized THEN ' uncategorized' ELSE '' END||' transaction',
   left(coalesce(nullif(w.source_description,''),w.memo),80)||', dated '||to_char(w.entry_date,'Mon FMDD, YYYY')||', waiting for review since '||to_char(w.created_at AT TIME ZONE zone,'Mon FMDD')||'.',
   to_jsonb(w.created_at),CASE WHEN w.bank_count=1 THEN w.bank_amount ELSE w.magnitude END,'/accounting?view=journal&entry='||w.id::text
  FROM waiting w WHERE w.magnitude>100000 AND w.created_at<now()-interval '2 days' ORDER BY w.magnitude DESC,w.id LIMIT 25)
  UNION ALL
  -- Two reviewed movements on the same account with the same amount and bank description, three days apart or less.
  (SELECT 'possible_duplicate','alert',x.id::text||':'||y.id::text,
   'Possible duplicate '||accounting.usd_text(abs(x.bank_amount))||' on '||a.name,
   'Two reviewed transactions with the same bank description ('||left(x.descriptor_key,60)||') and amount, dated '||to_char(x.entry_date,'Mon FMDD')||' and '||to_char(y.entry_date,'Mon FMDD, YYYY')||'.',
   to_jsonb(y.entry_date),x.bank_amount,'/accounting?view=journal&entry='||y.id::text
  FROM live x JOIN live y ON y.bank_account=x.bank_account AND y.bank_amount=x.bank_amount AND y.descriptor_key=x.descriptor_key AND y.id<>x.id
   AND (y.entry_date>x.entry_date OR (y.entry_date=x.entry_date AND y.id>x.id)) AND y.entry_date-x.entry_date<=3
   JOIN accounting.accounts a ON a.id=x.bank_account
  WHERE x.status='posted' AND y.status='posted' AND x.bank_count=1 AND y.bank_count=1 AND x.descriptor_key IS NOT NULL
   AND x.transfer_group_id IS NULL AND y.transfer_group_id IS NULL AND y.entry_date>=today-60
  ORDER BY y.entry_date DESC,x.id LIMIT 25)
  UNION ALL
  -- Drafts whose lines do not add up to zero: they stay out of every report until fixed.
  SELECT 'unbalanced_drafts','alert',string_agg(u.id::text,',' ORDER BY u.id),
   count(*)||CASE WHEN count(*)=1 THEN ' draft does not balance' ELSE ' drafts do not balance' END,
   'Their lines do not add up to zero, so they are left out of every report until fixed.',
   to_jsonb(min(u.created_at)),NULL::numeric,'/accounting?view=journal'
  FROM live u WHERE u.status='draft' AND u.unbalanced HAVING count(*)>0
  UNION ALL
  -- A closed month with bank activity the books never took in.
  SELECT 'closed_month_unmatched','alert',p.month::text,
   to_char(p.month,'FMMonth YYYY')||' is closed but has bank transactions not in the books',
   count(*)||' bank transaction(s), '||accounting.usd_text(sum(t.amount_cents))||' in total, arrived after the month was closed.',
   to_jsonb(p.month),sum(t.amount_cents)::numeric,'/accounting?view=close'
  FROM accounting.periods p JOIN accounting.bank_transactions t ON t.state='posted' AND t.review='unmatched' AND date_trunc('month',t.posted_date)::date=p.month
  WHERE p.status='locked' GROUP BY p.month
  UNION ALL
  SELECT 'review_backlog','info','all',
   count(*)||CASE WHEN count(*)=1 THEN ' transaction is' ELSE ' transactions are' END||' waiting for review',
   accounting.usd_text(sum(w.magnitude))||' in total; the oldest is dated '||to_char(min(w.entry_date),'Mon FMDD, YYYY')||'.',
   to_jsonb(min(w.entry_date)),sum(w.magnitude),'/accounting?view=journal'
  FROM waiting w HAVING count(*)>0
  UNION ALL
  SELECT 'suggested_contacts','info','all',
   count(*)||CASE WHEN count(*)=1 THEN ' suggested contact is' ELSE ' suggested contacts are' END||' waiting for approval',
   'Agents suggested them; the owner approves or merges them on the Contacts screen.',
   to_jsonb(min(p.created_at)),NULL::numeric,'/accounting?view=manage&section=payees'
  FROM accounting.parties p WHERE p.review_status='suggested' AND NOT p.is_archived HAVING count(*)>0
  UNION ALL
  SELECT 'suggested_rules','info','all',
   count(*)||CASE WHEN count(*)=1 THEN ' suggested rule is' ELSE ' suggested rules are' END||' waiting for approval',
   'Agents suggested them; the owner reviews and switches them on, or dismisses them, on the Rules screen.',
   to_jsonb(min(r.created_at)),NULL::numeric,'/accounting?view=manage&section=rules'
  FROM accounting.rules r WHERE r.review_status='suggested' HAVING count(*)>0
  UNION ALL
  -- Payments the invoicing app shows that no deposit explains, on invoices paid in full or part paid: paid to the owner personally, short paid, or a deposit not linked yet.
  SELECT 'invoice_paid_unexplained','info','all',
   count(*)||CASE WHEN count(*)=1 THEN ' invoice has' ELSE ' invoices have' END||' a payment with no deposit in the books',
   accounting.usd_text(sum(u.unexplained_cents))||' the invoicing app shows paid is not explained yet. The Overview offers to link the deposit or record it as paid to the owner personally.',
   to_jsonb(min(u.paid_date)),sum(u.unexplained_cents)::numeric,'/accounting'
  FROM accounting.unsettled_invoices() u HAVING count(*)>0
  UNION ALL
  SELECT 'uncategorized','info','all',
   count(DISTINCT u.id)||CASE WHEN count(DISTINCT u.id)=1 THEN ' transaction is' ELSE ' transactions are' END||' still uncategorized',
   accounting.usd_text(-coalesce(sum(l.amount_cents) FILTER(WHERE a.type='income'),0))||' money in and '||accounting.usd_text(coalesce(sum(l.amount_cents) FILTER(WHERE a.type<>'income'),0))||' money out are parked in Uncategorized.',
   to_jsonb(min(u.entry_date)),-coalesce(sum(l.amount_cents) FILTER(WHERE a.type='income'),0)+coalesce(sum(l.amount_cents) FILTER(WHERE a.type<>'income'),0),'/accounting?view=journal'
  FROM live u JOIN accounting.journal_lines l ON l.entry_id=u.id JOIN accounting.accounts a ON a.id=l.account_id
  WHERE u.uncategorized AND (a.subtype='uncategorized' OR coalesce(a.system_purpose,'') IN ('uncategorized_income','uncategorized_expense')) HAVING count(*)>0
 )
 SELECT jsonb_build_object('as_of',today,'checked_at',now(),'revision',(SELECT financial_revision::text FROM accounting.settings WHERE id=1),
  'alert',coalesce(bool_or(i.severity='alert'),false),
  'counts',jsonb_build_object('alert',count(*) FILTER(WHERE i.severity='alert'),'info',count(*) FILTER(WHERE i.severity='info')),
  'items',coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id',left(md5(i.kind||':'||i.subject),16),'severity',i.severity,'kind',i.kind,'title',i.title,'detail',i.detail,
   'since',i.since,'amount_cents',i.amount::text,'link',i.link)) ORDER BY i.severity='info',i.kind,i.since::text,i.subject) FILTER(WHERE info OR i.severity='alert'),'[]'::jsonb)) INTO result FROM items i;
 RETURN result;
END $function$
;

REVOKE ALL ON FUNCTION accounting.unsettled_invoices() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.unsettled_invoices() TO "postgres";

COMMIT;
