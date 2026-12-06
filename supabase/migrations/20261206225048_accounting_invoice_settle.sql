-- Paid invoices explain themselves. An invoice the invoicing app shows paid in full that no deposit explains (the client paid the
-- owner personally, or paid a few cents short) is settled by one command: the books make one posted entry, income by the invoice's
-- line types against owner equity or against a new Invoice adjustments contra account for a short payment, and link it themselves.
-- Settle links are never pushed (the source already shows the invoice paid), and one Undo reverses the entry and ends its link.
-- A settle entry is refused an edit (entry.correct): Undo it instead.
-- The Overview lists these invoices (receivables view unsettled) and Alex's daily digest names them once.
BEGIN;

ALTER TABLE accounting.invoice_payments DROP CONSTRAINT invoice_payments_matched_by_check;
ALTER TABLE accounting.invoice_payments ADD CONSTRAINT invoice_payments_matched_by_check CHECK ((matched_by = ANY (ARRAY['rule'::text, 'owner'::text, 'settle'::text])));

CREATE OR REPLACE FUNCTION accounting.first_open_day(d date)
 RETURNS date
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- The day itself when its month and every later one are open, else the first day after the last locked month.
 SELECT greatest(d,coalesce((SELECT (max(p.month)+interval '1 month')::date FROM accounting.periods p WHERE p.status='locked'),d))
$function$
;

CREATE OR REPLACE FUNCTION accounting.owner_draw_account()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Where money the owner took personally lands: the distributions role, else the books' only owner equity account that is not contributions.
 SELECT coalesce((SELECT a.id FROM accounting.accounts a WHERE a.system_purpose='distributions' AND NOT a.is_archived),
  (SELECT min(a.id::text)::uuid FROM accounting.accounts a WHERE a.type='equity' AND a.subtype='owner_equity' AND NOT a.is_archived AND coalesce(a.system_purpose,'')<>'contributions' HAVING count(*)=1))
$function$
;

