-- The accrual view stands on five accounts: the receivable, unbilled work and billed in advance lines it computes, plus opening
-- retained earnings (where everything before the accrual start opens) and uncategorized income. Saving an invoice source created
-- only the first three, so books that never assigned the other two roles (imported charts) refused every accrual report with
-- ACCT_ACCRUAL_NOT_SET_UP. Saving a source now creates any of the five that is missing, and books with a source get them now.
BEGIN;

CREATE OR REPLACE FUNCTION accounting.accrual_accounts()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb:='{}'; p record; found_id uuid;
BEGIN
 -- Every account the accrual view stands on, created once when missing. The receivable, unbilled and billed-in-advance lines are
 -- computed, never posted: the guard refuses a real journal line on them.
 FOR p IN SELECT * FROM (VALUES('accounts_receivable','Invoices receivable','asset','receivable',1),('unbilled_revenue','Unbilled work','asset','receivable',2),('deferred_revenue','Billed in advance','liability','deferred_revenue',3),
  ('opening_retained_earnings','Opening retained earnings','equity','retained_earnings',4),('uncategorized_income','Uncategorized income','income','uncategorized',5)) v(purpose,name,type,subtype,n) ORDER BY n LOOP
  SELECT id INTO found_id FROM accounting.accounts WHERE system_purpose=p.purpose;
  IF found_id IS NULL THEN INSERT INTO accounting.accounts(name,type,subtype,system_purpose) VALUES(p.name,p.type,p.subtype,p.purpose) RETURNING id INTO found_id; END IF;
  result:=result||jsonb_build_object(p.purpose,found_id);
 END LOOP;
 RETURN result;
END $function$
;

DO $$ BEGIN IF EXISTS(SELECT 1 FROM accounting.invoice_sources) THEN PERFORM accounting.accrual_accounts(); END IF; END $$;

COMMIT;
