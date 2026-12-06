-- A ping when an invoice sync stops. Alex's daily digest (accounting.attention alerts) now names an invoice source whose key was
-- refused or that has not synced for a day (paused and disconnected sources never alert), and each payment the invoicing app
-- refused, until it is retried. The sync was down Nov 20 to Dec 6 2026 and nothing said so.
BEGIN;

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

COMMIT;