CREATE OR REPLACE FUNCTION accounting.invoice_adjustments_account()
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE found_id uuid;
BEGIN
 -- Short payments written off land here: an income contra account, created the first time one is needed.
 SELECT id INTO found_id FROM accounting.accounts WHERE system_purpose='invoice_adjustments';
 IF found_id IS NULL THEN
  INSERT INTO accounting.accounts(name,type,subtype,is_contra,system_purpose) VALUES('Invoice adjustments','income','revenue',true,'invoice_adjustments') RETURNING id INTO found_id;
 END IF;
 RETURN found_id;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.invoice_revenue_split(invoice uuid, amount bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE total bigint; g record; result jsonb:='[]'; given bigint:=0; share bigint;
BEGIN
 -- The credit lines that book part of an invoice: its mapped accounts in proportion to its lines, the largest taking the rounding, summing exactly.
 SELECT i.total_cents INTO total FROM accounting.invoices i WHERE i.id=invoice;
 IF coalesce(total,0)<=0 OR amount<=0 OR NOT EXISTS(SELECT 1 FROM accounting.invoices i CROSS JOIN LATERAL jsonb_array_elements(i.lines) l WHERE i.id=invoice)
  OR EXISTS(SELECT 1 FROM accounting.invoices i JOIN accounting.invoice_sources s ON s.id=i.source_id CROSS JOIN LATERAL jsonb_array_elements(i.lines) l WHERE i.id=invoice AND NOT s.account_map ? (l->>'type'))
 THEN RAISE EXCEPTION 'ACCT_SETTLE_UNMAPPED'; END IF;
 FOR g IN SELECT x.account_id,x.cents,row_number() OVER (ORDER BY x.cents,x.account_id) n,count(*) OVER () k FROM (
   SELECT (s.account_map->>(l->>'type'))::uuid account_id,sum((l->>'amount_cents')::bigint) cents
   FROM accounting.invoices i JOIN accounting.invoice_sources s ON s.id=i.source_id CROSS JOIN LATERAL jsonb_array_elements(i.lines) l
   WHERE i.id=invoice GROUP BY 1) x WHERE x.cents<>0 ORDER BY x.cents,x.account_id LOOP
  share:=CASE WHEN g.n=g.k THEN amount-given ELSE round(amount::numeric*g.cents/total)::bigint END;
  given:=given+share;
  IF share<>0 THEN result:=result||jsonb_build_array(jsonb_build_object('account_id',g.account_id,'amount_cents',(-share)::text,'memo','')); END IF;
 END LOOP;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.unsettled_invoices()
 RETURNS TABLE(invoice_id uuid, party_id uuid, paid_date date, outstanding_cents bigint, linked_cents bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Invoices the source shows paid in full a week ago or more, issued since the accrual start, that the books' links do not fully explain.
 SELECT o.invoice_id,o.party_id,pd.paid,o.outstanding_cents,i.total_cents-o.outstanding_cents
 FROM accounting.open_invoices() o JOIN accounting.invoices i ON i.id=o.invoice_id
 CROSS JOIN LATERAL (SELECT max((pay->>'paid_date')::date) paid,coalesce(sum((pay->>'amount_cents')::bigint),0) cents FROM jsonb_array_elements(i.payments) pay) pd
 WHERE i.status='paid' AND pd.cents>=i.total_cents AND i.issue_date>=(SELECT s.accrual_start FROM accounting.settings s WHERE s.id=1)
  AND pd.paid<=(now() AT TIME ZONE coalesce((SELECT p.books_timezone FROM public.business_profile p WHERE p.id=1),'America/Phoenix'))::date-7
$function$
;

REVOKE ALL ON FUNCTION accounting.first_open_day(date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.first_open_day(date) TO "postgres";

REVOKE ALL ON FUNCTION accounting.owner_draw_account() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.owner_draw_account() TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_adjustments_account() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_adjustments_account() TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_revenue_split(uuid, bigint) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_revenue_split(uuid, bigint) TO "postgres";

REVOKE ALL ON FUNCTION accounting.unsettled_invoices() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.unsettled_invoices() TO "postgres";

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
 inv accounting.invoices; settled accounting.journal_entries; party uuid; paid_on date; book_on date; debit_account uuid; memo_text text; settle_entry uuid; settle_link uuid; allowance bigint; undo_reason text;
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
  -- An invoice the source shows paid in full that no deposit explains: paid to the owner personally (income, drawn straight to owner
  -- equity) or a deposit a little short (linked, the rest written off). The books make one posted entry and link it themselves; the
  -- source already shows the invoice paid, so the link is never pushed.
  IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  IF coalesce(c->>'mode','') NOT IN ('owner','shortfall') OR coalesce(c->>'invoice_id','') !~ '^[0-9a-fA-F-]{36}$' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  SELECT i.* INTO inv FROM accounting.invoices i JOIN accounting.invoice_sources s ON s.id=i.source_id WHERE i.id=(c->>'invoice_id')::uuid AND i.removed_at IS NULL AND s.status<>'disconnected';
  IF inv.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF c ? 'expected_version' AND (c->>'expected_version')::integer IS DISTINCT FROM inv.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  -- Anything short of paid in full at the source is corrected there, and the next sync brings it back.
  IF inv.status<>'paid' OR (SELECT coalesce(sum((pay->>'amount_cents')::bigint),0) FROM jsonb_array_elements(inv.payments) pay)<inv.total_cents THEN RAISE EXCEPTION 'ACCT_SETTLE_NOT_PAID'; END IF;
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
  IF EXISTS(SELECT 1 FROM accounting.live_invoice_payments() p JOIN accounting.invoice_payments q ON q.id=p.id WHERE p.invoice_id=inv.id AND q.matched_by='settle') THEN RAISE EXCEPTION 'ACCT_SETTLE_EXISTS'; END IF;
  IF c->>'mode'='owner' THEN
   IF c ? 'account_id' THEN
    SELECT a.id INTO debit_account FROM accounting.accounts a WHERE a.id::text=lower(c->>'account_id') AND a.type='equity' AND a.subtype='owner_equity' AND NOT a.is_archived;
    IF debit_account IS NULL THEN RAISE EXCEPTION 'ACCT_OWNER_ACCOUNT_INVALID'; END IF;
   ELSE
    debit_account:=accounting.owner_draw_account();
    IF debit_account IS NULL THEN RAISE EXCEPTION 'ACCT_OWNER_ACCOUNT_REQUIRED'; END IF;
   END IF;
   paid_on:=(SELECT max((pay->>'paid_date')::date) FROM jsonb_array_elements(inv.payments) pay);
   memo_text:=coalesce(nullif(inv.number,''),'Invoice')||' paid to the owner personally';
  ELSE
   -- A write-off finishes a payment the books hold, never stands in for one, and stays within the smaller of $5 or 1% of the invoice.
   SELECT max(je.entry_date) INTO paid_on FROM accounting.live_invoice_payments() p JOIN accounting.journal_entries je ON je.id=p.entry_id WHERE p.invoice_id=inv.id;
   IF paid_on IS NULL THEN RAISE EXCEPTION 'ACCT_SETTLE_DEPOSIT_REQUIRED'; END IF;
   allowance:=least(500,inv.total_cents/100);
   IF outstanding>allowance THEN RAISE EXCEPTION 'ACCT_SETTLE_OVER_CAP'; END IF;
   debit_account:=accounting.invoice_adjustments_account();
   memo_text:=coalesce(nullif(inv.number,''),'Invoice')||' short paid by '||accounting.usd_text(outstanding)||', written off';
  END IF;
  -- Dated when the money moved; a payment in a locked month is booked on the first open day, its real date in the memo.
  book_on:=accounting.first_open_day(paid_on);
  IF book_on<>paid_on THEN memo_text:=memo_text||' on '||to_char(paid_on,'Mon FMDD, YYYY'); END IF;
  settle_entry:=md5(key::text||':entry')::uuid;
  v:=(accounting.ledger_command(jsonb_build_object('type','draft.save','id',settle_entry,'expected_version',0,'entry_date',book_on,'memo',memo_text,
   'origin','internal','kind','income','payee_id',party,
   'lines',jsonb_build_array(jsonb_build_object('account_id',debit_account,'amount_cents',outstanding::text,'memo',''))||accounting.invoice_revenue_split(inv.id,outstanding)))->>'version')::integer;
  PERFORM accounting.ledger_command(jsonb_build_object('type','entry.post','id',settle_entry,'expected_version',v));
  settle_link:=md5(key::text||':settle')::uuid;
  INSERT INTO accounting.invoice_payments(id,invoice_id,entry_id,amount_cents,matched_by,sync_state,created_by) VALUES(settle_link,inv.id,settle_entry,outstanding,'settle','synced',actor);
  RETURN jsonb_build_object('id',key,'entry_id',settle_entry,'link_id',settle_link,'amount_cents',outstanding::text,'links',linked);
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

CREATE OR REPLACE FUNCTION accounting.invoice_retire_dead(source uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE retired integer;
BEGIN
 -- A link whose deposit was discarded or reversed, or whose invoice is gone or voided at the source, ends; the source is told when it holds a payment for it.
 -- A settlement's link was never pushed, so it simply ends.
 UPDATE accounting.invoice_payments p SET removed_at=now(),attempts=0,next_attempt_at=NULL,last_error='',
  removed_reason=CASE WHEN i.removed_at IS NOT NULL THEN 'Invoice removed at the source' WHEN i.status='void' THEN 'Invoice voided at the source' ELSE 'Deposit discarded or reversed' END,
  sync_state=CASE WHEN p.external_payment_id IS NULL AND (p.sync_state<>'synced' OR p.matched_by='settle') THEN 'removed' ELSE 'removing' END
 FROM accounting.invoices i WHERE i.id=p.invoice_id AND i.source_id=source AND p.removed_at IS NULL AND NOT accounting.invoice_payment_live(p.id);
 GET DIAGNOSTICS retired=ROW_COUNT;
 RETURN retired;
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
    'deposit',CASE WHEN m.entry_id IS NOT NULL THEN jsonb_build_object('entry_id',m.entry_id,'entry_date',m.entry_date,'version',m.version,'amount_cents',m.capacity::text) END,
    'writeoff_cents',CASE WHEN m.entry_id IS NOT NULL THEN (u.outstanding_cents-m.capacity)::text WHEN u.linked_cents>0 AND u.outstanding_cents<=least(500,i.total_cents/100) THEN u.outstanding_cents::text END)
    ORDER BY u.paid_date,i.number,i.id),'[]')
   FROM accounting.unsettled_invoices() u JOIN accounting.invoices i ON i.id=u.invoice_id
   LEFT JOIN LATERAL (
    -- The client's deposit nearest the paid date, within two weeks, with room left that covers the invoice to within the write-off allowance.
    SELECT d.id entry_id,d.entry_date,d.version,d.capacity FROM (
     SELECT je.id,je.entry_date,je.version,
      coalesce((SELECT -sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=je.id AND a.subtype NOT IN ('bank','cash','card') AND l.amount_cents<0),0)
      -coalesce((SELECT sum(p.amount_cents) FROM accounting.live_invoice_payments() p WHERE p.entry_id=je.id),0) capacity
     FROM accounting.journal_entries je
     WHERE je.payee_id=u.party_id AND je.entry_date BETWEEN u.paid_date-14 AND u.paid_date+14 AND je.status<>'discarded' AND je.reverses_entry_id IS NULL
      AND je.transfer_group_id IS NULL AND je.pair_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=je.id)
      AND EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=je.id AND a.subtype IN ('bank','cash') AND l.amount_cents>0)
      AND NOT EXISTS(SELECT 1 FROM accounting.periods pr WHERE pr.status='locked' AND pr.month>=date_trunc('month',je.entry_date)::date)) d
    WHERE d.capacity>0 AND d.capacity<=u.outstanding_cents AND u.outstanding_cents-d.capacity<=least(500,i.total_cents/100)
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
  -- Invoices the invoicing app shows paid that no deposit explains: paid to the owner personally, short paid, or a deposit not linked yet.
  SELECT 'invoice_paid_unexplained','info','all',
   count(*)||CASE WHEN count(*)=1 THEN ' paid invoice has' ELSE ' paid invoices have' END||' no deposit in the books',
   accounting.usd_text(sum(u.outstanding_cents))||' the invoicing app shows paid is not explained yet. The Overview offers to link the deposit or record it as paid to the owner personally.',
   to_jsonb(min(u.paid_date)),sum(u.outstanding_cents)::numeric,'/accounting'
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

CREATE OR REPLACE FUNCTION accounting.ledger_command(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE t text:=c->>'type'; k uuid:=coalesce((c->>'id')::uuid,gen_random_uuid()); actor uuid:=CASE WHEN current_setting('role',true)='service_role' AND current_setting('accounting.actor_kind',true)='worker' THEN NULL ELSE accounting.require_owner() END;
 e accounting.journal_entries; account_row accounting.accounts; v integer; x jsonb; line jsonb; idx integer; r jsonb; replacement jsonb; reversal jsonb;
 preserved uuid[]:='{}'; seen uuid[]:='{}'; existing_line uuid; original_date date; category uuid; bank_line accounting.journal_lines; carried jsonb:='[]'; total numeric; allocated bigint; remain bigint; share_sum bigint;
 closing date; later integer; first_later date; closing_balance bigint; books_today date; stamp jsonb; before_lines jsonb; kept boolean; released uuid[];
BEGIN
 IF t='cash.allocate' THEN
  SELECT * INTO bank_line FROM accounting.journal_lines WHERE id=k;
  SELECT * INTO e FROM accounting.journal_entries WHERE id=bank_line.entry_id;
  IF e.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  IF e.status<>'draft' THEN RAISE EXCEPTION 'ACCT_POSTED_IMMUTABLE';END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM e.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=bank_line.account_id AND subtype IN ('bank','cash','card')) THEN RAISE EXCEPTION 'ACCT_BANK_ACCOUNT_REQUIRED';END IF;
  IF btrim(coalesce(c->>'reason',''))='' OR jsonb_array_length(c->'allocations')<>1 THEN RAISE EXCEPTION 'ACCT_CASH_OVERRIDE_SINGLE_CLASS';END IF;
  IF (c->'allocations'->0->>'amount_cents')::bigint IS DISTINCT FROM bank_line.amount_cents THEN RAISE EXCEPTION 'ACCT_INVALID_CASH_ALLOCATION';END IF;
  UPDATE accounting.journal_lines SET cash_class=CASE c->'allocations'->0->>'classification' WHEN 'internal_transfer' THEN 'transfer' ELSE c->'allocations'->0->>'classification' END WHERE id=k;
  UPDATE accounting.journal_entries SET reason=c->>'reason' WHERE id=e.id RETURNING version INTO v;
  RETURN jsonb_build_object('id',k,'version',v);
 ELSIF t='entry.bulkpost' THEN
  r:='[]';
  IF jsonb_typeof(c->'entries') IS DISTINCT FROM 'array' OR jsonb_array_length(c->'entries') NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(c->'entries') LOOP
   r:=r||jsonb_build_array(accounting.ledger_command(x||jsonb_build_object('type','entry.post')));
  END LOOP;
  RETURN jsonb_build_object('id',k,'entries',r);
 ELSIF t='chart.seed' THEN
  IF jsonb_typeof(c->'accounts')<>'array' OR jsonb_array_length(c->'accounts') NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(c->'accounts') supplied(value) JOIN accounting.accounts a ON a.id=(supplied.value->>'id')::uuid) THEN RAISE EXCEPTION 'ACCT_CHART_EXISTS'; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(c->'accounts') LOOP
   PERFORM accounting.ledger_command(x||jsonb_build_object('type','account.create'));
  END LOOP;
  RETURN jsonb_build_object('id',k);
 ELSIF t='account.create' THEN
  INSERT INTO accounting.accounts(id,code,name,type,subtype,is_contra,parent_id,system_purpose,external_names)
  VALUES(k,nullif(c->>'code',''),c->>'name',c->>'account_type',
    CASE WHEN c->>'subtype' IN ('bank','cash','card','receivable','transit','undeposited','fixed_asset','accumulated_depreciation','loan','payroll_liability','owner_equity','retained_earnings','opening_balance','revenue','operating_expense','payroll_expense','other','cogs','uncategorized') THEN c->>'subtype' ELSE coalesce(nullif(nullif(c->>'cash_kind',''),'none'),nullif(c->>'subtype',''),'other') END,
    CASE WHEN c ? 'normal_side' THEN (c->>'normal_side')<>CASE WHEN c->>'account_type' IN ('asset','expense') THEN 'debit' ELSE 'credit' END ELSE coalesce((c->>'is_contra')::boolean,false) END,
    coalesce(c->>'parent_account_id',c->>'parent_id')::uuid,nullif(coalesce(c->>'purpose',c->>'system_purpose'),''),coalesce(c->'external_names','{}')) RETURNING version INTO v;
  RETURN jsonb_build_object('id',k,'version',v);
 ELSIF t='account.update' THEN
  SELECT * INTO account_row FROM accounting.accounts WHERE id=k;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM account_row.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  UPDATE accounting.accounts SET name=coalesce(c->>'name',name),code=CASE WHEN c?'code' THEN nullif(c->>'code','') ELSE code END,
   subtype=CASE WHEN c->>'subtype' IN ('bank','cash','card','receivable','transit','undeposited','fixed_asset','accumulated_depreciation','loan','payroll_liability','owner_equity','retained_earnings','opening_balance','revenue','operating_expense','payroll_expense','other','cogs','uncategorized') THEN c->>'subtype' ELSE coalesce(nullif(nullif(c->>'cash_kind',''),'none'),nullif(c->>'subtype',''),subtype) END,
   parent_id=CASE WHEN c?'parent_account_id' OR c?'parent_id' THEN coalesce(c->>'parent_account_id',c->>'parent_id')::uuid ELSE parent_id END,
   system_purpose=CASE WHEN c?'purpose' THEN nullif(c->>'purpose','') ELSE system_purpose END,
   is_archived=coalesce((c->>'is_archived')::boolean,is_archived),external_names=coalesce(c->'external_names',external_names)
   WHERE id=k RETURNING version INTO v;
  RETURN jsonb_build_object('id',k,'version',v);
 ELSIF t IN ('account.close','account.reopen') THEN
  -- Closing keeps every past entry and balance; it stops new money after the closing day and stops the bank feed.
  SELECT * INTO account_row FROM accounting.accounts WHERE id=k FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM account_row.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF account_row.subtype NOT IN ('bank','card','cash') THEN RAISE EXCEPTION 'ACCT_CLOSE_KIND'; END IF;
  IF t='account.reopen' THEN
   IF account_row.closed_on IS NULL THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
   UPDATE accounting.accounts SET closed_on=NULL WHERE id=k RETURNING version INTO v;
   -- The feed link closed with the account syncs again, unless a newer link has opened since.
   IF NOT EXISTS(SELECT 1 FROM accounting.bank_accounts WHERE account_id=k AND NOT is_closed) THEN
    UPDATE accounting.bank_accounts SET is_closed=false,closed_on=NULL WHERE id=(SELECT ob.id FROM accounting.bank_accounts ob WHERE ob.account_id=k AND ob.is_closed AND ob.closed_on=account_row.closed_on ORDER BY ob.updated_at DESC,ob.id LIMIT 1);
   END IF;
   RETURN jsonb_build_object('id',k,'version',v);
  END IF;
  IF account_row.closed_on IS NOT NULL THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  books_today:=(SELECT (now() AT TIME ZONE books_timezone)::date FROM public.business_profile WHERE id=1);
  -- By default the account closes on the last day anything touched it.
  closing:=coalesce((c->>'closed_on')::date,(SELECT max(ce.entry_date) FROM accounting.journal_lines cl JOIN accounting.journal_entries ce ON ce.id=cl.entry_id WHERE cl.account_id=k AND ce.status<>'discarded'),books_today);
  IF closing>books_today THEN RAISE EXCEPTION 'ACCT_CLOSE_DATE'; END IF;
  SELECT count(DISTINCT ce.id),min(ce.entry_date) INTO later,first_later FROM accounting.journal_lines cl JOIN accounting.journal_entries ce ON ce.id=cl.entry_id WHERE cl.account_id=k AND ce.status<>'discarded' AND ce.entry_date>closing;
  IF later>0 THEN RAISE EXCEPTION 'ACCT_CLOSE_LATER_ENTRIES %',jsonb_build_object('count',later,'first',first_later,'closed_on',closing); END IF;
  SELECT count(DISTINCT ce.id) INTO later FROM accounting.journal_lines cl JOIN accounting.journal_entries ce ON ce.id=cl.entry_id WHERE cl.account_id=k AND ce.status='draft';
  IF later>0 THEN RAISE EXCEPTION 'ACCT_CLOSE_DRAFTS %',jsonb_build_object('count',later); END IF;
  SELECT coalesce(sum(cl.amount_cents),0) INTO closing_balance FROM accounting.journal_lines cl JOIN accounting.journal_entries ce ON ce.id=cl.entry_id WHERE cl.account_id=k AND ce.status='posted' AND ce.entry_date<=closing;
  IF closing_balance<>0 THEN RAISE EXCEPTION 'ACCT_CLOSE_BALANCE %',jsonb_build_object('balance_cents',closing_balance::text,'closed_on',closing,'kind',account_row.subtype); END IF;
  UPDATE accounting.accounts SET closed_on=closing WHERE id=k RETURNING version INTO v;
  UPDATE accounting.bank_accounts SET is_closed=true,closed_on=closing WHERE account_id=k AND NOT is_closed;
  RETURN jsonb_build_object('id',k,'version',v,'closed_on',closing);
 ELSIF t IN ('draft.save','transaction.save','transaction.review') THEN
  IF jsonb_typeof(c->'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(c->'lines')>100 THEN RAISE EXCEPTION 'ACCT_INVALID_LINES'; END IF;
  SELECT * INTO e FROM accounting.journal_entries WHERE id=k;
  IF FOUND THEN
   IF (c->>'expected_version')::integer IS DISTINCT FROM e.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
   IF e.status<>'draft' THEN RAISE EXCEPTION 'ACCT_POSTED_IMMUTABLE'; END IF;
   IF e.pair_entry_id IS NOT NULL THEN RAISE EXCEPTION 'ACCT_TRANSFER_PAIR_CONFIRM'; END IF;
   IF to_regclass('accounting.bank_matches') IS NOT NULL THEN
    EXECUTE 'SELECT coalesce(array_agg(l.id),ARRAY[]::uuid[]) FROM accounting.journal_lines l WHERE l.entry_id=$1 AND EXISTS(SELECT 1 FROM accounting.bank_matches m WHERE m.journal_line_id=l.id)' INTO preserved USING k;
   END IF;
   stamp:=accounting.category_stamp(accounting.entry_lines(k),c->'lines',e.category_source,e.category_actor,actor);
   DELETE FROM accounting.journal_lines WHERE entry_id=k AND NOT (id=ANY(preserved));
   UPDATE accounting.journal_entries SET entry_date=(c->>'entry_date')::date,memo=c->>'memo',kind=coalesce(c->'context'->>'kind',c->>'kind',kind),
    payee_id=CASE WHEN c?'payee_id' OR c->'context'?'payee_id' THEN coalesce(c->>'payee_id',c->'context'->>'payee_id')::uuid ELSE payee_id END,fill_source=NULL,
    category_source=stamp->>'source',category_actor=(stamp->>'actor')::uuid WHERE id=k RETURNING version INTO v;
  ELSE
   IF coalesce((c->>'expected_version')::integer,-1)<>0 THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
   stamp:=accounting.category_stamp(NULL,c->'lines',NULL,NULL,actor);
   INSERT INTO accounting.journal_entries(id,entry_date,memo,source_description,origin,kind,payee_id,created_by,register_id,reason,category_source,category_actor)
    VALUES(k,(c->>'entry_date')::date,c->>'memo',c->>'source_description',coalesce(c->>'origin','manual'),coalesce(c->'context'->>'kind',c->>'kind','manual'),
    coalesce(c->>'payee_id',c->'context'->>'payee_id')::uuid,actor,(c->>'register_id')::uuid,coalesce(c->>'reason',''),stamp->>'source',(stamp->>'actor')::uuid) RETURNING version INTO v;
  END IF;
  idx:=0;
  FOR line IN SELECT value FROM jsonb_array_elements(c->'lines') LOOP
   IF coalesce(line->>'amount_cents','') !~ '^-?[0-9]+$' THEN RAISE EXCEPTION 'ACCT_INVALID_CENTS'; END IF;
   SELECT id INTO existing_line FROM accounting.journal_lines WHERE id=ANY(preserved) AND NOT(id=ANY(seen))
    AND account_id=(line->>'account_id')::uuid AND amount_cents=(line->>'amount_cents')::bigint ORDER BY sort_order LIMIT 1;
   IF FOUND THEN
    seen:=array_append(seen,existing_line);
    UPDATE accounting.journal_lines SET memo=coalesce(line->>'memo','') WHERE id=existing_line;
   ELSE
    WHILE EXISTS(SELECT 1 FROM accounting.journal_lines WHERE entry_id=k AND sort_order=idx) LOOP idx:=idx+1; END LOOP;
    INSERT INTO accounting.journal_lines(entry_id,account_id,amount_cents,memo,sort_order,cash_class)
     VALUES(k,(line->>'account_id')::uuid,(line->>'amount_cents')::bigint,coalesce(line->>'memo',''),idx,line->>'cash_class');
    idx:=idx+1;
   END IF;
  END LOOP;
  IF cardinality(seen)<>cardinality(preserved) THEN RAISE EXCEPTION 'ACCT_MATCHED_LINE_IMMUTABLE'; END IF;
  IF t='transaction.review' THEN
   IF EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=k AND a.system_purpose IN ('uncategorized_income','uncategorized_expense')) THEN RAISE EXCEPTION 'ACCT_CATEGORY_REQUIRED'; END IF;
   RETURN accounting.ledger_command(jsonb_build_object('type','entry.post','id',k,'expected_version',v));
  END IF;
  RETURN jsonb_build_object('id',k,'version',v);
 ELSIF t IN ('entry.review','entry.post','entry.discard','draft.discard','entry.reverse','entry.correct','entry.context','entry.categorize','entry.split','entry.annotate') THEN
  IF t='entry.annotate' THEN k:=(c->>'entry_id')::uuid; END IF;
  SELECT * INTO e FROM accounting.journal_entries WHERE id=k;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF t<>'entry.annotate' AND (c->>'expected_version')::integer IS DISTINCT FROM e.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  -- Recategorizing or discarding one leg of a proposed transfer frees the other leg first.
  IF e.pair_entry_id IS NOT NULL AND t IN ('entry.categorize','entry.split','entry.discard','draft.discard') THEN
   PERFORM accounting.transfer_unpair(k); SELECT * INTO e FROM accounting.journal_entries WHERE id=k;
  END IF;
  IF t='entry.review' THEN
   IF jsonb_typeof(c->'reviewed') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
   IF e.status='discarded' THEN RAISE EXCEPTION 'ACCT_DISCARDED'; END IF;
   IF e.reverses_entry_id IS NOT NULL OR EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=e.id) THEN RAISE EXCEPTION 'ACCT_REVERSED_ENTRY'; END IF;
   IF (c->>'reviewed')::boolean THEN
    IF EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=k AND a.system_purpose IN ('uncategorized_income','uncategorized_expense')) THEN RAISE EXCEPTION 'ACCT_CATEGORY_REQUIRED'; END IF;
    IF e.status='draft' THEN
     RETURN accounting.ledger_command(jsonb_build_object('type','entry.post','id',k,'expected_version',e.version));
    END IF;
   END IF;
   IF e.status='posted' AND e.review_pending IS DISTINCT FROM NOT (c->>'reviewed')::boolean THEN
    UPDATE accounting.journal_entries SET review_pending=NOT (c->>'reviewed')::boolean WHERE id=k RETURNING version INTO v;
   ELSE v:=e.version;
   END IF;
  ELSIF t='entry.post' THEN
   IF e.status<>'draft' THEN RAISE EXCEPTION 'ACCT_POSTED_IMMUTABLE'; END IF;
   IF EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=k AND a.system_purpose IN ('uncategorized_income','uncategorized_expense')) THEN RAISE EXCEPTION 'ACCT_CATEGORY_REQUIRED'; END IF;
   UPDATE accounting.journal_entries SET status='posted',posted_at=now(),review_pending=false WHERE id=k RETURNING version INTO v;
  ELSIF t IN ('entry.discard','draft.discard') THEN
   IF e.status<>'draft' THEN RAISE EXCEPTION 'ACCT_POSTED_IMMUTABLE'; END IF;
   IF btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
   IF to_regclass('accounting.bank_matches') IS NOT NULL THEN
    SELECT coalesce(array_agg(DISTINCT m.bank_transaction_id),'{}') INTO released FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=k;
    EXECUTE 'DELETE FROM accounting.bank_matches m USING accounting.journal_lines l WHERE m.journal_line_id=l.id AND l.entry_id=$1 AND m.amount_cents=0' USING k;
    EXECUTE 'DELETE FROM accounting.bank_matches m USING accounting.journal_lines l WHERE m.journal_line_id=l.id AND l.entry_id=$1' USING k;
    -- A discard returns the bank line to review, so it can be matched elsewhere. A person deleting a draft the
    -- feed made (exclude_bank) means the charge itself: its line is set aside, as deleting a reviewed one does,
    -- or the next sync re-reads it and makes the draft again (Nov 2026).
    IF e.origin IN ('simplefin','csv') AND coalesce((c->>'exclude_bank')::boolean,false) THEN
     UPDATE accounting.bank_transactions b SET review='excluded',excluded_reason='Transaction deleted: '||k::text
      WHERE b.id=ANY(released) AND NOT EXISTS(SELECT 1 FROM accounting.bank_matches WHERE bank_transaction_id=b.id);
    END IF;
   END IF;
   UPDATE accounting.journal_entries SET status='discarded',reason=c->>'reason' WHERE id=k RETURNING version INTO v;
  ELSIF t IN ('entry.reverse','entry.correct') THEN
   IF e.status<>'posted' THEN RAISE EXCEPTION 'ACCT_POSTED_REQUIRED'; END IF;
   IF EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=k) THEN RAISE EXCEPTION 'ACCT_ALREADY_REVERSED'; END IF;
   original_date:=coalesce(c->>'reversal_date',c->>'entry_date')::date;
   IF original_date IS NULL OR original_date<e.entry_date OR btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_INVALID_REVERSAL_DATE_OR_REASON'; END IF;
   -- An entry that settled an invoice is undone with its link, never edited: an edited copy would carry the income unlinked.
   IF t='entry.correct' AND EXISTS(SELECT 1 FROM accounting.invoice_payments p WHERE p.entry_id=e.id AND p.matched_by='settle' AND p.removed_at IS NULL) THEN RAISE EXCEPTION 'ACCT_SETTLE_UNDO_REQUIRED'; END IF;
   IF t='entry.correct' AND (e.register_id IS NOT NULL OR e.transfer_group_id IS NOT NULL
    OR EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.entry_id=e.id AND p.status='posted')
    OR EXISTS(SELECT 1 FROM accounting.journal_lines l WHERE l.entry_id=e.id AND EXISTS(SELECT 1 FROM accounting.reconciliation_items ri WHERE ri.journal_line_id=l.id)))
   THEN RAISE EXCEPTION 'ACCT_CORRECTION_LINKED'; END IF;
   IF t='entry.correct' THEN
    -- Bank evidence follows an edit as long as the bank side stays exactly as the bank reported it.
    SELECT coalesce(jsonb_agg(jsonb_build_object('bank_transaction_id',m.bank_transaction_id,'amount_cents',m.amount_cents,'account_id',l.account_id,'line_cents',l.amount_cents) ORDER BY m.amount_cents DESC),'[]') INTO carried
     FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=e.id;
    IF jsonb_array_length(carried)>0 THEN
     IF (c->>'entry_date')::date<>e.entry_date THEN RAISE EXCEPTION 'ACCT_BANK_SOURCE_CHANGED'; END IF;
     IF EXISTS(SELECT 1 FROM (SELECT l.account_id,l.amount_cents,count(DISTINCT l.id) n FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=e.id GROUP BY l.account_id,l.amount_cents) need
      WHERE need.n>(SELECT count(*) FROM jsonb_array_elements(c->'lines') nl WHERE (nl->>'account_id')::uuid=need.account_id AND (nl->>'amount_cents')::bigint=need.amount_cents))
     THEN RAISE EXCEPTION 'ACCT_BANK_SOURCE_CHANGED'; END IF;
    END IF;
   END IF;
   INSERT INTO accounting.journal_entries(entry_date,memo,origin,kind,reverses_entry_id,reason,created_by,payee_id)
    VALUES(original_date,'Reversal: '||left(e.memo,990),'internal','correction',e.id,c->>'reason',actor,e.payee_id) RETURNING id,version INTO k,v;
   INSERT INTO accounting.journal_lines(entry_id,account_id,amount_cents,memo,sort_order,cash_class)
    SELECT k,account_id,-amount_cents,memo,sort_order,cash_class FROM accounting.journal_lines WHERE entry_id=e.id;
   IF t='entry.reverse' THEN
    UPDATE accounting.journal_entries SET bank_restore_matches=(SELECT coalesce(jsonb_agg(jsonb_build_object('bank_transaction_id',m.bank_transaction_id,'sort_order',l.sort_order,'amount_cents',m.amount_cents::text)),'[]') FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=e.id) WHERE id=k RETURNING version INTO v;
   END IF;
   reversal:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',k,'expected_version',v));
   IF to_regclass('accounting.bank_matches') IS NOT NULL THEN
    -- A reversal removes the financial treatment, so its bank evidence returns to review.
    EXECUTE 'DELETE FROM accounting.bank_matches m USING accounting.journal_lines l WHERE m.journal_line_id=l.id AND l.entry_id=$1 AND m.amount_cents=0' USING e.id;
    EXECUTE 'DELETE FROM accounting.bank_matches m USING accounting.journal_lines l WHERE m.journal_line_id=l.id AND l.entry_id=$1' USING e.id;
   END IF;
   IF t='entry.reverse' THEN
    UPDATE accounting.bank_transactions b SET review='excluded',excluded_reason='Transaction reversed: '||e.id::text
    WHERE b.id IN (SELECT (value->>'bank_transaction_id')::uuid FROM accounting.journal_entries re CROSS JOIN LATERAL jsonb_array_elements(re.bank_restore_matches) WHERE re.id=k)
    AND NOT EXISTS(SELECT 1 FROM accounting.bank_matches WHERE bank_transaction_id=b.id);
   END IF;
   IF t='entry.correct' THEN
    IF (c->>'entry_date')::date<(SELECT earliest_history_date FROM public.business_profile WHERE id=1) THEN RAISE EXCEPTION 'ACCT_INVALID_CORRECTION_DATE_OR_REASON'; END IF;
    -- The corrected version is the same bank movement: it keeps the bank's description, so the
    -- import still learns from it (an edit used to drop it, Oct 2026). A contact sent with the edit is the new
    -- version's; without one it keeps the original's (the contact used to be dropped, Nov 2026).
    replacement:=accounting.ledger_command(c||jsonb_build_object('type','draft.save','id',coalesce((c->>'replacement_id')::uuid,gen_random_uuid()),'expected_version',0,'origin','internal','kind','correction',
     'payee_id',CASE WHEN c?'payee_id' THEN c->'payee_id' ELSE to_jsonb(e.payee_id) END,'source_description',e.source_description));
    k:=(replacement->>'id')::uuid;
    -- An edit that keeps every account and amount keeps whoever or whatever chose them.
    kept:=accounting.lines_key(accounting.entry_lines(e.id)) IS NOT DISTINCT FROM accounting.lines_key(accounting.entry_lines(k));
    UPDATE accounting.journal_entries SET replaces_entry_id=e.id,category_source=CASE WHEN kept THEN e.category_source ELSE category_source END,
     category_actor=CASE WHEN kept THEN e.category_actor ELSE category_actor END,applied_rule_id=CASE WHEN kept AND e.category_source='rule' THEN e.applied_rule_id ELSE applied_rule_id END
     WHERE id=k RETURNING version INTO v;
    replacement:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',k,'expected_version',v));
    FOR x IN SELECT value FROM jsonb_array_elements(carried) LOOP
     SELECT l.* INTO bank_line FROM accounting.journal_lines l WHERE l.entry_id=k AND l.account_id=(x->>'account_id')::uuid AND l.amount_cents=(x->>'line_cents')::bigint
      AND NOT EXISTS(SELECT 1 FROM accounting.bank_matches m WHERE m.journal_line_id=l.id AND m.bank_transaction_id=(x->>'bank_transaction_id')::uuid) ORDER BY l.sort_order LIMIT 1;
     INSERT INTO accounting.bank_matches(bank_transaction_id,journal_line_id,amount_cents,created_by) VALUES((x->>'bank_transaction_id')::uuid,bank_line.id,(x->>'amount_cents')::bigint,actor);
    END LOOP;
    INSERT INTO accounting.document_links(document_id,entry_id,created_by)
     SELECT document_id,k,actor FROM accounting.document_links WHERE entry_id=e.id ON CONFLICT DO NOTHING;
    RETURN replacement||jsonb_build_object('reversal_id',reversal->'id','original_id',e.id);
   END IF;
   RETURN reversal;
  ELSIF t IN ('entry.context','entry.annotate') THEN
   UPDATE accounting.journal_entries SET memo=coalesce(c->>'memo',memo),
    payee_id=CASE WHEN c?'payee_id' THEN (c->>'payee_id')::uuid ELSE payee_id END,
    kind=CASE WHEN c?'kind' THEN c->>'kind' ELSE kind END,
    reason=coalesce(c->>'note',c->>'reason',reason),register_id=CASE WHEN c?'register_id' THEN (c->>'register_id')::uuid ELSE register_id END WHERE id=k RETURNING version INTO v;
   IF t='entry.annotate' THEN
    INSERT INTO accounting.audit_log(actor_user_id,actor_kind,operation_id,table_name,row_id,action,after)
     VALUES(auth.uid(),'owner',current_setting('accounting.operation_id')::uuid,'journal_entries',k,'entry.annotate',jsonb_build_object('note_id',c->'id','note',c->'note'));
   END IF;
  ELSE
   IF e.status<>'draft' THEN RAISE EXCEPTION 'ACCT_POSTED_IMMUTABLE'; END IF;
   SELECT l.* INTO bank_line FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id
    WHERE l.entry_id=k AND a.subtype IN ('bank','card','cash');
   IF NOT FOUND OR (SELECT count(*) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=k AND a.subtype IN ('bank','card','cash'))<>1 THEN RAISE EXCEPTION 'ACCT_SIMPLE_MOVEMENT_REQUIRED'; END IF;
   before_lines:=accounting.entry_lines(k);
   DELETE FROM accounting.journal_lines WHERE entry_id=k AND id<>bank_line.id;
   -- Preserve the bank line's identity so existing observation matches stay attached.
   IF t='entry.categorize' THEN
    category:=coalesce(c->>'account_id',c->>'category_id')::uuid;
    IF EXISTS(SELECT 1 FROM accounting.accounts WHERE id=category AND subtype IN ('bank','card','cash')) THEN RAISE EXCEPTION 'ACCT_TRANSFER_REQUIRED'; END IF;
    INSERT INTO accounting.journal_lines(entry_id,account_id,amount_cents,sort_order) VALUES(k,category,-bank_line.amount_cents,CASE WHEN bank_line.sort_order=0 THEN 1 ELSE 0 END);
   ELSE
    IF jsonb_typeof(c->'splits') IS DISTINCT FROM 'array' OR jsonb_array_length(c->'splits') NOT BETWEEN 2 AND 99 THEN RAISE EXCEPTION 'ACCT_INVALID_SPLIT'; END IF;
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(c->'splits') WHERE (value?'share_bps') IS DISTINCT FROM ((c->'splits'->0)?'share_bps')) THEN RAISE EXCEPTION 'ACCT_INVALID_SPLIT'; END IF;
    IF (c->'splits'->0)?'share_bps' THEN
     SELECT sum((value->>'share_bps')::bigint) INTO share_sum FROM jsonb_array_elements(c->'splits');
     IF share_sum<>10000 OR EXISTS(SELECT 1 FROM jsonb_array_elements(c->'splits') WHERE (value->>'share_bps')::bigint<=0) THEN RAISE EXCEPTION 'ACCT_INVALID_SPLIT'; END IF;
     total:=abs(bank_line.amount_cents::numeric);
     SELECT (total-sum(trunc(total*(value->>'share_bps')::numeric/10000)))::bigint INTO remain FROM jsonb_array_elements(c->'splits');
    END IF;
    -- Allocation below works for exact-cent splits or basis-point shares without floating point.
    idx:=0; total:=0;
    FOR line IN SELECT value FROM jsonb_array_elements(c->'splits') LOOP
     IF line?'share_bps' THEN
      SELECT (trunc(abs(bank_line.amount_cents::numeric)*(line->>'share_bps')::numeric/10000)+CASE WHEN rank<=remain THEN 1 ELSE 0 END)::bigint * CASE WHEN bank_line.amount_cents>0 THEN -1 ELSE 1 END INTO allocated
      FROM (SELECT ordinality-1 ordinal,row_number() OVER(ORDER BY mod(abs(bank_line.amount_cents::numeric)*(value->>'share_bps')::numeric,10000) DESC,ordinality) rank FROM jsonb_array_elements(c->'splits') WITH ORDINALITY) ranked WHERE ordinal=idx;
     ELSE
      IF coalesce(line->>'amount_cents','')!~'^-?[0-9]+$' THEN RAISE EXCEPTION 'ACCT_INVALID_CENTS'; END IF;
      allocated:=(line->>'amount_cents')::bigint;
     END IF;
     IF EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(line->>'account_id')::uuid AND subtype IN ('bank','card','cash')) THEN RAISE EXCEPTION 'ACCT_TRANSFER_REQUIRED'; END IF;
     IF allocated=0 OR sign(allocated)=sign(bank_line.amount_cents) THEN RAISE EXCEPTION 'ACCT_INVALID_SPLIT'; END IF;
     total:=total+allocated;
     INSERT INTO accounting.journal_lines(entry_id,account_id,amount_cents,memo,sort_order) VALUES(k,(line->>'account_id')::uuid,allocated,coalesce(line->>'memo',''),CASE WHEN idx>=bank_line.sort_order THEN idx+1 ELSE idx END);
     idx:=idx+1;
    END LOOP;
    IF total<>-bank_line.amount_cents THEN RAISE EXCEPTION 'ACCT_UNBALANCED'; END IF;
   END IF;
   stamp:=accounting.category_stamp(before_lines,accounting.entry_lines(k),e.category_source,e.category_actor,actor);
   UPDATE accounting.journal_entries SET memo=coalesce(c->>'memo',memo),kind=coalesce(c->>'kind',kind),payee_id=CASE WHEN c?'payee_id' THEN (c->>'payee_id')::uuid ELSE payee_id END,fill_source=NULL,
    category_source=stamp->>'source',category_actor=(stamp->>'actor')::uuid WHERE id=k RETURNING version INTO v;
   IF coalesce((c->>'remember')::boolean,false) AND e.descriptor_key IS NOT NULL THEN
    PERFORM accounting.banking_command(jsonb_build_object('type','alias.save','id',gen_random_uuid(),'party_id',c->'payee_id','match_kind','key','pattern',e.descriptor_key,'enabled',true,'expected_version',0));
   END IF;
  END IF;
  RETURN jsonb_build_object('id',k,'version',v);
 ELSE RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND: %',t;
 END IF;
END $function$
;

COMMIT;
