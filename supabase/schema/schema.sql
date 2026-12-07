-- ============================================================================
-- VALIANCE ADMIN - DATABASE SCHEMA
-- ============================================================================
-- Run this file first in Supabase SQL Editor to create all tables
-- ============================================================================

-- ============================================================================
-- CLEANUP (only if you need to reset - comment out for first run)
-- ============================================================================
-- DROP TABLE IF EXISTS income_line_items CASCADE;
-- DROP TABLE IF EXISTS income_amounts CASCADE;
-- DROP TABLE IF EXISTS income_entries CASCADE;
-- DROP TABLE IF EXISTS income_sources CASCADE;
-- DROP TABLE IF EXISTS expense_history CASCADE;
-- DROP TABLE IF EXISTS expenses CASCADE;
-- DROP TABLE IF EXISTS net_worth CASCADE;
-- DROP FUNCTION IF EXISTS update_updated_at CASCADE;
-- DROP FUNCTION IF EXISTS record_expense_history CASCADE;

-- ============================================================================
-- SHARED FUNCTIONS
-- ============================================================================

-- Function to auto-update updated_at timestamp on any table
CREATE OR REPLACE FUNCTION update_updated_at()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- TABLE 1: income_sources
-- Dynamic income categories that can be added/removed via UI
-- ============================================================================

CREATE TABLE income_sources (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name VARCHAR(50) NOT NULL,
  slug VARCHAR(50) NOT NULL UNIQUE,
  color VARCHAR(7) NOT NULL DEFAULT '#5B8A8A',
  sort_order INTEGER NOT NULL DEFAULT 0,
  is_active BOOLEAN NOT NULL DEFAULT true,
  deleted_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Index for filtering active sources
CREATE INDEX idx_income_sources_active ON income_sources(is_active, sort_order)
  WHERE deleted_at IS NULL;

-- Trigger for updated_at
CREATE TRIGGER income_sources_updated_at
  BEFORE UPDATE ON income_sources
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

COMMENT ON TABLE income_sources IS 'Dynamic income categories (e.g., E-Commerce, SaaS, Affiliate)';
COMMENT ON COLUMN income_sources.slug IS 'URL-safe identifier, must be unique';
COMMENT ON COLUMN income_sources.color IS 'Hex color code for charts and UI';
COMMENT ON COLUMN income_sources.sort_order IS 'Display order in tables and forms';

-- ============================================================================
-- TABLE 2: income_entries
-- Monthly income records - one row per month
-- ============================================================================

CREATE TABLE income_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  month DATE NOT NULL UNIQUE,
  notes TEXT,
  deleted_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

  -- Ensure month is always first day of month
  CONSTRAINT income_entries_month_first_day CHECK (
    EXTRACT(DAY FROM month) = 1
  )
);

-- Index for date-based queries (most recent first)
CREATE INDEX idx_income_entries_month ON income_entries(month DESC)
  WHERE deleted_at IS NULL;

-- Trigger for updated_at
CREATE TRIGGER income_entries_updated_at
  BEFORE UPDATE ON income_entries
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

COMMENT ON TABLE income_entries IS 'Monthly income records - one entry per month';
COMMENT ON COLUMN income_entries.month IS 'First day of the month (e.g., 2026-01-01)';

-- ============================================================================
-- TABLE 3: income_amounts
-- Actual income values per source per month (join table)
-- ============================================================================

CREATE TABLE income_amounts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_id UUID NOT NULL REFERENCES income_entries(id) ON DELETE CASCADE,
  source_id UUID NOT NULL REFERENCES income_sources(id) ON DELETE RESTRICT,
  amount NUMERIC(12,2) NOT NULL DEFAULT 0.00,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

  -- One amount per source per entry
  UNIQUE(entry_id, source_id)
);

-- Indexes for lookups
CREATE INDEX idx_income_amounts_entry ON income_amounts(entry_id);
CREATE INDEX idx_income_amounts_source ON income_amounts(source_id);

-- Trigger for updated_at
CREATE TRIGGER income_amounts_updated_at
  BEFORE UPDATE ON income_amounts
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

COMMENT ON TABLE income_amounts IS 'Income values linking entries to sources';
COMMENT ON COLUMN income_amounts.amount IS 'Income amount (can be negative for losses/refunds)';

-- ============================================================================
-- TABLE 4: income_line_items
-- Itemized income records that roll up into income_amounts
-- ============================================================================

CREATE TABLE income_line_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_id UUID NOT NULL REFERENCES income_entries(id) ON DELETE CASCADE,
  source_id UUID NOT NULL REFERENCES income_sources(id) ON DELETE RESTRICT,
  received_date DATE NOT NULL,
  amount NUMERIC(12,2) NOT NULL,
  notes TEXT,
  deleted_at TIMESTAMPTZ,
  -- Provenance for externally-synced rows (e.g. CRM invoices via webhook).
  -- NULL for manual entries. See migration 20260725_create_invoice_income_sync.sql.
  external_source TEXT,
  external_ref TEXT,
  external_type TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

  CONSTRAINT income_line_items_nonzero_amount CHECK (amount <> 0)
);

CREATE INDEX idx_income_line_items_entry ON income_line_items(entry_id, received_date DESC)
  WHERE deleted_at IS NULL;
CREATE INDEX idx_income_line_items_source ON income_line_items(source_id, received_date DESC)
  WHERE deleted_at IS NULL;
CREATE INDEX idx_income_line_items_received_date ON income_line_items(received_date DESC)
  WHERE deleted_at IS NULL;

-- One active row per (source, ref, type); NULL external_ref (manual rows) never collide.
CREATE UNIQUE INDEX idx_income_line_items_external
  ON income_line_items (external_source, external_ref, external_type)
  WHERE deleted_at IS NULL AND external_ref IS NOT NULL;
CREATE INDEX idx_income_line_items_external_ref
  ON income_line_items (external_source, external_ref)
  WHERE external_ref IS NOT NULL;

CREATE TRIGGER income_line_items_updated_at
  BEFORE UPDATE ON income_line_items
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

COMMENT ON TABLE income_line_items IS 'Individual income items that roll up into monthly source totals';
COMMENT ON COLUMN income_line_items.received_date IS 'Date the income was received';
COMMENT ON COLUMN income_line_items.amount IS 'Income item amount (can be negative for refunds or losses)';

CREATE OR REPLACE FUNCTION validate_income_line_item_month()
RETURNS TRIGGER AS $$
DECLARE
  v_month DATE;
BEGIN
  SELECT month INTO v_month
  FROM income_entries
  WHERE id = NEW.entry_id;

  IF v_month IS NULL THEN
    RAISE EXCEPTION 'Income entry % does not exist', NEW.entry_id;
  END IF;

  IF date_trunc('month', NEW.received_date)::date <> v_month THEN
    RAISE EXCEPTION 'Income item date % must fall within income entry month %', NEW.received_date, v_month;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER income_line_items_validate_month
  BEFORE INSERT OR UPDATE OF entry_id, received_date ON income_line_items
  FOR EACH ROW EXECUTE FUNCTION validate_income_line_item_month();

CREATE OR REPLACE FUNCTION recompute_income_amount(
  p_entry_id UUID,
  p_source_id UUID
)
RETURNS VOID AS $$
DECLARE
  v_total NUMERIC(12,2);
BEGIN
  SELECT ROUND(COALESCE(SUM(amount), 0), 2)
  INTO v_total
  FROM income_line_items
  WHERE entry_id = p_entry_id
    AND source_id = p_source_id
    AND deleted_at IS NULL;

  IF v_total = 0 THEN
    DELETE FROM income_amounts
    WHERE entry_id = p_entry_id
      AND source_id = p_source_id;
  ELSE
    INSERT INTO income_amounts (entry_id, source_id, amount)
    VALUES (p_entry_id, p_source_id, v_total)
    ON CONFLICT (entry_id, source_id)
    DO UPDATE SET
      amount = EXCLUDED.amount,
      updated_at = now();
  END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION soft_delete_empty_income_entry(p_entry_id UUID)
RETURNS VOID AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM income_line_items
    WHERE entry_id = p_entry_id
      AND deleted_at IS NULL
  ) THEN
    UPDATE income_entries
    SET deleted_at = now()
    WHERE id = p_entry_id
      AND deleted_at IS NULL;
  END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sync_income_amount_from_line_items()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM recompute_income_amount(NEW.entry_id, NEW.source_id);

    IF NEW.deleted_at IS NOT NULL THEN
      PERFORM soft_delete_empty_income_entry(NEW.entry_id);
    END IF;

    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.entry_id IS DISTINCT FROM NEW.entry_id
       OR OLD.source_id IS DISTINCT FROM NEW.source_id THEN
      PERFORM recompute_income_amount(OLD.entry_id, OLD.source_id);
      PERFORM soft_delete_empty_income_entry(OLD.entry_id);
    END IF;

    PERFORM recompute_income_amount(NEW.entry_id, NEW.source_id);
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM recompute_income_amount(OLD.entry_id, OLD.source_id);
    PERFORM soft_delete_empty_income_entry(OLD.entry_id);
    RETURN OLD;
  END IF;

  RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER income_line_items_sync_amounts
  AFTER INSERT OR UPDATE OR DELETE ON income_line_items
  FOR EACH ROW EXECUTE FUNCTION sync_income_amount_from_line_items();

-- ----------------------------------------------------------------------------
-- webhook_receipts: generic inbound-webhook cursor. One row per
-- (source, external_ref) holding the last event applied, for idempotency +
-- out-of-order guarding. Reusable by any receiver, keyed by source. See
-- migration 20260725_create_invoice_income_sync.sql.
-- ----------------------------------------------------------------------------
CREATE TABLE webhook_receipts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  source TEXT NOT NULL,
  external_ref TEXT NOT NULL,
  last_sequence BIGINT NOT NULL DEFAULT 0,
  last_event_id TEXT,
  last_status TEXT,
  last_synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (source, external_ref)
);

CREATE TRIGGER webhook_receipts_updated_at
  BEFORE UPDATE ON webhook_receipts
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

ALTER TABLE webhook_receipts ENABLE ROW LEVEL SECURITY;

CREATE POLICY webhook_receipts_select ON public.webhook_receipts FOR SELECT TO authenticated USING ((SELECT public.has_permission('income.read')));

-- ============================================================================
-- TABLE 5: expenses
-- Fixed recurring expenses with frequency support
-- ============================================================================

CREATE TABLE expenses (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name VARCHAR(100) NOT NULL,
  amount NUMERIC(10,2) NOT NULL,
  frequency VARCHAR(20) NOT NULL DEFAULT 'monthly'
    CHECK (frequency IN ('weekly', 'monthly', 'quarterly', 'annual')),
  expense_type VARCHAR(20) NOT NULL
    CHECK (expense_type IN ('personal', 'business')),
  category VARCHAR(20)
    CHECK (category IN (
      'housing',
      'transport',
      'utilities',
      'health',
      'entertainment',
      'subscriptions',
      'software',
      'hosting',
      'marketing',
      'fees',
      'services',
      'contractors',
      'payroll',
      'insurance',
      'other'
    )),
  is_active BOOLEAN NOT NULL DEFAULT true,
  effective_date DATE NOT NULL DEFAULT CURRENT_DATE,
  notes TEXT,
  deleted_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Indexes for filtering
CREATE INDEX idx_expenses_type ON expenses(expense_type)
  WHERE deleted_at IS NULL;
CREATE INDEX idx_expenses_category ON expenses(category)
  WHERE deleted_at IS NULL;
CREATE INDEX idx_expenses_active ON expenses(is_active, expense_type)
  WHERE deleted_at IS NULL AND is_active = true;

-- Trigger for updated_at
CREATE TRIGGER expenses_updated_at
  BEFORE UPDATE ON expenses
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

COMMENT ON TABLE expenses IS 'Fixed recurring monthly expenses';
COMMENT ON COLUMN expenses.frequency IS 'Payment frequency: weekly, monthly, quarterly, annual';
COMMENT ON COLUMN expenses.effective_date IS 'Date when this expense started';

-- ============================================================================
-- TABLE 5: expense_history
-- Event-sourced history tracking full lifecycle of expenses
-- ============================================================================

CREATE TABLE expense_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  expense_id UUID NOT NULL REFERENCES expenses(id) ON DELETE CASCADE,
  event_type VARCHAR(20) NOT NULL
    CHECK (event_type IN ('created', 'updated', 'paused', 'activated', 'deleted')),
  amount NUMERIC(10,2) NOT NULL,
  frequency VARCHAR(20) NOT NULL,
  is_active BOOLEAN NOT NULL,
  changed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  notes TEXT,
  deleted_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Index for looking up history by expense (excluding deleted)
CREATE INDEX idx_expense_history_expense ON expense_history(expense_id, changed_at DESC)
  WHERE deleted_at IS NULL;

-- Index for querying by event type
CREATE INDEX idx_expense_history_event_type ON expense_history(expense_id, event_type, changed_at DESC)
  WHERE deleted_at IS NULL;

COMMENT ON TABLE expense_history IS 'Event-sourced history of expense lifecycle changes';
COMMENT ON COLUMN expense_history.event_type IS 'Type of event: created, updated, paused, activated, deleted';
COMMENT ON COLUMN expense_history.is_active IS 'Whether expense was active at this point in time';

-- Function to auto-record expense history events
CREATE OR REPLACE FUNCTION record_expense_history()
RETURNS TRIGGER AS $$
BEGIN
  -- Handle INSERT (new expense created)
  IF TG_OP = 'INSERT' THEN
    INSERT INTO expense_history (expense_id, event_type, amount, frequency, is_active, notes)
    VALUES (NEW.id, 'created', NEW.amount, NEW.frequency, NEW.is_active, 'Expense created');
    RETURN NEW;
  END IF;

  -- Handle UPDATE
  IF TG_OP = 'UPDATE' THEN
    -- Check for soft delete (deleted_at was set)
    IF OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL THEN
      INSERT INTO expense_history (expense_id, event_type, amount, frequency, is_active, notes)
      VALUES (NEW.id, 'deleted', NEW.amount, NEW.frequency, false, 'Expense deleted');
      RETURN NEW;
    END IF;

    -- Check for restore from trash (deleted_at was cleared)
    IF OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL THEN
      INSERT INTO expense_history (expense_id, event_type, amount, frequency, is_active, notes)
      VALUES (NEW.id, 'activated', NEW.amount, NEW.frequency, NEW.is_active, 'Expense restored from trash');
      RETURN NEW;
    END IF;

    -- Check for pause (is_active changed to false)
    IF OLD.is_active = true AND NEW.is_active = false THEN
      INSERT INTO expense_history (expense_id, event_type, amount, frequency, is_active, notes)
      VALUES (NEW.id, 'paused', NEW.amount, NEW.frequency, false, 'Expense paused');
      RETURN NEW;
    END IF;

    -- Check for activate (is_active changed to true)
    IF OLD.is_active = false AND NEW.is_active = true THEN
      INSERT INTO expense_history (expense_id, event_type, amount, frequency, is_active, notes)
      VALUES (NEW.id, 'activated', NEW.amount, NEW.frequency, true, 'Expense activated');
      RETURN NEW;
    END IF;

    -- Check for amount or frequency update
    IF OLD.amount IS DISTINCT FROM NEW.amount OR OLD.frequency IS DISTINCT FROM NEW.frequency THEN
      INSERT INTO expense_history (expense_id, event_type, amount, frequency, is_active, notes)
      VALUES (NEW.id, 'updated', NEW.amount, NEW.frequency, NEW.is_active, 'Amount or frequency updated');
      RETURN NEW;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Triggers for INSERT and UPDATE
CREATE TRIGGER expense_history_on_insert
  AFTER INSERT ON expenses
  FOR EACH ROW EXECUTE FUNCTION record_expense_history();

CREATE TRIGGER expense_history_on_update
  AFTER UPDATE ON expenses
  FOR EACH ROW EXECUTE FUNCTION record_expense_history();

-- ============================================================================
-- TABLE 6: net_worth
-- Separate table for net worth tracking
-- ============================================================================

CREATE TABLE net_worth (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  date DATE NOT NULL UNIQUE,
  amount NUMERIC(14,2) NOT NULL,
  notes TEXT,
  deleted_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Index for date-based queries
CREATE INDEX idx_net_worth_date ON net_worth(date DESC)
  WHERE deleted_at IS NULL;

-- Trigger for updated_at
CREATE TRIGGER net_worth_updated_at
  BEFORE UPDATE ON net_worth
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

COMMENT ON TABLE net_worth IS 'Net worth snapshots over time';

-- ============================================================================
-- ROW LEVEL SECURITY (RLS)
-- ============================================================================

-- Enable RLS on all tables
ALTER TABLE income_sources ENABLE ROW LEVEL SECURITY;
ALTER TABLE income_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE income_amounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE income_line_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE expenses ENABLE ROW LEVEL SECURITY;
ALTER TABLE expense_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE net_worth ENABLE ROW LEVEL SECURITY;

-- Policies: reads need the module's read key, writes its manage key.
-- has_permission() lives in the TEAM ACCESS block below.

CREATE POLICY income_sources_select ON public.income_sources FOR SELECT TO authenticated USING ((SELECT public.has_permission('income.read')));
CREATE POLICY income_sources_insert ON public.income_sources FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_sources_update ON public.income_sources FOR UPDATE TO authenticated USING ((SELECT public.has_permission('income.manage'))) WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_sources_delete ON public.income_sources FOR DELETE TO authenticated USING ((SELECT public.has_permission('income.manage')));

CREATE POLICY income_entries_select ON public.income_entries FOR SELECT TO authenticated USING ((SELECT public.has_permission('income.read')));
CREATE POLICY income_entries_insert ON public.income_entries FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_entries_update ON public.income_entries FOR UPDATE TO authenticated USING ((SELECT public.has_permission('income.manage'))) WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_entries_delete ON public.income_entries FOR DELETE TO authenticated USING ((SELECT public.has_permission('income.manage')));

CREATE POLICY income_amounts_select ON public.income_amounts FOR SELECT TO authenticated USING ((SELECT public.has_permission('income.read')));
CREATE POLICY income_amounts_insert ON public.income_amounts FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_amounts_update ON public.income_amounts FOR UPDATE TO authenticated USING ((SELECT public.has_permission('income.manage'))) WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_amounts_delete ON public.income_amounts FOR DELETE TO authenticated USING ((SELECT public.has_permission('income.manage')));

CREATE POLICY income_line_items_select ON public.income_line_items FOR SELECT TO authenticated USING ((SELECT public.has_permission('income.read')));
CREATE POLICY income_line_items_insert ON public.income_line_items FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_line_items_update ON public.income_line_items FOR UPDATE TO authenticated USING ((SELECT public.has_permission('income.manage'))) WITH CHECK ((SELECT public.has_permission('income.manage')));
CREATE POLICY income_line_items_delete ON public.income_line_items FOR DELETE TO authenticated USING ((SELECT public.has_permission('income.manage')));

CREATE POLICY expenses_select ON public.expenses FOR SELECT TO authenticated USING ((SELECT public.has_permission('expenses.read')));
CREATE POLICY expenses_insert ON public.expenses FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('expenses.manage')));
CREATE POLICY expenses_update ON public.expenses FOR UPDATE TO authenticated USING ((SELECT public.has_permission('expenses.manage'))) WITH CHECK ((SELECT public.has_permission('expenses.manage')));
CREATE POLICY expenses_delete ON public.expenses FOR DELETE TO authenticated USING ((SELECT public.has_permission('expenses.manage')));

CREATE POLICY expense_history_select ON public.expense_history FOR SELECT TO authenticated USING ((SELECT public.has_permission('expenses.read')));
CREATE POLICY expense_history_insert ON public.expense_history FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('expenses.manage')));
CREATE POLICY expense_history_update ON public.expense_history FOR UPDATE TO authenticated USING ((SELECT public.has_permission('expenses.manage'))) WITH CHECK ((SELECT public.has_permission('expenses.manage')));
CREATE POLICY expense_history_delete ON public.expense_history FOR DELETE TO authenticated USING ((SELECT public.has_permission('expenses.manage')));

CREATE POLICY net_worth_select ON public.net_worth FOR SELECT TO authenticated USING ((SELECT public.has_permission('net_worth.read')));
CREATE POLICY net_worth_insert ON public.net_worth FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('net_worth.manage')));
CREATE POLICY net_worth_update ON public.net_worth FOR UPDATE TO authenticated USING ((SELECT public.has_permission('net_worth.manage'))) WITH CHECK ((SELECT public.has_permission('net_worth.manage')));
CREATE POLICY net_worth_delete ON public.net_worth FOR DELETE TO authenticated USING ((SELECT public.has_permission('net_worth.manage')));

-- ============================================================================
-- TABLE 7: tax_estimates
-- Tax Estimator Worksheet - one row per tax year
-- Dynamic line items stored as JSONB arrays.
-- ============================================================================

CREATE TABLE tax_estimates (
  id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  tax_year              INTEGER NOT NULL,
  filing_status         VARCHAR(20) NOT NULL DEFAULT 'single'
                          CHECK (filing_status IN ('single', 'mfj', 'mfs', 'hoh')),
  income_sources        JSONB NOT NULL DEFAULT '[]',
  capital_gains         JSONB NOT NULL DEFAULT '[]',
  payments              JSONB NOT NULL DEFAULT '[]',
  additional_deductions NUMERIC(12,2) NOT NULL DEFAULT 0,
  state                 VARCHAR(2),
  business_type         VARCHAR(20)
                          CHECK (business_type IN ('none', 'sole_prop', 'llc', 's_corp', 'c_corp', 'partnership')),
  tax_classification    VARCHAR(20)
                          CHECK (tax_classification IN ('sole_prop', 'disregarded', 's_corp', 'c_corp', 'partnership')),
  dependents            INTEGER NOT NULL DEFAULT 0,
  other_dependents      INTEGER NOT NULL DEFAULT 0,
  additional_credits    NUMERIC(12,2) NOT NULL DEFAULT 0,
  -- IRC 199A limitation inputs. Above the threshold amount an SSTB loses the
  -- deduction entirely; any other business is capped by the greater of 50% of
  -- its W-2 wages or 25% of wages plus 2.5% of unadjusted property basis.
  is_sstb                 BOOLEAN NOT NULL DEFAULT FALSE,
  business_w2_wages       NUMERIC(12,2) NOT NULL DEFAULT 0,
  business_property_basis NUMERIC(14,2) NOT NULL DEFAULT 0,
  -- Additional standard deduction for the aged and the blind (IRC 63(f)).
  taxpayer_age_65       BOOLEAN NOT NULL DEFAULT FALSE,
  taxpayer_blind        BOOLEAN NOT NULL DEFAULT FALSE,
  spouse_age_65         BOOLEAN NOT NULL DEFAULT FALSE,
  spouse_blind          BOOLEAN NOT NULL DEFAULT FALSE,
  notes                 TEXT,
  deleted_at            TIMESTAMPTZ,
  created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at            TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Index for year lookups (most common query)
CREATE INDEX idx_tax_estimates_year ON tax_estimates(tax_year DESC)
  WHERE deleted_at IS NULL;

-- One live estimate per year. Partial so a soft-deleted year can be re-created;
-- a plain UNIQUE would block it forever since reads filter on deleted_at.
CREATE UNIQUE INDEX idx_tax_estimates_year_unique_active ON tax_estimates(tax_year)
  WHERE deleted_at IS NULL;

-- Trigger for updated_at
CREATE TRIGGER tax_estimates_updated_at
  BEFORE UPDATE ON tax_estimates
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

COMMENT ON TABLE tax_estimates IS 'Tax estimator worksheets, one per tax year';
COMMENT ON COLUMN tax_estimates.filing_status IS 'Filing status: single, mfj, mfs, hoh';
COMMENT ON COLUMN tax_estimates.income_sources IS 'JSON array of {id, name, amount, subject_to_se, income_type, linked_source_id?, linked_amount?, is_unlinked?}';
COMMENT ON COLUMN tax_estimates.state IS '2-letter US state code for state tax calculation';
COMMENT ON COLUMN tax_estimates.business_type IS 'Business structure: none, sole_prop, llc, s_corp, c_corp, partnership';
COMMENT ON COLUMN tax_estimates.tax_classification IS 'How the entity is taxed: sole_prop, disregarded, s_corp, c_corp, partnership';
COMMENT ON COLUMN tax_estimates.dependents IS 'Number of qualifying dependent children';
COMMENT ON COLUMN tax_estimates.capital_gains IS 'JSON array of {id, description, amount, term}';
COMMENT ON COLUMN tax_estimates.payments IS 'JSON array of {id, type, label, amount}';
COMMENT ON COLUMN tax_estimates.additional_deductions IS 'Additional deductions beyond standard/SE/QBI';

-- RLS for tax_estimates
ALTER TABLE tax_estimates ENABLE ROW LEVEL SECURITY;

CREATE POLICY tax_estimates_select ON public.tax_estimates FOR SELECT TO authenticated USING ((SELECT public.has_permission('tax.read')));
CREATE POLICY tax_estimates_insert ON public.tax_estimates FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('tax.manage')));
CREATE POLICY tax_estimates_update ON public.tax_estimates FOR UPDATE TO authenticated USING ((SELECT public.has_permission('tax.manage'))) WITH CHECK ((SELECT public.has_permission('tax.manage')));
CREATE POLICY tax_estimates_delete ON public.tax_estimates FOR DELETE TO authenticated USING ((SELECT public.has_permission('tax.manage')));

-- ============================================================================
-- TRACKER RECORDS ARE NEVER PERMANENTLY DELETED
-- (migration 20261022054752_tracker_never_hard_deleted.sql)
-- Income, expenses, net worth, tax estimates and automations go to Trash
-- (deleted_at) and come back with Restore. DELETE and TRUNCATE are refused
-- for every role. The automations triggers are in automations.sql.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.forbid_tracker_hard_delete()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'Rows in % are never permanently deleted. Move them to Trash instead.', TG_TABLE_NAME
    USING ERRCODE = 'P0001';
END;
$$;

REVOKE ALL ON FUNCTION public.forbid_tracker_hard_delete() FROM PUBLIC, anon;

CREATE TRIGGER forbid_hard_delete BEFORE DELETE ON public.income_sources
  FOR EACH ROW EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_truncate BEFORE TRUNCATE ON public.income_sources
  FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_hard_delete BEFORE DELETE ON public.income_entries
  FOR EACH ROW EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_truncate BEFORE TRUNCATE ON public.income_entries
  FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_hard_delete BEFORE DELETE ON public.expenses
  FOR EACH ROW EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_truncate BEFORE TRUNCATE ON public.expenses
  FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_hard_delete BEFORE DELETE ON public.expense_history
  FOR EACH ROW EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_truncate BEFORE TRUNCATE ON public.expense_history
  FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_hard_delete BEFORE DELETE ON public.net_worth
  FOR EACH ROW EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_truncate BEFORE TRUNCATE ON public.net_worth
  FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_hard_delete BEFORE DELETE ON public.tax_estimates
  FOR EACH ROW EXECUTE FUNCTION public.forbid_tracker_hard_delete();
CREATE TRIGGER forbid_truncate BEFORE TRUNCATE ON public.tax_estimates
  FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_tracker_hard_delete();

-- ============================================================================
-- EMAIL ACCOUNTS
-- Referenced (unconstrained) by organization_config.default_email_account_id.
-- ============================================================================

CREATE TABLE email_accounts (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  label               TEXT NOT NULL,
  host                TEXT NOT NULL,
  port                INTEGER NOT NULL DEFAULT 465,
  secure              BOOLEAN NOT NULL DEFAULT TRUE,
  username            TEXT NOT NULL,
  encrypted_password  TEXT NOT NULL,
  from_name           TEXT NOT NULL,
  from_email          TEXT NOT NULL,
  reply_to            TEXT,
  is_default          BOOLEAN NOT NULL DEFAULT FALSE,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX email_accounts_username_host_unique
  ON email_accounts (LOWER(username), LOWER(host));

CREATE UNIQUE INDEX email_accounts_single_default
  ON email_accounts (is_default) WHERE is_default = TRUE;

CREATE TRIGGER email_accounts_updated_at
  BEFORE UPDATE ON email_accounts
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

ALTER TABLE email_accounts ENABLE ROW LEVEL SECURITY;

CREATE POLICY email_accounts_select ON public.email_accounts FOR SELECT TO authenticated USING ((SELECT public.has_permission('settings.manage')));
CREATE POLICY email_accounts_insert ON public.email_accounts FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('settings.manage')));
CREATE POLICY email_accounts_update ON public.email_accounts FOR UPDATE TO authenticated USING ((SELECT public.has_permission('settings.manage'))) WITH CHECK ((SELECT public.has_permission('settings.manage')));
CREATE POLICY email_accounts_delete ON public.email_accounts FOR DELETE TO authenticated USING ((SELECT public.has_permission('settings.manage')));

-- ============================================================================
-- PAYROLL FEATURE (11 tables)
-- See: supabase/migrations/20260417_payroll_*.sql
-- ============================================================================

-- ----------------------------------------------------------------------------
-- organization_config (singleton)
-- ----------------------------------------------------------------------------

CREATE TABLE organization_config (
  id                         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  legal_name                 VARCHAR(200) NOT NULL,
  fein                       VARCHAR(10)  NOT NULL,
  state_tax_id               VARCHAR(50),
  state_ui_id                VARCHAR(50),
  address                    JSONB NOT NULL DEFAULT '{}',
  signer_name                VARCHAR(200) NOT NULL,
  signer_title               VARCHAR(100),
  phone                      VARCHAR(30),
  email                      VARCHAR(200),
  accountant_email           VARCHAR(200),
  default_email_account_id   VARCHAR(100),
  federal_deposit_schedule   VARCHAR(20) NOT NULL DEFAULT 'monthly'
                               CHECK (federal_deposit_schedule IN ('monthly', 'semiweekly')),
  state_deposit_schedule     VARCHAR(20) NOT NULL DEFAULT 'monthly'
                               CHECK (state_deposit_schedule IN ('quarterly', 'monthly', 'semiweekly')),
  deleted_at                 TIMESTAMPTZ,
  created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at                 TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX organization_config_singleton_idx
  ON organization_config ((1))
  WHERE deleted_at IS NULL;

CREATE TRIGGER organization_config_updated_at
  BEFORE UPDATE ON organization_config
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- ----------------------------------------------------------------------------
-- federal_tax_configs
-- ----------------------------------------------------------------------------

CREATE TABLE federal_tax_configs (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  tax_year        INTEGER NOT NULL,
  brackets        JSONB NOT NULL,
  fica            JSONB NOT NULL,
  futa            JSONB NOT NULL,
  std_deductions  JSONB NOT NULL,
  version_hash    VARCHAR(64) NOT NULL,
  notes           TEXT,
  deleted_at      TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX federal_tax_configs_year_unique
  ON federal_tax_configs(tax_year)
  WHERE deleted_at IS NULL;

CREATE INDEX idx_federal_tax_configs_year
  ON federal_tax_configs(tax_year DESC)
  WHERE deleted_at IS NULL;

CREATE TRIGGER federal_tax_configs_updated_at
  BEFORE UPDATE ON federal_tax_configs
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- ----------------------------------------------------------------------------
-- state_tax_configs
-- ----------------------------------------------------------------------------

CREATE TABLE state_tax_configs (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  state_code          VARCHAR(2) NOT NULL,
  tax_year            INTEGER NOT NULL,
  calculation_method  VARCHAR(30) NOT NULL
                        CHECK (calculation_method IN ('none', 'flat', 'flat_employee_elected', 'progressive', 'custom')),
  config              JSONB NOT NULL DEFAULT '{}',
  sdi_config          JSONB NOT NULL DEFAULT '{}',
  suta_config         JSONB NOT NULL DEFAULT '{}',
  -- Per-deposit-type payment portal metadata (URL, agency, form, steps).
  -- Keyed by deposit_type (state_withholding/state_suta/state_sdi). Drives
  -- the "Pay at [portal]" links in the deposits UI.
  payment_portals     JSONB NOT NULL DEFAULT '{}',
  version_hash        VARCHAR(64) NOT NULL,
  notes               TEXT,
  deleted_at          TIMESTAMPTZ,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX state_tax_configs_state_year_unique
  ON state_tax_configs(state_code, tax_year)
  WHERE deleted_at IS NULL;

CREATE INDEX idx_state_tax_configs_lookup
  ON state_tax_configs(state_code, tax_year DESC)
  WHERE deleted_at IS NULL;

CREATE TRIGGER state_tax_configs_updated_at
  BEFORE UPDATE ON state_tax_configs
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- ----------------------------------------------------------------------------
-- config_change_history
-- ----------------------------------------------------------------------------

CREATE TABLE config_change_history (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  config_type     VARCHAR(30) NOT NULL
                    CHECK (config_type IN ('organization', 'federal', 'state')),
  config_id       UUID NOT NULL,
  changed_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  old_values      JSONB,
  new_values      JSONB,
  change_summary  TEXT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_config_change_history_ref
  ON config_change_history(config_type, config_id, changed_at DESC);

-- ----------------------------------------------------------------------------
-- payroll_employees
-- ----------------------------------------------------------------------------

CREATE TABLE payroll_employees (
  id                     UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  first_name             VARCHAR(100) NOT NULL,
  last_name              VARCHAR(100) NOT NULL,
  email                  VARCHAR(200),
  phone                  VARCHAR(30),
  address                JSONB NOT NULL DEFAULT '{}',
  ssn_encrypted          TEXT,
  ssn_key_version        SMALLINT,
  employment_type        VARCHAR(10) NOT NULL DEFAULT 'w2'
                           CHECK (employment_type IN ('w2', '1099')),
  hire_date              DATE NOT NULL,
  termination_date       DATE,
  status                 VARCHAR(20) NOT NULL DEFAULT 'active'
                           CHECK (status IN ('active', 'terminated')),
  pay_amount             NUMERIC(12,2) NOT NULL,
  pay_frequency          VARCHAR(20) NOT NULL
                           CHECK (pay_frequency IN ('weekly', 'biweekly', 'semimonthly', 'monthly', 'annual')),
  pay_anchor_date        DATE NOT NULL,
  semimonthly_days       JSONB,
  monthly_day            INTEGER
                           CHECK (monthly_day IS NULL OR monthly_day BETWEEN 1 AND 31),
  pay_lag_days           INTEGER NOT NULL DEFAULT 0,
  target_annual_comp     NUMERIC(12,2),
  w4_filing_status       VARCHAR(20) NOT NULL DEFAULT 'single'
                           CHECK (w4_filing_status IN ('single', 'mfj', 'mfs', 'hoh')),
  w4_multiple_jobs       BOOLEAN NOT NULL DEFAULT false,
  w4_exempt              BOOLEAN NOT NULL DEFAULT false,
  w4_dependents_amount   NUMERIC(10,2) NOT NULL DEFAULT 0,
  w4_other_income        NUMERIC(10,2) NOT NULL DEFAULT 0,
  w4_deductions          NUMERIC(10,2) NOT NULL DEFAULT 0,
  w4_extra_withholding   NUMERIC(10,2) NOT NULL DEFAULT 0,
  state_code             VARCHAR(2) NOT NULL,
  state_config           JSONB NOT NULL DEFAULT '{}',
  notes                  TEXT,
  deleted_at             TIMESTAMPTZ,
  created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT payroll_employees_ssn_key_version_chk CHECK (
    (ssn_encrypted IS NULL AND ssn_key_version IS NULL)
    OR (ssn_encrypted IS NOT NULL AND ssn_key_version IS NOT NULL)
  )
);

CREATE INDEX idx_payroll_employees_status
  ON payroll_employees(status, last_name)
  WHERE deleted_at IS NULL;

CREATE INDEX idx_payroll_employees_pay_anchor
  ON payroll_employees(pay_anchor_date)
  WHERE deleted_at IS NULL AND status = 'active';

CREATE INDEX idx_payroll_employees_ssn_key_version
  ON payroll_employees(ssn_key_version)
  WHERE ssn_encrypted IS NOT NULL AND deleted_at IS NULL;

CREATE TRIGGER payroll_employees_updated_at
  BEFORE UPDATE ON payroll_employees
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- ----------------------------------------------------------------------------
-- payroll_runs (ledger)
-- ----------------------------------------------------------------------------

CREATE TABLE payroll_runs (
  id                           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  employee_id                  UUID NOT NULL REFERENCES payroll_employees(id) ON DELETE RESTRICT,
  run_type                     VARCHAR(20) NOT NULL DEFAULT 'regular'
                                 CHECK (run_type IN ('regular', 'off_cycle', 'correction')),
  status                       VARCHAR(20) NOT NULL DEFAULT 'draft'
                                 CHECK (status IN ('draft', 'finalized', 'paid', 'voided')),
  period_start                 DATE NOT NULL,
  period_end                   DATE NOT NULL,
  pay_date                     DATE NOT NULL,
  gross_pay                    NUMERIC(12,2) NOT NULL,
  federal_income_tax           NUMERIC(12,2) NOT NULL DEFAULT 0,
  state_income_tax             NUMERIC(12,2) NOT NULL DEFAULT 0,
  social_security_employee     NUMERIC(12,2) NOT NULL DEFAULT 0,
  medicare_employee            NUMERIC(12,2) NOT NULL DEFAULT 0,
  additional_medicare          NUMERIC(12,2) NOT NULL DEFAULT 0,
  state_disability_employee    NUMERIC(12,2) NOT NULL DEFAULT 0,
  other_withholdings           JSONB NOT NULL DEFAULT '[]',
  net_pay                      NUMERIC(12,2) NOT NULL,
  social_security_employer     NUMERIC(12,2) NOT NULL DEFAULT 0,
  medicare_employer            NUMERIC(12,2) NOT NULL DEFAULT 0,
  futa                         NUMERIC(12,2) NOT NULL DEFAULT 0,
  suta                         NUMERIC(12,2) NOT NULL DEFAULT 0,
  state_disability_employer    NUMERIC(12,2) NOT NULL DEFAULT 0,
  social_security_wages        NUMERIC(12,2) NOT NULL DEFAULT 0,
  medicare_wages               NUMERIC(12,2) NOT NULL DEFAULT 0,
  additional_medicare_wages    NUMERIC(12,2) NOT NULL DEFAULT 0,
  futa_wages                   NUMERIC(12,2) NOT NULL DEFAULT 0,
  suta_wages                   NUMERIC(12,2) NOT NULL DEFAULT 0,
  state_taxable_wages          NUMERIC(12,2) NOT NULL DEFAULT 0,
  ytd_stale                    BOOLEAN NOT NULL DEFAULT FALSE,
  ytd_stale_reason             TEXT,
  employee_snapshot            JSONB,
  federal_config_snapshot      JSONB,
  state_config_snapshot        JSONB,
  organization_snapshot        JSONB,
  finalized_at                 TIMESTAMPTZ,
  paid_at                      TIMESTAMPTZ,
  payment_method               VARCHAR(50),
  payment_reference            VARCHAR(200),
  stub_sent_at                 TIMESTAMPTZ,
  reverses_run_id              UUID REFERENCES payroll_runs(id) ON DELETE RESTRICT,
  void_reason                  TEXT,
  notes                        TEXT,
  deleted_at                   TIMESTAMPTZ,
  created_at                   TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at                   TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT payroll_runs_period_valid CHECK (period_end >= period_start),
  CONSTRAINT payroll_runs_pay_date_valid CHECK (pay_date >= period_end)
);

CREATE INDEX idx_payroll_runs_employee ON payroll_runs(employee_id, pay_date DESC) WHERE deleted_at IS NULL;
CREATE INDEX idx_payroll_runs_pay_date ON payroll_runs(pay_date DESC, status) WHERE deleted_at IS NULL;
CREATE INDEX idx_payroll_runs_status   ON payroll_runs(status, pay_date DESC) WHERE deleted_at IS NULL;
CREATE INDEX idx_payroll_runs_reverses ON payroll_runs(reverses_run_id) WHERE reverses_run_id IS NOT NULL;

-- One non-voided run per (employee, run_type, period). Server actions check
-- this too, but the partial unique index closes the race between SELECT and
-- INSERT and catches any code path that skips the check. Voided and soft-
-- deleted rows are excluded so corrections (void + recreate) still work.
CREATE UNIQUE INDEX idx_payroll_runs_unique_period
  ON payroll_runs(employee_id, run_type, period_start, period_end)
  WHERE deleted_at IS NULL AND status <> 'voided';

CREATE INDEX idx_payroll_runs_ytd_stale
  ON payroll_runs(employee_id, pay_date)
  WHERE ytd_stale = TRUE AND deleted_at IS NULL;

CREATE TRIGGER payroll_runs_updated_at
  BEFORE UPDATE ON payroll_runs
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- ----------------------------------------------------------------------------
-- payroll_run_history (event-sourced audit)
-- ----------------------------------------------------------------------------

CREATE TABLE payroll_run_history (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id       UUID NOT NULL REFERENCES payroll_runs(id) ON DELETE CASCADE,
  event_type   VARCHAR(30) NOT NULL
                 CHECK (event_type IN ('created', 'updated', 'finalized', 'paid', 'voided', 'deleted', 'restored')),
  status       VARCHAR(20) NOT NULL,
  gross_pay    NUMERIC(12,2) NOT NULL,
  net_pay      NUMERIC(12,2) NOT NULL,
  changed_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  notes        TEXT,
  deleted_at   TIMESTAMPTZ,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_payroll_run_history_run
  ON payroll_run_history(run_id, changed_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX idx_payroll_run_history_event
  ON payroll_run_history(run_id, event_type, changed_at DESC)
  WHERE deleted_at IS NULL;

CREATE OR REPLACE FUNCTION record_payroll_run_history()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO payroll_run_history (run_id, event_type, status, gross_pay, net_pay, notes)
    VALUES (NEW.id, 'created', NEW.status, NEW.gross_pay, NEW.net_pay, 'Run created');
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL THEN
      INSERT INTO payroll_run_history (run_id, event_type, status, gross_pay, net_pay, notes)
      VALUES (NEW.id, 'deleted', NEW.status, NEW.gross_pay, NEW.net_pay, 'Run soft-deleted');
      RETURN NEW;
    END IF;

    IF OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL THEN
      INSERT INTO payroll_run_history (run_id, event_type, status, gross_pay, net_pay, notes)
      VALUES (NEW.id, 'restored', NEW.status, NEW.gross_pay, NEW.net_pay, 'Run restored from trash');
      RETURN NEW;
    END IF;

    IF OLD.status IS DISTINCT FROM NEW.status THEN
      IF NEW.status = 'finalized' THEN
        INSERT INTO payroll_run_history (run_id, event_type, status, gross_pay, net_pay, notes)
        VALUES (NEW.id, 'finalized', NEW.status, NEW.gross_pay, NEW.net_pay, 'Run finalized (snapshots taken)');
        RETURN NEW;
      ELSIF NEW.status = 'paid' THEN
        INSERT INTO payroll_run_history (run_id, event_type, status, gross_pay, net_pay, notes)
        VALUES (NEW.id, 'paid', NEW.status, NEW.gross_pay, NEW.net_pay, 'Marked paid');
        RETURN NEW;
      ELSIF NEW.status = 'voided' THEN
        INSERT INTO payroll_run_history (run_id, event_type, status, gross_pay, net_pay, notes)
        VALUES (NEW.id, 'voided', NEW.status, NEW.gross_pay, NEW.net_pay, COALESCE(NEW.void_reason, 'Run voided'));
        RETURN NEW;
      END IF;
    END IF;

    IF OLD.gross_pay IS DISTINCT FROM NEW.gross_pay OR OLD.net_pay IS DISTINCT FROM NEW.net_pay THEN
      INSERT INTO payroll_run_history (run_id, event_type, status, gross_pay, net_pay, notes)
      VALUES (NEW.id, 'updated', NEW.status, NEW.gross_pay, NEW.net_pay, 'Amounts updated');
      RETURN NEW;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER payroll_run_history_on_insert
  AFTER INSERT ON payroll_runs
  FOR EACH ROW EXECUTE FUNCTION record_payroll_run_history();

CREATE TRIGGER payroll_run_history_on_update
  AFTER UPDATE ON payroll_runs
  FOR EACH ROW EXECUTE FUNCTION record_payroll_run_history();

-- ----------------------------------------------------------------------------
-- payroll_tax_deposits
-- ----------------------------------------------------------------------------

CREATE TABLE payroll_tax_deposits (
  id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  deposit_type         VARCHAR(30) NOT NULL
                         CHECK (deposit_type IN ('federal_941', 'federal_940', 'state_withholding', 'state_suta', 'state_sdi')),
  period_start         DATE NOT NULL,
  period_end           DATE NOT NULL,
  due_date             DATE NOT NULL,
  amount               NUMERIC(12,2) NOT NULL,
  status               VARCHAR(20) NOT NULL DEFAULT 'scheduled'
                         CHECK (status IN ('scheduled', 'paid', 'late')),
  paid_at              TIMESTAMPTZ,
  payment_reference    VARCHAR(200),
  included_run_ids     UUID[] NOT NULL DEFAULT '{}',
  notes                TEXT,
  deleted_at           TIMESTAMPTZ,
  created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT payroll_tax_deposits_period_valid CHECK (period_end >= period_start)
);

CREATE INDEX idx_payroll_tax_deposits_due  ON payroll_tax_deposits(due_date, status) WHERE deleted_at IS NULL;
CREATE INDEX idx_payroll_tax_deposits_type ON payroll_tax_deposits(deposit_type, period_end DESC) WHERE deleted_at IS NULL;

-- Only one active scheduled/late deposit per (type, period). Paid rows are
-- excluded: once a bucket is paid, any new liability in the same period
-- opens a new scheduled row for the delta. ON CONFLICT target in the
-- upsert_payroll_tax_deposit_run RPC depends on this exact predicate.
CREATE UNIQUE INDEX payroll_tax_deposits_active_bucket_uidx
  ON payroll_tax_deposits (deposit_type, period_end)
  WHERE status <> 'paid' AND deleted_at IS NULL;

CREATE TRIGGER payroll_tax_deposits_updated_at
  BEFORE UPDATE ON payroll_tax_deposits
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- ----------------------------------------------------------------------------
-- upsert_payroll_tax_deposit_run RPC
-- Atomic upsert: adds p_run_id to the active bucket (creating the row if
-- absent) and re-aggregates amount from every included run. Called by
-- upsertDepositsForRun. Partial unique index above serialises conflicts.
-- Keep the per-type aggregation in sync with
-- lib/payroll/deposits-actions.ts#contributionForBucket.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION upsert_payroll_tax_deposit_run(
  p_deposit_type   TEXT,
  p_period_start   DATE,
  p_period_end     DATE,
  p_due_date       DATE,
  p_run_id         UUID,
  p_notes          TEXT
)
RETURNS UUID
LANGUAGE plpgsql
AS $fn$
BEGIN
  INSERT INTO payroll_tax_deposits (
    deposit_type, period_start, period_end, due_date,
    amount, status, included_run_ids, notes
  )
  VALUES (
    p_deposit_type, p_period_start, p_period_end, p_due_date,
    0, 'scheduled', ARRAY[p_run_id], p_notes
  )
  ON CONFLICT (deposit_type, period_end)
    WHERE status <> 'paid' AND deleted_at IS NULL
  DO UPDATE
    SET included_run_ids = CASE
          WHEN p_run_id = ANY(payroll_tax_deposits.included_run_ids)
            THEN payroll_tax_deposits.included_run_ids
            ELSE array_append(payroll_tax_deposits.included_run_ids, p_run_id)
        END,
        due_date     = EXCLUDED.due_date,
        period_start = EXCLUDED.period_start,
        notes        = COALESCE(EXCLUDED.notes, payroll_tax_deposits.notes);

  UPDATE payroll_tax_deposits d
     SET amount = (
       SELECT ROUND(COALESCE(SUM(
         CASE p_deposit_type
           WHEN 'federal_941' THEN
             r.federal_income_tax
             + r.social_security_employee + r.social_security_employer
             + r.medicare_employee        + r.medicare_employer
             + r.additional_medicare
           WHEN 'state_withholding' THEN r.state_income_tax
           WHEN 'federal_940'       THEN r.futa
           WHEN 'state_suta'        THEN r.suta
           WHEN 'state_sdi'         THEN r.state_disability_employer
           ELSE 0
         END
       ), 0), 2)
         FROM payroll_runs r
        WHERE r.id = ANY(d.included_run_ids)
          AND r.status IN ('finalized', 'paid')
          AND r.deleted_at IS NULL
     )
   WHERE d.deposit_type = p_deposit_type
     AND d.period_end   = p_period_end
     AND d.status <> 'paid'
     AND d.deleted_at IS NULL;

  RETURN (
    SELECT id
      FROM payroll_tax_deposits
     WHERE deposit_type = p_deposit_type
       AND period_end   = p_period_end
       AND status <> 'paid'
       AND deleted_at IS NULL
     LIMIT 1
  );
END;
$fn$;

GRANT EXECUTE ON FUNCTION upsert_payroll_tax_deposit_run(
  TEXT, DATE, DATE, DATE, UUID, TEXT
) TO authenticated;

-- ----------------------------------------------------------------------------
-- payroll_deposit_history (event-sourced audit)
-- Mirrors payroll_run_history. Trigger-driven so every write path (the
-- upsert RPC, mark-paid, soft-delete, aggregation re-compute) is captured
-- without relying on caller discipline.
-- ----------------------------------------------------------------------------

CREATE TABLE payroll_deposit_history (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  deposit_id      UUID NOT NULL REFERENCES payroll_tax_deposits(id) ON DELETE CASCADE,
  event_type      VARCHAR(30) NOT NULL
                    CHECK (event_type IN (
                      'created', 'amount_changed', 'runs_changed', 'paid',
                      'unpaid', 'marked_late', 'note_updated', 'deleted',
                      'restored', 'updated'
                    )),
  status          VARCHAR(20) NOT NULL,
  amount          NUMERIC(12,2) NOT NULL,
  before_snapshot JSONB,
  after_snapshot  JSONB,
  changed_by      UUID,
  changed_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  notes           TEXT,
  deleted_at      TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_payroll_deposit_history_deposit
  ON payroll_deposit_history(deposit_id, changed_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX idx_payroll_deposit_history_event
  ON payroll_deposit_history(deposit_id, event_type, changed_at DESC)
  WHERE deleted_at IS NULL;

-- ----------------------------------------------------------------------------
-- record_payroll_deposit_history() trigger function
-- Selects the first applicable event category per update. Pure no-op
-- updates (only updated_at ticked) are suppressed.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION record_payroll_deposit_history()
RETURNS TRIGGER AS $fn$
DECLARE
  v_event  TEXT;
  v_note   TEXT;
  v_actor  UUID;
  v_before JSONB;
  v_after  JSONB;
BEGIN
  BEGIN
    v_actor := auth.uid();
  EXCEPTION WHEN undefined_function THEN
    v_actor := NULL;
  END;

  IF TG_OP = 'INSERT' THEN
    v_after := ((to_jsonb(NEW) - 'id') - 'created_at') - 'updated_at';
    INSERT INTO payroll_deposit_history (
      deposit_id, event_type, status, amount,
      before_snapshot, after_snapshot, changed_by, notes
    ) VALUES (
      NEW.id, 'created', NEW.status, NEW.amount,
      NULL, v_after, v_actor, 'Deposit created'
    );
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL THEN
      v_event := 'deleted';
      v_note  := 'Deposit soft-deleted';
    ELSIF OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL THEN
      v_event := 'restored';
      v_note  := 'Deposit restored from trash';
    ELSIF OLD.status IS DISTINCT FROM NEW.status THEN
      IF NEW.status = 'paid' THEN
        v_event := 'paid';
        v_note  := 'Marked paid'
                 || COALESCE(' (ref ' || NEW.payment_reference || ')', '');
      ELSIF OLD.status = 'paid' AND NEW.status = 'scheduled' THEN
        v_event := 'unpaid';
        v_note  := 'Reverted to scheduled';
      ELSIF NEW.status = 'late' THEN
        v_event := 'marked_late';
        v_note  := 'Flagged past due';
      ELSE
        v_event := 'updated';
        v_note  := 'Status: ' || OLD.status || ' -> ' || NEW.status;
      END IF;
    ELSIF OLD.included_run_ids IS DISTINCT FROM NEW.included_run_ids THEN
      v_event := 'runs_changed';
      v_note  := 'Included runs: '
               || COALESCE(array_length(OLD.included_run_ids, 1), 0)::text
               || ' -> '
               || COALESCE(array_length(NEW.included_run_ids, 1), 0)::text;
    ELSIF OLD.amount IS DISTINCT FROM NEW.amount THEN
      v_event := 'amount_changed';
      v_note  := 'Amount: ' || OLD.amount::text || ' -> ' || NEW.amount::text;
    ELSIF OLD.notes IS DISTINCT FROM NEW.notes THEN
      v_event := 'note_updated';
      v_note  := 'Notes updated';
    ELSIF OLD.payment_reference IS DISTINCT FROM NEW.payment_reference
       OR OLD.paid_at           IS DISTINCT FROM NEW.paid_at
       OR OLD.due_date          IS DISTINCT FROM NEW.due_date
       OR OLD.period_start      IS DISTINCT FROM NEW.period_start
       OR OLD.period_end        IS DISTINCT FROM NEW.period_end THEN
      v_event := 'updated';
      v_note  := 'Deposit fields updated';
    ELSE
      RETURN NEW;
    END IF;

    v_before := ((to_jsonb(OLD) - 'id') - 'created_at') - 'updated_at';
    v_after  := ((to_jsonb(NEW) - 'id') - 'created_at') - 'updated_at';

    INSERT INTO payroll_deposit_history (
      deposit_id, event_type, status, amount,
      before_snapshot, after_snapshot, changed_by, notes
    ) VALUES (
      NEW.id, v_event, NEW.status, NEW.amount,
      v_before, v_after, v_actor, v_note
    );
  END IF;

  RETURN NEW;
END;
$fn$ LANGUAGE plpgsql;

CREATE TRIGGER payroll_deposit_history_on_insert
  AFTER INSERT ON payroll_tax_deposits
  FOR EACH ROW EXECUTE FUNCTION record_payroll_deposit_history();

CREATE TRIGGER payroll_deposit_history_on_update
  AFTER UPDATE ON payroll_tax_deposits
  FOR EACH ROW EXECUTE FUNCTION record_payroll_deposit_history();

-- ----------------------------------------------------------------------------
-- payroll_forms
-- ----------------------------------------------------------------------------

CREATE TABLE payroll_forms (
  id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  form_type             VARCHAR(30) NOT NULL
                          CHECK (form_type IN ('941', '940', 'w2', 'w3', 'efw2', 'a1_qrt', 'a1_apr', 'other')),
  tax_year              INTEGER NOT NULL,
  quarter               INTEGER CHECK (quarter IS NULL OR quarter BETWEEN 1 AND 4),
  employee_id           UUID REFERENCES payroll_employees(id) ON DELETE RESTRICT,
  status                VARCHAR(20) NOT NULL DEFAULT 'draft'
                          CHECK (status IN ('draft', 'generated', 'filed')),
  form_data             JSONB NOT NULL DEFAULT '{}',
  generated_at          TIMESTAMPTZ,
  filed_at              TIMESTAMPTZ,
  confirmation_number   VARCHAR(100),
  notes                 TEXT,
  deleted_at            TIMESTAMPTZ,
  created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at            TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_payroll_forms_year     ON payroll_forms(tax_year DESC, form_type) WHERE deleted_at IS NULL;
CREATE INDEX idx_payroll_forms_employee ON payroll_forms(employee_id, tax_year DESC) WHERE deleted_at IS NULL AND employee_id IS NOT NULL;
CREATE INDEX idx_payroll_forms_status   ON payroll_forms(status, tax_year DESC) WHERE deleted_at IS NULL;

-- One active form per (form_type, tax_year, quarter, employee_id). Prevents
-- duplicate 941/940/W-2 rows from race conditions in the generate actions.
CREATE UNIQUE INDEX payroll_forms_unique_active
  ON payroll_forms (
    form_type,
    tax_year,
    COALESCE(quarter, 0),
    COALESCE(employee_id, '00000000-0000-0000-0000-000000000000'::uuid)
  )
  WHERE deleted_at IS NULL;

CREATE TRIGGER payroll_forms_updated_at
  BEFORE UPDATE ON payroll_forms
  FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- ----------------------------------------------------------------------------
-- payroll_audit_events (append-only audit trail for sensitive actions)
-- Append-only by RLS: holders of accounting.manage may SELECT and INSERT,
-- nobody may UPDATE or DELETE. See migrations/20260417_create_payroll_and_email.sql
-- for event_type / metadata shape conventions.
-- ----------------------------------------------------------------------------

CREATE TABLE payroll_audit_events (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  actor_user_id   UUID,
  actor_email     TEXT,
  event_type      TEXT NOT NULL,
  target_type     TEXT NOT NULL,
  target_id       TEXT,
  metadata        JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX payroll_audit_events_created_at_idx ON payroll_audit_events (created_at DESC);
CREATE INDEX payroll_audit_events_event_type_idx ON payroll_audit_events (event_type, created_at DESC);
CREATE INDEX payroll_audit_events_target_idx     ON payroll_audit_events (target_type, target_id);
CREATE INDEX payroll_audit_events_actor_idx      ON payroll_audit_events (actor_user_id, created_at DESC);

ALTER TABLE payroll_audit_events ENABLE ROW LEVEL SECURITY;

-- has_permission() lives in the TEAM ACCESS block below.
CREATE POLICY payroll_audit_events_select ON public.payroll_audit_events FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_audit_events_insert ON public.payroll_audit_events FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));

-- ----------------------------------------------------------------------------
-- RLS for the remaining 10 payroll tables
-- Payroll is books data: accounting.manage reads and writes it. The history
-- tables are append-only (select and insert); the history triggers run as
-- the caller and write under the insert policy. has_permission() lives in
-- the TEAM ACCESS block below.
-- ----------------------------------------------------------------------------

ALTER TABLE organization_config     ENABLE ROW LEVEL SECURITY;
ALTER TABLE federal_tax_configs     ENABLE ROW LEVEL SECURITY;
ALTER TABLE state_tax_configs       ENABLE ROW LEVEL SECURITY;
ALTER TABLE config_change_history   ENABLE ROW LEVEL SECURITY;
ALTER TABLE payroll_employees       ENABLE ROW LEVEL SECURITY;
ALTER TABLE payroll_runs            ENABLE ROW LEVEL SECURITY;
ALTER TABLE payroll_run_history     ENABLE ROW LEVEL SECURITY;
ALTER TABLE payroll_tax_deposits    ENABLE ROW LEVEL SECURITY;
ALTER TABLE payroll_deposit_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE payroll_forms           ENABLE ROW LEVEL SECURITY;

CREATE POLICY organization_config_select ON public.organization_config FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY organization_config_insert ON public.organization_config FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY organization_config_update ON public.organization_config FOR UPDATE TO authenticated USING ((SELECT public.has_permission('accounting.manage'))) WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY organization_config_delete ON public.organization_config FOR DELETE TO authenticated USING ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY federal_tax_configs_select ON public.federal_tax_configs FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY federal_tax_configs_insert ON public.federal_tax_configs FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY federal_tax_configs_update ON public.federal_tax_configs FOR UPDATE TO authenticated USING ((SELECT public.has_permission('accounting.manage'))) WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY federal_tax_configs_delete ON public.federal_tax_configs FOR DELETE TO authenticated USING ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY state_tax_configs_select ON public.state_tax_configs FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY state_tax_configs_insert ON public.state_tax_configs FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY state_tax_configs_update ON public.state_tax_configs FOR UPDATE TO authenticated USING ((SELECT public.has_permission('accounting.manage'))) WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY state_tax_configs_delete ON public.state_tax_configs FOR DELETE TO authenticated USING ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY config_change_history_select ON public.config_change_history FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY config_change_history_insert ON public.config_change_history FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY payroll_employees_select ON public.payroll_employees FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_employees_insert ON public.payroll_employees FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_employees_update ON public.payroll_employees FOR UPDATE TO authenticated USING ((SELECT public.has_permission('accounting.manage'))) WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_employees_delete ON public.payroll_employees FOR DELETE TO authenticated USING ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY payroll_runs_select ON public.payroll_runs FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_runs_insert ON public.payroll_runs FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_runs_update ON public.payroll_runs FOR UPDATE TO authenticated USING ((SELECT public.has_permission('accounting.manage'))) WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_runs_delete ON public.payroll_runs FOR DELETE TO authenticated USING ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY payroll_run_history_select ON public.payroll_run_history FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_run_history_insert ON public.payroll_run_history FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY payroll_tax_deposits_select ON public.payroll_tax_deposits FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_tax_deposits_insert ON public.payroll_tax_deposits FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_tax_deposits_update ON public.payroll_tax_deposits FOR UPDATE TO authenticated USING ((SELECT public.has_permission('accounting.manage'))) WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_tax_deposits_delete ON public.payroll_tax_deposits FOR DELETE TO authenticated USING ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY payroll_deposit_history_select ON public.payroll_deposit_history FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_deposit_history_insert ON public.payroll_deposit_history FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));

CREATE POLICY payroll_forms_select ON public.payroll_forms FOR SELECT TO authenticated USING ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_forms_insert ON public.payroll_forms FOR INSERT TO authenticated WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_forms_update ON public.payroll_forms FOR UPDATE TO authenticated USING ((SELECT public.has_permission('accounting.manage'))) WITH CHECK ((SELECT public.has_permission('accounting.manage')));
CREATE POLICY payroll_forms_delete ON public.payroll_forms FOR DELETE TO authenticated USING ((SELECT public.has_permission('accounting.manage')));

-- ============================================================================
-- TEAM ACCESS: team_members, role_permissions, team_member_permissions
-- Who may sign in and what each person may touch. Mirrors the migration of
-- the same name; the isolated accounting fixtures load this region too.
-- ============================================================================

-- ACCOUNTING TEAM BEGIN
CREATE TABLE IF NOT EXISTS public.team_members (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  auth_user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  email TEXT NOT NULL,
  title TEXT,
  role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('owner','admin','member','agent')),
  status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','suspended')),
  suspended_at TIMESTAMPTZ,
  theme_preference TEXT CHECK (theme_preference IN ('light','dark')),
  privacy_hidden BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- Added after the first release, so it sits last like the live table.
  show_net_worth BOOLEAN NOT NULL DEFAULT true
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_team_members_auth_user_id ON public.team_members(auth_user_id) WHERE auth_user_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_team_members_email ON public.team_members(lower(email));

CREATE TABLE IF NOT EXISTS public.role_permissions (
  role TEXT NOT NULL CHECK (role IN ('admin','member','agent')),
  permission_key TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (role, permission_key)
);

CREATE TABLE IF NOT EXISTS public.team_member_permissions (
  member_id UUID NOT NULL REFERENCES public.team_members(id) ON DELETE CASCADE,
  permission_key TEXT NOT NULL,
  effect TEXT NOT NULL CHECK (effect IN ('allow','deny')),
  created_by UUID REFERENCES public.team_members(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (member_id, permission_key)
);
CREATE INDEX IF NOT EXISTS idx_team_member_permissions_member ON public.team_member_permissions(member_id);

ALTER TABLE public.team_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.role_permissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.team_member_permissions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.team_members, public.role_permissions, public.team_member_permissions FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.team_members, public.role_permissions, public.team_member_permissions TO authenticated, service_role;

-- The active member behind the session, or NULL for strangers and suspended accounts.
CREATE OR REPLACE FUNCTION public.current_team_member_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $fn$
 SELECT id FROM public.team_members WHERE auth_user_id = auth.uid() AND status = 'active' LIMIT 1
$fn$;

CREATE OR REPLACE FUNCTION public.current_team_member_role() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $fn$
 SELECT role FROM public.team_members WHERE auth_user_id = auth.uid() AND status = 'active' LIMIT 1
$fn$;

-- Owner: everything. Otherwise the person's own exception decides, and the
-- role default applies when there is none.
CREATE OR REPLACE FUNCTION public.has_permission(p_key text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $fn$
 WITH actor AS (SELECT id, role FROM public.team_members WHERE auth_user_id = auth.uid() AND status = 'active' LIMIT 1)
 SELECT coalesce((SELECT role = 'owner' FROM actor), false)
  OR coalesce(
   (SELECT o.effect = 'allow' FROM public.team_member_permissions o, actor WHERE o.member_id = actor.id AND o.permission_key = p_key),
   EXISTS (SELECT 1 FROM public.role_permissions r, actor WHERE r.role = actor.role AND r.permission_key = p_key)
  )
$fn$;

-- The session's account and resolved permission list, for the layout and the
-- API guard. Suspended members get their row and no permissions; a signed-in
-- person with no row gets NULL.
CREATE OR REPLACE FUNCTION public.my_access() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE m public.team_members; perms jsonb;
BEGIN
 IF auth.uid() IS NULL THEN RETURN NULL; END IF;
 SELECT * INTO m FROM public.team_members WHERE auth_user_id = auth.uid() LIMIT 1;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF m.status <> 'active' THEN perms := '[]'::jsonb;
 ELSIF m.role = 'owner' THEN perms := '["*"]'::jsonb;
 ELSE
  SELECT coalesce(jsonb_agg(k.key ORDER BY k.key), '[]'::jsonb) INTO perms FROM (
   SELECT r.permission_key AS key FROM public.role_permissions r
   WHERE r.role = m.role
    AND NOT EXISTS (SELECT 1 FROM public.team_member_permissions d WHERE d.member_id = m.id AND d.permission_key = r.permission_key AND d.effect = 'deny')
   UNION
   SELECT a.permission_key FROM public.team_member_permissions a WHERE a.member_id = m.id AND a.effect = 'allow'
  ) k;
 END IF;
 RETURN jsonb_build_object('member', to_jsonb(m), 'permissions', perms);
END $fn$;

-- First sign-in claims the workspace. Any later caller without a row is a
-- stranger and is refused, so the client can tell "not a member" from "empty".
CREATE OR REPLACE FUNCTION public.bootstrap_team_owner(p_name text, p_email text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE actor uuid := auth.uid(); m public.team_members;
BEGIN
 IF actor IS NULL THEN RAISE EXCEPTION 'TEAM_FORBIDDEN'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(64219072);
 IF EXISTS (SELECT 1 FROM public.team_members) THEN RAISE EXCEPTION 'TEAM_NOT_MEMBER'; END IF;
 IF length(btrim(coalesce(p_name, ''))) = 0 OR length(btrim(coalesce(p_email, ''))) = 0 THEN RAISE EXCEPTION 'TEAM_INVALID'; END IF;
 PERFORM set_config('team.bootstrap', '1', true);
 INSERT INTO public.team_members(auth_user_id, name, email, role) VALUES (actor, btrim(p_name), lower(btrim(p_email)), 'owner') RETURNING * INTO m;
 PERFORM set_config('team.bootstrap', '', true);
 RETURN to_jsonb(m);
END $fn$;

-- Column-level rules for team_members. Owners may do anything except remove
-- the last active owner. People with team.manage may add members and edit or
-- suspend non-owners. Everyone may edit their own name, title, theme,
-- privacy eye and display preferences.
-- The service role (invite route), the bootstrap function and a direct database
-- session (migrations, the SQL editor) skip the actor rules; the last-owner rule
-- holds for them too.
CREATE OR REPLACE FUNCTION public.team_members_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE actor_id uuid; actor_role text; manager boolean; others integer;
BEGIN
 IF TG_LEVEL = 'STATEMENT' THEN
  PERFORM pg_catalog.pg_advisory_xact_lock(64219072);
  RETURN NULL;
 END IF;
 IF TG_OP <> 'DELETE' THEN
  NEW.email := lower(btrim(NEW.email));
  NEW.name := btrim(NEW.name);
  IF length(NEW.name) = 0 OR length(NEW.email) = 0 THEN RAISE EXCEPTION 'TEAM_INVALID'; END IF;
 END IF;
 IF TG_OP = 'UPDATE' THEN
  NEW.updated_at := now();
  IF NEW.status = 'suspended' AND OLD.status <> 'suspended' THEN NEW.suspended_at := now(); END IF;
  IF NEW.status = 'active' THEN NEW.suspended_at := NULL; END IF;
 END IF;
 IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.role = 'owner' AND OLD.status = 'active'
    AND (TG_OP = 'DELETE' OR NEW.role <> 'owner' OR NEW.status <> 'active') THEN
  SELECT count(*) INTO others FROM public.team_members WHERE role = 'owner' AND status = 'active' AND id <> OLD.id;
  IF others = 0 THEN RAISE EXCEPTION 'TEAM_LAST_OWNER'; END IF;
 END IF;
 IF current_setting('role', true) = 'service_role' OR current_setting('team.bootstrap', true) = '1'
    OR (auth.uid() IS NULL AND coalesce(current_setting('role', true), 'none') NOT IN ('authenticated', 'anon')) THEN
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
 END IF;
 actor_id := public.current_team_member_id();
 actor_role := coalesce(public.current_team_member_role(), '');
 IF actor_role = 'owner' THEN RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END; END IF;
 IF actor_id IS NULL THEN RAISE EXCEPTION 'TEAM_FORBIDDEN'; END IF;
 manager := public.has_permission('team.manage');
 IF TG_OP = 'INSERT' THEN
  IF NOT manager OR NEW.role <> 'member' THEN RAISE EXCEPTION 'TEAM_FORBIDDEN'; END IF;
  RETURN NEW;
 END IF;
 IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'TEAM_FORBIDDEN'; END IF;
 IF OLD.id = actor_id THEN
  IF NEW.auth_user_id IS DISTINCT FROM OLD.auth_user_id OR NEW.email IS DISTINCT FROM OLD.email OR NEW.role IS DISTINCT FROM OLD.role
     OR NEW.status IS DISTINCT FROM OLD.status OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
   RAISE EXCEPTION 'TEAM_FORBIDDEN';
  END IF;
  RETURN NEW;
 END IF;
 IF manager AND OLD.role <> 'owner' THEN
  IF NEW.auth_user_id IS DISTINCT FROM OLD.auth_user_id OR NEW.email IS DISTINCT FROM OLD.email OR NEW.role IS DISTINCT FROM OLD.role
     OR NEW.theme_preference IS DISTINCT FROM OLD.theme_preference OR NEW.privacy_hidden IS DISTINCT FROM OLD.privacy_hidden
     OR NEW.show_net_worth IS DISTINCT FROM OLD.show_net_worth OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
   RAISE EXCEPTION 'TEAM_FORBIDDEN';
  END IF;
  RETURN NEW;
 END IF;
 RAISE EXCEPTION 'TEAM_FORBIDDEN';
END $fn$;

REVOKE ALL ON FUNCTION public.team_members_guard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.current_team_member_id(), public.current_team_member_role(), public.has_permission(text), public.my_access(), public.bootstrap_team_owner(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_team_member_id(), public.current_team_member_role(), public.has_permission(text), public.my_access(), public.bootstrap_team_owner(text, text) TO authenticated, service_role;

CREATE OR REPLACE TRIGGER team_members_lock BEFORE INSERT OR UPDATE OR DELETE ON public.team_members
  FOR EACH STATEMENT EXECUTE FUNCTION public.team_members_guard();
CREATE OR REPLACE TRIGGER team_members_guard BEFORE INSERT OR UPDATE OR DELETE ON public.team_members
  FOR EACH ROW EXECUTE FUNCTION public.team_members_guard();

DROP POLICY IF EXISTS team_members_select ON public.team_members;
DROP POLICY IF EXISTS team_members_insert ON public.team_members;
DROP POLICY IF EXISTS team_members_update ON public.team_members;
DROP POLICY IF EXISTS team_members_delete ON public.team_members;
CREATE POLICY team_members_select ON public.team_members FOR SELECT TO authenticated USING (auth_user_id = auth.uid() OR (SELECT public.has_permission('team.read')));
CREATE POLICY team_members_insert ON public.team_members FOR INSERT TO authenticated WITH CHECK (true);
CREATE POLICY team_members_update ON public.team_members FOR UPDATE TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY team_members_delete ON public.team_members FOR DELETE TO authenticated USING (true);

DROP POLICY IF EXISTS role_permissions_select ON public.role_permissions;
DROP POLICY IF EXISTS role_permissions_owner ON public.role_permissions;
CREATE POLICY role_permissions_select ON public.role_permissions FOR SELECT TO authenticated USING (public.current_team_member_id() IS NOT NULL);
CREATE POLICY role_permissions_owner ON public.role_permissions FOR ALL TO authenticated USING (public.current_team_member_role() = 'owner') WITH CHECK (public.current_team_member_role() = 'owner');

DROP POLICY IF EXISTS team_member_permissions_select ON public.team_member_permissions;
DROP POLICY IF EXISTS team_member_permissions_owner ON public.team_member_permissions;
CREATE POLICY team_member_permissions_select ON public.team_member_permissions FOR SELECT TO authenticated USING (member_id = public.current_team_member_id() OR (SELECT public.has_permission('team.read')));
CREATE POLICY team_member_permissions_owner ON public.team_member_permissions FOR ALL TO authenticated USING (public.current_team_member_role() = 'owner') WITH CHECK (public.current_team_member_role() = 'owner');

INSERT INTO public.role_permissions(role, permission_key) VALUES
  ('admin', 'team.read'), ('admin', 'team.manage'),
  ('admin', 'income.read'), ('admin', 'income.manage'),
  ('admin', 'expenses.read'), ('admin', 'expenses.manage'),
  ('admin', 'net_worth.read'), ('admin', 'net_worth.manage'),
  ('admin', 'tax.read'), ('admin', 'tax.manage'),
  ('admin', 'automations.manage'), ('admin', 'settings.manage'), ('admin', 'accounting.manage'),
  ('admin', 'accounting.read'),
  ('member', 'team.read'), ('member', 'income.read'), ('member', 'expenses.read'),
  ('member', 'net_worth.read'), ('member', 'tax.read'),
  ('agent', 'accounting.read'), ('agent', 'accounting.draft'), ('agent', 'accounting.payroll'), ('agent', 'api.use')
ON CONFLICT DO NOTHING;
-- ACCOUNTING TEAM END

-- ACCOUNTING API BEGIN
-- API keys for the finance API. Same model as the PM app after its phase 0:
-- the server creates and revokes keys, members only read the keys they own
-- (the owner reads all), and the guard holds for every role.
CREATE TABLE IF NOT EXISTS public.api_keys (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 100),
  key_prefix TEXT NOT NULL,
  key_hash TEXT NOT NULL UNIQUE,
  team_member_id UUID REFERENCES public.team_members(id) ON DELETE SET NULL,
  created_by UUID REFERENCES public.team_members(id) ON DELETE SET NULL,
  scopes TEXT[] NOT NULL DEFAULT '{}',
  expires_at TIMESTAMPTZ,
  last_used_at TIMESTAMPTZ,
  disabled_at TIMESTAMPTZ,
  revoked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_api_keys_team_member ON public.api_keys(team_member_id);

-- Fixed one-minute windows per key, counted by api_authorize.
CREATE TABLE IF NOT EXISTS public.api_rate_limits (
  api_key_id UUID NOT NULL REFERENCES public.api_keys(id) ON DELETE CASCADE,
  window_start TIMESTAMPTZ NOT NULL,
  used INTEGER NOT NULL,
  PRIMARY KEY (api_key_id, window_start)
);

-- One row per API request, refusals included, written by the server.
CREATE TABLE IF NOT EXISTS public.api_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  at TIMESTAMPTZ NOT NULL DEFAULT now(),
  api_key_id UUID REFERENCES public.api_keys(id) ON DELETE SET NULL,
  team_member_id UUID REFERENCES public.team_members(id) ON DELETE SET NULL,
  method TEXT NOT NULL,
  path TEXT NOT NULL,
  operation TEXT,
  status INTEGER NOT NULL,
  error_code TEXT,
  duration_ms INTEGER,
  via TEXT NOT NULL DEFAULT 'rest' CHECK (via IN ('rest', 'mcp'))
);
CREATE INDEX IF NOT EXISTS idx_api_requests_at ON public.api_requests(at DESC);
CREATE INDEX IF NOT EXISTS idx_api_requests_key ON public.api_requests(api_key_id, at DESC);

-- One row per change of a key's scopes, written by api_keys_guard. Append only.
CREATE TABLE IF NOT EXISTS public.api_key_changes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  at TIMESTAMPTZ NOT NULL DEFAULT now(),
  api_key_id UUID NOT NULL REFERENCES public.api_keys(id) ON DELETE CASCADE,
  changed_by UUID REFERENCES public.team_members(id) ON DELETE SET NULL,
  scopes_before TEXT[] NOT NULL,
  scopes_after TEXT[] NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_api_key_changes_key ON public.api_key_changes(api_key_id, at DESC);

ALTER TABLE public.api_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.api_rate_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.api_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.api_keys, public.api_rate_limits, public.api_requests FROM PUBLIC, anon, authenticated;
-- Every column but key_hash: the hash never leaves the server.
GRANT SELECT (id, name, key_prefix, team_member_id, created_by, scopes, expires_at, last_used_at, disabled_at, revoked_at, created_at, updated_at) ON public.api_keys TO authenticated;
GRANT SELECT ON public.api_requests TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.api_keys, public.api_rate_limits, public.api_requests TO service_role;
ALTER TABLE public.api_key_changes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.api_key_changes FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.api_key_changes TO authenticated;
GRANT SELECT, INSERT ON public.api_key_changes TO service_role;

DROP POLICY IF EXISTS api_keys_select ON public.api_keys;
CREATE POLICY api_keys_select ON public.api_keys FOR SELECT TO authenticated
  USING (team_member_id = public.current_team_member_id() OR created_by = public.current_team_member_id()
    OR public.current_team_member_role() = 'owner');
DROP POLICY IF EXISTS api_requests_select ON public.api_requests;
CREATE POLICY api_requests_select ON public.api_requests FOR SELECT TO authenticated
  USING (team_member_id = public.current_team_member_id() OR public.current_team_member_role() = 'owner');
DROP POLICY IF EXISTS api_key_changes_select ON public.api_key_changes;
CREATE POLICY api_key_changes_select ON public.api_key_changes FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.api_keys k WHERE k.id = api_key_id
    AND (k.team_member_id = public.current_team_member_id() OR k.created_by = public.current_team_member_id()
      OR public.current_team_member_role() = 'owner')));

-- A revoke is final, the secret and creation time never change, and a key
-- never moves to another member. team_member_id and created_by may still
-- become NULL: their foreign keys are ON DELETE SET NULL, which runs as an
-- UPDATE and fires this trigger. Scopes may change (Edit access) until the
-- key is revoked, and each change is recorded. updated_at is when the key's
-- settings last changed: the last use stamp alone does not move it.
CREATE OR REPLACE FUNCTION public.api_keys_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $fn$
BEGIN
 IF OLD.revoked_at IS NOT NULL AND NEW.revoked_at IS DISTINCT FROM OLD.revoked_at THEN
  RAISE EXCEPTION 'API key % is revoked; a revoke cannot be changed', OLD.id USING ERRCODE = '42501';
 END IF;
 IF NEW.key_hash IS DISTINCT FROM OLD.key_hash OR NEW.key_prefix IS DISTINCT FROM OLD.key_prefix
    OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
  RAISE EXCEPTION 'API key % secret and creation time cannot change', OLD.id USING ERRCODE = '42501';
 END IF;
 IF (NEW.team_member_id IS DISTINCT FROM OLD.team_member_id AND NEW.team_member_id IS NOT NULL)
    OR (NEW.created_by IS DISTINCT FROM OLD.created_by AND NEW.created_by IS NOT NULL) THEN
  RAISE EXCEPTION 'API key % cannot move to another member', OLD.id USING ERRCODE = '42501';
 END IF;
 IF NEW.scopes IS DISTINCT FROM OLD.scopes THEN
  IF OLD.revoked_at IS NOT NULL THEN
   RAISE EXCEPTION 'API key % is revoked; its access cannot change', OLD.id USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.api_key_changes(api_key_id, changed_by, scopes_before, scopes_after)
   VALUES (OLD.id, nullif(current_setting('api.changed_by', true), '')::uuid, OLD.scopes, NEW.scopes);
 END IF;
 IF (to_jsonb(NEW) - 'last_used_at' - 'updated_at') = (to_jsonb(OLD) - 'last_used_at' - 'updated_at') THEN
  NEW.updated_at := OLD.updated_at;
 ELSE
  NEW.updated_at := now();
 END IF;
 RETURN NEW;
END $fn$;
CREATE OR REPLACE TRIGGER api_keys_guard BEFORE UPDATE ON public.api_keys
  FOR EACH ROW EXECUTE FUNCTION public.api_keys_guard();

-- Replaces a key's scopes for the server (Settings > API > Edit access).
-- p_expected_updated_at is the updated_at the editor saw; anything else is
-- API_KEY_CHANGED. The same set in another order is not a change. Answers
-- with the key, every column but key_hash.
CREATE OR REPLACE FUNCTION public.api_key_set_scopes(p_key uuid, p_scopes jsonb, p_expected_updated_at timestamptz, p_actor uuid) RETURNS jsonb LANGUAGE plpgsql SET search_path = '' AS $fn$
DECLARE k public.api_keys; next_scopes text[];
BEGIN
 IF jsonb_typeof(p_scopes) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'API_KEY_SCOPES_EMPTY'; END IF;
 SELECT coalesce(array_agg(s ORDER BY n), '{}') INTO next_scopes
  FROM (SELECT s, min(n) n FROM jsonb_array_elements_text(p_scopes) WITH ORDINALITY AS e(s, n) GROUP BY s) d;
 IF cardinality(next_scopes) = 0 THEN RAISE EXCEPTION 'API_KEY_SCOPES_EMPTY'; END IF;
 SELECT * INTO k FROM public.api_keys WHERE id = p_key FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'API_KEY_NOT_FOUND'; END IF;
 IF k.revoked_at IS NOT NULL THEN RAISE EXCEPTION 'API_KEY_REVOKED'; END IF;
 IF k.expires_at IS NOT NULL AND k.expires_at <= now() THEN RAISE EXCEPTION 'API_KEY_EXPIRED'; END IF;
 IF p_expected_updated_at IS NULL OR k.updated_at <> p_expected_updated_at THEN RAISE EXCEPTION 'API_KEY_CHANGED'; END IF;
 IF (SELECT array_agg(s ORDER BY s) FROM unnest(k.scopes) s) IS DISTINCT FROM (SELECT array_agg(s ORDER BY s) FROM unnest(next_scopes) s) THEN
  PERFORM set_config('api.changed_by', coalesce(p_actor::text, ''), true);
  UPDATE public.api_keys SET scopes = next_scopes WHERE id = p_key RETURNING * INTO k;
  PERFORM set_config('api.changed_by', '', true);
 END IF;
 RETURN to_jsonb(k) - 'key_hash';
END $fn$;

-- Checks a key and acts as its member for the rest of this transaction only:
-- auth.uid() reads request.jwt.claim.sub first, so every books check, policy
-- and has_permission() then sees the member, exactly as for their browser
-- session. Both locks must hold: the scope is on the key AND the member holds
-- the permission, plus api.use. accounting.actor_kind 'api' keeps the feed
-- worker's service_role bypass closed. Raises API_* codes the server maps to
-- HTTP statuses.
CREATE OR REPLACE FUNCTION public.api_act(p_key_hash text, p_permission text) RETURNS public.api_keys LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE k public.api_keys; m public.team_members;
BEGIN
 SELECT * INTO k FROM public.api_keys WHERE key_hash = p_key_hash;
 IF NOT FOUND OR k.revoked_at IS NOT NULL THEN RAISE EXCEPTION 'API_KEY_INVALID'; END IF;
 IF k.disabled_at IS NOT NULL THEN RAISE EXCEPTION 'API_KEY_DISABLED'; END IF;
 IF k.expires_at IS NOT NULL AND k.expires_at <= now() THEN RAISE EXCEPTION 'API_KEY_EXPIRED'; END IF;
 SELECT * INTO m FROM public.team_members WHERE id = k.team_member_id;
 IF NOT FOUND OR m.status <> 'active' OR m.auth_user_id IS NULL THEN RAISE EXCEPTION 'API_MEMBER_INACTIVE'; END IF;
 PERFORM set_config('request.jwt.claim.sub', m.auth_user_id::text, true);
 PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', m.auth_user_id, 'role', 'authenticated')::text, true);
 PERFORM set_config('accounting.actor_kind', 'api', true);
 PERFORM set_config('api.key_id', k.id::text, true);
 IF NOT public.has_permission('api.use') THEN RAISE EXCEPTION 'API_MEMBER_NO_API'; END IF;
 IF NOT (p_permission = ANY (k.scopes)) THEN RAISE EXCEPTION 'API_SCOPE_MISSING'; END IF;
 IF NOT public.has_permission(p_permission) THEN RAISE EXCEPTION 'API_MEMBER_PERMISSION_MISSING'; END IF;
 RETURN k;
END $fn$;

-- Once per HTTP request: api_act, then the rate limit (120 a minute per key;
-- a refused call rolls its count back) and last use.
CREATE OR REPLACE FUNCTION public.api_authorize(p_key_hash text, p_permission text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE k public.api_keys; n integer; w timestamptz := date_trunc('minute', now());
BEGIN
 k := public.api_act(p_key_hash, p_permission);
 INSERT INTO public.api_rate_limits AS r (api_key_id, window_start, used) VALUES (k.id, w, 1)
  ON CONFLICT (api_key_id, window_start) DO UPDATE SET used = r.used + 1
  RETURNING r.used INTO n;
 IF n > 120 THEN RAISE EXCEPTION 'API_RATE_LIMITED'; END IF;
 DELETE FROM public.api_rate_limits WHERE api_key_id = k.id AND window_start < w - interval '1 hour';
 UPDATE public.api_keys SET last_used_at = now() WHERE id = k.id;
 RETURN jsonb_build_object('key_id', k.id, 'member_id', k.team_member_id, 'limit', 120,
  'remaining', 120 - n, 'reset_at', w + interval '1 minute');
END $fn$;

-- The books reads the API may make, each as the key's member. The permission
-- is decided here, not by the caller, and anything not listed is refused:
-- no commands, no worker functions, no evidence or settings views, and not
-- bank_review, whose rows carry the provider's raw payload.
CREATE OR REPLACE FUNCTION public.api_accounting(p_key_hash text, p_name text, p_args jsonb DEFAULT '{}'::jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE a jsonb := coalesce(p_args, '{}'::jsonb); result jsonb;
BEGIN
 IF p_name IS NULL OR p_name NOT IN ('workspace', 'transactions', 'entry_detail', 'report', 'report_lines', 'ledger', 'revision', 'payees', 'rules', 'reconciliation', 'attention', 'breakdown', 'recurring', 'support_report') THEN
  RAISE EXCEPTION 'API_OPERATION_NOT_ALLOWED';
 END IF;
 IF p_name = 'support_report' THEN
  -- Payroll register, contractor worksheet and tax workpapers are owner-only reads. A key with accounting.payroll
  -- reaches them here only: the transaction turns read only first, so nothing after this can write, and
  -- require_owner and require_reader accept the key only while it is read only and the flag is set.
  PERFORM public.api_act(p_key_hash, 'accounting.payroll');
  PERFORM set_config('transaction_read_only', 'on', true);
  PERFORM set_config('api.command', 'payroll_read', true);
  result := accounting.support_report(coalesce(a->'params', '{}'::jsonb));
  IF result->>'report_id' = 'contractor-worksheet' THEN
   result := result || jsonb_build_object('threshold_cents', accounting.contractor_report(extract(year FROM (a->'params'->>'to')::date)::integer, (a->'params'->>'to')::date)->'threshold_cents');
  END IF;
  PERFORM set_config('api.command', '', true);
  RETURN result;
 END IF;
 PERFORM public.api_act(p_key_hash, 'accounting.read');
 RETURN CASE p_name
  WHEN 'workspace' THEN accounting.workspace((a->>'from_date')::date, (a->>'to_date')::date, coalesce(a->>'mode', 'posted'))
  WHEN 'transactions' THEN accounting.transactions(coalesce(a->'filter', '{}'::jsonb), coalesce(a->'page', '{}'::jsonb))
  WHEN 'entry_detail' THEN accounting.entry_detail((a->>'entry')::uuid)
  WHEN 'report' THEN accounting.report(a->>'kind', coalesce(a->'params', '{}'::jsonb))
  WHEN 'report_lines' THEN accounting.report_lines(a->>'kind', coalesce(a->'params', '{}'::jsonb), (a->>'account')::uuid)
  WHEN 'ledger' THEN accounting.ledger((a->>'account')::uuid, (a->>'from_date')::date, (a->>'to_date')::date)
  -- The counter, plus what the agent can act on (accounting.work_signal), so a poll can tell new work from a sync.
  WHEN 'revision' THEN jsonb_build_object('revision', accounting.revision()) || accounting.work_signal()
  WHEN 'payees' THEN jsonb_build_object('payees', accounting.payees_list())
  WHEN 'rules' THEN jsonb_build_object('rules', accounting.rules_list())
  WHEN 'reconciliation' THEN accounting.reconciliation_status(coalesce(a->'params', '{}'::jsonb))
  WHEN 'attention' THEN accounting.attention(coalesce(a->'params', '{}'::jsonb))
  WHEN 'breakdown' THEN accounting.breakdown(coalesce(a->'params', '{}'::jsonb))
  WHEN 'recurring' THEN accounting.recurring(coalesce(a->'params', '{}'::jsonb))
 END;
END $fn$;

REVOKE ALL ON FUNCTION public.api_keys_guard(), public.api_act(text, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.api_authorize(text, text), public.api_accounting(text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.api_authorize(text, text), public.api_accounting(text, text, jsonb) TO service_role;

-- Who a key acts as and which of its scopes still work, for the MCP server's
-- tool list: the key checks of api_act, then the member's live scopes, with
-- the same API_* codes. Changes nothing and is not rate limited; every tool
-- call is still authorized by api_authorize.
CREATE OR REPLACE FUNCTION public.api_key_profile(p_key_hash text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE k public.api_keys; m public.team_members;
BEGIN
 SELECT * INTO k FROM public.api_keys WHERE key_hash = p_key_hash;
 IF NOT FOUND OR k.revoked_at IS NOT NULL THEN RAISE EXCEPTION 'API_KEY_INVALID'; END IF;
 IF k.disabled_at IS NOT NULL THEN RAISE EXCEPTION 'API_KEY_DISABLED'; END IF;
 IF k.expires_at IS NOT NULL AND k.expires_at <= now() THEN RAISE EXCEPTION 'API_KEY_EXPIRED'; END IF;
 SELECT * INTO m FROM public.team_members WHERE id = k.team_member_id;
 IF NOT FOUND OR m.status <> 'active' OR m.auth_user_id IS NULL THEN RAISE EXCEPTION 'API_MEMBER_INACTIVE'; END IF;
 PERFORM set_config('request.jwt.claim.sub', m.auth_user_id::text, true);
 PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', m.auth_user_id, 'role', 'authenticated')::text, true);
 IF NOT public.has_permission('api.use') THEN RAISE EXCEPTION 'API_MEMBER_NO_API'; END IF;
 RETURN jsonb_build_object(
  'key_id', k.id,
  'member_id', m.id,
  'member_name', m.name,
  'role', m.role,
  'expires_at', k.expires_at,
  'scopes', coalesce((SELECT jsonb_agg(s ORDER BY s) FROM unnest(k.scopes) s WHERE public.has_permission(s)), '[]'::jsonb));
END $fn$;

REVOKE ALL ON FUNCTION public.api_key_profile(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.api_key_profile(text) TO service_role;
REVOKE ALL ON FUNCTION public.api_key_set_scopes(uuid, jsonb, timestamptz, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.api_key_set_scopes(uuid, jsonb, timestamptz, uuid) TO service_role;

-- Idempotency for API creates: the first answer per key and Idempotency-Key
-- is stored and replayed on a retry, and a different request under the same
-- key is refused. Each claim carries a token, so only the request holding the
-- claim can finish or release it. Rows older than 7 days are cleared as new
-- ones arrive.
CREATE TABLE IF NOT EXISTS public.api_idempotency (
  api_key_id UUID NOT NULL REFERENCES public.api_keys(id) ON DELETE CASCADE,
  idempotency_key UUID NOT NULL,
  request_hash TEXT NOT NULL,
  claim_token UUID,
  status INTEGER,
  response JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (api_key_id, idempotency_key)
);
ALTER TABLE public.api_idempotency ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.api_idempotency FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.api_idempotency TO service_role;

CREATE OR REPLACE FUNCTION public.api_idempotency_claim(p_key_hash text, p_idempotency_key uuid, p_request_hash text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE k uuid; r public.api_idempotency; token uuid := gen_random_uuid();
BEGIN
 SELECT id INTO k FROM public.api_keys WHERE key_hash = p_key_hash AND revoked_at IS NULL;
 IF k IS NULL THEN RAISE EXCEPTION 'API_KEY_INVALID'; END IF;
 DELETE FROM public.api_idempotency WHERE api_key_id = k AND created_at < now() - interval '7 days';
 INSERT INTO public.api_idempotency(api_key_id, idempotency_key, request_hash, claim_token) VALUES (k, p_idempotency_key, p_request_hash, token)
  ON CONFLICT DO NOTHING;
 IF FOUND THEN RETURN jsonb_build_object('state', 'new', 'token', token); END IF;
 SELECT * INTO r FROM public.api_idempotency WHERE api_key_id = k AND idempotency_key = p_idempotency_key FOR UPDATE;
 IF r.request_hash <> p_request_hash THEN RETURN jsonb_build_object('state', 'conflict'); END IF;
 IF r.status IS NULL THEN
  -- A claim left by a request that died is taken over after 15 minutes, far
  -- past any request's run time, so two requests never run for one key.
  IF r.created_at < now() - interval '15 minutes' THEN
   UPDATE public.api_idempotency SET created_at = now(), claim_token = token WHERE api_key_id = k AND idempotency_key = p_idempotency_key;
   RETURN jsonb_build_object('state', 'new', 'token', token);
  END IF;
  RETURN jsonb_build_object('state', 'busy');
 END IF;
 RETURN jsonb_build_object('state', 'replay', 'status', r.status, 'response', r.response);
END $fn$;

CREATE OR REPLACE FUNCTION public.api_idempotency_finish(p_key_hash text, p_idempotency_key uuid, p_token uuid, p_status integer, p_response jsonb) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
BEGIN
 UPDATE public.api_idempotency i SET status = p_status, response = p_response
 FROM public.api_keys k
 WHERE k.key_hash = p_key_hash AND i.api_key_id = k.id AND i.idempotency_key = p_idempotency_key AND i.claim_token = p_token;
END $fn$;

CREATE OR REPLACE FUNCTION public.api_idempotency_release(p_key_hash text, p_idempotency_key uuid, p_token uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
BEGIN
 DELETE FROM public.api_idempotency i USING public.api_keys k
 WHERE k.key_hash = p_key_hash AND i.api_key_id = k.id AND i.idempotency_key = p_idempotency_key
  AND i.status IS NULL AND i.claim_token = p_token;
END $fn$;

-- References an agent may make: a live payee, and an open account of the
-- right kind. Categories are any account that is not bank, card or cash;
-- bank accounts are exactly those.
CREATE OR REPLACE FUNCTION public.api_books_ref(p_kind text, p_id text) RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE v uuid;
BEGIN
 IF p_id IS NULL THEN RETURN NULL; END IF;
 BEGIN
  v := p_id::uuid;
 EXCEPTION WHEN invalid_text_representation THEN
  RAISE EXCEPTION 'API_INVALID_INPUT';
 END;
 IF p_kind = 'payee' AND NOT EXISTS (SELECT 1 FROM accounting.parties WHERE id = v AND NOT is_archived) THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
 IF p_kind = 'category' AND NOT EXISTS (SELECT 1 FROM accounting.accounts WHERE id = v AND NOT is_archived AND subtype NOT IN ('bank', 'card', 'cash')) THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
 IF p_kind = 'bank' AND NOT EXISTS (SELECT 1 FROM accounting.accounts WHERE id = v AND NOT is_archived AND subtype IN ('bank', 'card', 'cash')) THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
 RETURN v;
END $fn$;

-- What categorizing a transaction to an account means for its kind, the
-- rule the Transactions screen uses (categoryKind in categories.ts): owner
-- equity is owner; income on money out and expense on money in are refunds;
-- loans and fixed assets keep their own kind.
CREATE OR REPLACE FUNCTION public.api_category_kind(p_entry uuid, p_category uuid) RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE money_in boolean; category_type text; category_subtype text;
BEGIN
 SELECT coalesce(sum(l.amount_cents), 0) > 0 INTO money_in FROM accounting.journal_lines l JOIN accounting.accounts acc ON acc.id = l.account_id
  WHERE l.entry_id = p_entry AND acc.subtype IN ('bank', 'card', 'cash');
 SELECT type, subtype INTO category_type, category_subtype FROM accounting.accounts WHERE id = p_category;
 IF NOT FOUND THEN RETURN NULL; END IF;
 RETURN CASE
  WHEN category_subtype = 'owner_equity' THEN 'owner'
  WHEN category_type = 'income' THEN CASE WHEN money_in THEN 'income' ELSE 'refund' END
  WHEN category_type = 'expense' THEN CASE WHEN money_in THEN 'refund' ELSE 'expense' END
  WHEN category_subtype = 'loan' THEN 'loan'
  WHEN category_subtype = 'fixed_asset' THEN 'asset'
  WHEN money_in THEN 'income' ELSE 'expense' END;
END $fn$;

REVOKE ALL ON FUNCTION public.api_category_kind(uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;

-- The duplicate guard for contacts the API adds or renames. The same name key
-- (case, punctuation and legal suffixes ignored) is the same contact, archived
-- or not: API_CONTACT_DUPLICATE names it so the caller uses that one. A key
-- that holds the other as whole words ("Google" and "Google Workspace") may
-- be the same: API_CONTACT_POSSIBLE_DUPLICATE lists the candidates, unless the
-- call names every one of them in not_duplicate_of after looking at them.
-- The details ride in the message as JSON after the code.
CREATE OR REPLACE FUNCTION public.api_contact_check(p_name text, p_self uuid, p_not_duplicate_of jsonb) RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE nk text := accounting.contact_name_key(p_name); existing jsonb; candidates jsonb; cleared jsonb := CASE WHEN jsonb_typeof(p_not_duplicate_of) = 'array' THEN p_not_duplicate_of ELSE '[]'::jsonb END;
BEGIN
 IF nk IS NULL THEN RETURN; END IF;
 SELECT jsonb_build_object('id', p.id, 'name', p.name, 'roles', to_jsonb(p.roles), 'review_status', p.review_status, 'is_archived', p.is_archived) INTO existing
  FROM accounting.parties p WHERE p.name_key = nk AND p.id IS DISTINCT FROM p_self;
 IF existing IS NOT NULL THEN RAISE EXCEPTION 'API_CONTACT_DUPLICATE %', jsonb_build_object('existing', existing); END IF;
 IF length(nk) < 3 THEN RETURN; END IF;
 SELECT jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'roles', to_jsonb(p.roles), 'review_status', p.review_status, 'is_archived', p.is_archived) ORDER BY p.name, p.id) INTO candidates
  FROM accounting.parties p
  WHERE p.id IS DISTINCT FROM p_self AND length(p.name_key) >= 3
   AND (position(' ' || nk || ' ' IN ' ' || p.name_key || ' ') > 0 OR position(' ' || p.name_key || ' ' IN ' ' || nk || ' ') > 0);
 IF candidates IS NOT NULL AND EXISTS (SELECT 1 FROM jsonb_array_elements(candidates) AS c(candidate)
    WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(cleared) AS s(value) WHERE lower(s.value) = c.candidate->>'id')) THEN
  RAISE EXCEPTION 'API_CONTACT_POSSIBLE_DUPLICATE %', jsonb_build_object('candidates', candidates);
 END IF;
END $fn$;

-- Books writes from the API, drafts only. Each operation builds its command
-- from scratch (nothing the caller sends is forwarded as is) and runs it
-- through accounting.operate as the key's member, so every books rule,
-- version check and receipt applies. Rules made here are always disabled:
-- the owner switches them on, so an agent cannot steer imports or outrank the
-- owner's rules. Contacts made here are suggestions the owner approves, and
-- only a suggestion can change. Assigning a contact fills a blank contact on
-- a transaction, posted or not, in an open month, and touches nothing else.
-- Then, independently of the allowlist, the command's own audit rows are
-- checked: if anything left draft, a posted entry changed beyond that blank
-- contact, a rule could auto-post or run, a period left open, an existing
-- rule, alias or confirmed contact was changed, the whole command rolls back
-- with API_DRAFTS_ONLY.
CREATE OR REPLACE FUNCTION public.api_books_command(p_key_hash text, p_operation text, p_key uuid, p_args jsonb DEFAULT '{}'::jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
 a jsonb := coalesce(p_args, '{}'::jsonb);
 kinds text[] := ARRAY['manual', 'income', 'expense', 'refund', 'owner', 'loan', 'asset'];
 keys uuid[] := ARRAY[]::uuid[];
 cmd jsonb; result jsonb; results jsonb := '[]'::jsonb; item jsonb; i integer := 0; k uuid; bad text;
 current_status text; current_kind text; current_payee uuid; cash_sign integer;
 lines jsonb; splits jsonb; conditions jsonb; actions jsonb; matcher text;
 -- Records, not table row types: this block is created before the accounting schema.
 contact record; contact_id uuid; e record; descriptor text; alias_owner jsonb;
 remembered jsonb := '[]'::jsonb; already jsonb := '[]'::jsonb; skipped jsonb := '[]'::jsonb;
 -- missed.create: a bank, card or cash movement the feed missed.
 bank_id uuid; category_id uuid; amount bigint; missed_date date; missed_id uuid; missed_kind text; gap bigint; recon jsonb; candidate jsonb; agent text; zone text;
BEGIN
 IF p_operation IS NULL OR p_operation NOT IN ('draft.create', 'draft.update', 'categorize', 'split', 'categorize.bulk', 'rule.create', 'contact.create', 'contact.update', 'contact.assign', 'missed.create') THEN
  RAISE EXCEPTION 'API_COMMAND_NOT_ALLOWED';
 END IF;
 IF p_key IS NULL THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
 PERFORM public.api_act(p_key_hash, 'accounting.draft');
 PERFORM set_config('api.command', 'drafts', true);
 IF a ? 'lines' THEN
  SELECT jsonb_agg(jsonb_build_object('account_id', l->>'account_id', 'amount_cents', l->>'amount_cents', 'memo', coalesce(l->>'memo', '')) ORDER BY n)
   INTO lines FROM jsonb_array_elements(a->'lines') WITH ORDINALITY AS t(l, n);
 END IF;

 IF p_operation IN ('draft.create', 'draft.update') THEN
  IF a ? 'kind' AND jsonb_typeof(a->'kind') <> 'null' AND NOT ((a->>'kind') = ANY (kinds)) THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
  IF a ? 'payee_id' THEN PERFORM public.api_books_ref('payee', a->>'payee_id'); END IF;
  IF p_operation = 'draft.update' THEN
   SELECT status, kind, payee_id INTO current_status, current_kind, current_payee FROM accounting.journal_entries WHERE id = (a->>'id')::uuid;
   IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
   IF current_status <> 'draft' THEN RAISE EXCEPTION 'ACCT_POSTED_IMMUTABLE'; END IF;
   -- A bank or card transaction is categorized or split, never rewritten.
   IF EXISTS (SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts acc ON acc.id = l.account_id
      WHERE l.entry_id = (a->>'id')::uuid AND acc.subtype IN ('bank', 'card', 'cash')) THEN RAISE EXCEPTION 'API_DRAFTS_NO_CASH'; END IF;
  END IF;
  -- Journal entries from the API are adjustments. Bank, card and cash
  -- movements come only from the feeds and imports.
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(lines, '[]'::jsonb)) AS t(l) JOIN accounting.accounts acc ON acc.id = (l->>'account_id')::uuid
     WHERE acc.subtype IN ('bank', 'card', 'cash')) THEN RAISE EXCEPTION 'API_DRAFTS_NO_CASH'; END IF;
  -- An update keeps the kind and payee the caller leaves out.
  cmd := jsonb_build_object('type', 'draft.save',
   'id', CASE WHEN p_operation = 'draft.create' THEN md5('draft:' || p_key::text)::uuid ELSE (a->>'id')::uuid END,
   'expected_version', CASE WHEN p_operation = 'draft.create' THEN 0 ELSE (a->>'expected_version')::integer END,
   'entry_date', a->>'entry_date', 'memo', a->>'memo', 'lines', coalesce(lines, '[]'::jsonb),
   'kind', CASE WHEN a ? 'kind' AND jsonb_typeof(a->'kind') <> 'null' THEN a->>'kind' ELSE coalesce(current_kind, 'manual') END,
   'payee_id', CASE WHEN a ? 'payee_id' THEN a->'payee_id' ELSE to_jsonb(current_payee) END);
  IF p_operation = 'draft.create' THEN cmd := cmd || jsonb_build_object('origin', 'manual'); END IF;
 ELSIF p_operation = 'categorize' THEN
  PERFORM public.api_books_ref('category', a->>'account_id');
  IF a ? 'payee_id' THEN PERFORM public.api_books_ref('payee', a->>'payee_id'); END IF;
  -- The category sets the kind, as the Transactions screen does.
  cmd := jsonb_strip_nulls(jsonb_build_object('type', 'entry.categorize', 'id', (a->>'id')::uuid,
   'expected_version', (a->>'expected_version')::integer, 'account_id', (a->>'account_id')::uuid,
   'kind', public.api_category_kind((a->>'id')::uuid, (a->>'account_id')::uuid),
   'payee_id', a->'payee_id', 'memo', a->'memo')) || jsonb_build_object('remember', false);
 ELSIF p_operation = 'split' THEN
  IF a ? 'payee_id' THEN PERFORM public.api_books_ref('payee', a->>'payee_id'); END IF;
  -- Callers send amounts as positive cents. Category lines take the opposite
  -- sign of the bank line, so a deposit's amounts are flipped here.
  SELECT sign(sum(l.amount_cents)) INTO cash_sign FROM accounting.journal_lines l JOIN accounting.accounts acc ON acc.id = l.account_id
   WHERE l.entry_id = (a->>'id')::uuid AND acc.subtype IN ('bank', 'card', 'cash');
  SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object('account_id', public.api_books_ref('category', s->>'account_id'),
    'amount_cents', CASE WHEN s ? 'amount_cents' AND coalesce(cash_sign, 0) > 0 THEN to_jsonb((-((s->>'amount_cents')::bigint))::text) ELSE s->'amount_cents' END,
    'share_bps', s->'share_bps')) ORDER BY n)
   INTO splits FROM jsonb_array_elements(a->'splits') WITH ORDINALITY AS t(s, n);
  cmd := jsonb_strip_nulls(jsonb_build_object('type', 'entry.split', 'id', (a->>'id')::uuid,
   'expected_version', (a->>'expected_version')::integer, 'splits', splits, 'payee_id', a->'payee_id', 'memo', a->'memo'));
 ELSIF p_operation = 'rule.create' THEN
  -- Conditions and actions are rebuilt from the allowed fields, and every
  -- account and payee they name must exist and fit.
  IF jsonb_typeof(a->'conditions') <> 'object' OR jsonb_typeof(a->'actions') <> 'object'
     OR jsonb_typeof(a->'conditions'->'descriptor_key') <> 'object' THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
  SELECT key INTO matcher FROM jsonb_object_keys(a->'conditions'->'descriptor_key') AS key LIMIT 1;
  IF matcher IS NULL OR matcher NOT IN ('equals', 'prefix', 'contains')
     OR (SELECT count(*) FROM jsonb_object_keys(a->'conditions'->'descriptor_key')) <> 1
     OR length(btrim(coalesce(a->'conditions'->'descriptor_key'->>matcher, ''))) = 0 THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
  conditions := jsonb_strip_nulls(jsonb_build_object(
   'descriptor_key', jsonb_build_object(matcher, btrim(a->'conditions'->'descriptor_key'->>matcher)),
   'bank_account_id', public.api_books_ref('bank', a->'conditions'->>'bank_account_id'),
   'direction', a->'conditions'->>'direction',
   'amount_min', a->'conditions'->>'amount_min',
   'amount_max', a->'conditions'->>'amount_max',
   'payee_id', public.api_books_ref('payee', a->'conditions'->>'payee_id')));
  IF a->'actions' ? 'splits' THEN
   SELECT jsonb_agg(jsonb_build_object('account_id', public.api_books_ref('category', s->>'account_id'), 'share_bps', (s->>'share_bps')::integer) ORDER BY n)
    INTO splits FROM jsonb_array_elements(a->'actions'->'splits') WITH ORDINALITY AS t(s, n);
   actions := jsonb_build_object('splits', coalesce(splits, '[]'::jsonb));
  ELSE
   actions := jsonb_build_object('account_id', public.api_books_ref('category', a->'actions'->>'account_id'));
  END IF;
  actions := actions || jsonb_strip_nulls(jsonb_build_object(
   'payee_id', public.api_books_ref('payee', a->'actions'->>'payee_id'), 'memo', a->'actions'->>'memo'));
  cmd := jsonb_build_object('type', 'rule.save', 'id', md5('rule:' || p_key::text)::uuid, 'expected_version', 0,
   'reason', coalesce(nullif(a->>'reason', ''), 'Created through the API'), 'name', a->>'name',
   'priority', coalesce((a->>'priority')::integer, 100), 'enabled', false,
   'auto_post', false, 'conditions', conditions, 'actions', actions);
 ELSIF p_operation = 'contact.create' THEN
  -- A retry of a create that already ran replays its receipt in operate, so
  -- the duplicate guard only looks at a new request.
  IF NOT EXISTS (SELECT 1 FROM accounting.command_receipts WHERE idempotency_key = p_key) THEN
   PERFORM public.api_contact_check(a->>'name', NULL, a->'not_duplicate_of');
  END IF;
  cmd := jsonb_build_object('type', 'party.save', 'id', md5('contact:' || p_key::text)::uuid, 'expected_version', 0,
   'name', a->>'name', 'roles', a->'roles', 'email', a->>'email', 'phone', a->>'phone', 'website', a->>'website',
   'default_account_id', public.api_books_ref('category', a->>'default_account_id'),
   'notes', coalesce(a->>'notes', ''), 'is_archived', false);
 ELSIF p_operation = 'contact.update' THEN
  SELECT * INTO contact FROM accounting.parties WHERE id = (a->>'id')::uuid;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  -- Once the owner confirms a contact it is theirs.
  IF contact.review_status <> 'suggested' THEN RAISE EXCEPTION 'API_CONTACT_CONFIRMED'; END IF;
  IF a ? 'name' THEN PERFORM public.api_contact_check(a->>'name', contact.id, a->'not_duplicate_of'); END IF;
  -- An update keeps every field the caller leaves out, and the owner's contractor details.
  cmd := jsonb_build_object('type', 'party.save', 'id', contact.id, 'expected_version', (a->>'expected_version')::integer,
   'name', coalesce(a->>'name', contact.name), 'roles', coalesce(a->'roles', to_jsonb(contact.roles)),
   'email', CASE WHEN a ? 'email' THEN a->>'email' ELSE contact.email END,
   'phone', CASE WHEN a ? 'phone' THEN a->>'phone' ELSE contact.phone END,
   'website', CASE WHEN a ? 'website' THEN a->>'website' ELSE contact.website END,
   'notes', CASE WHEN a ? 'notes' THEN coalesce(a->>'notes', '') ELSE contact.notes END,
   'default_account_id', CASE WHEN a ? 'default_account_id' THEN public.api_books_ref('category', a->>'default_account_id') ELSE contact.default_account_id END,
   'contractor_classification', contact.contractor_classification, 'documentation_status', contact.documentation_status,
   'is_archived', contact.is_archived);
 ELSIF p_operation = 'contact.assign' THEN
  contact_id := public.api_books_ref('payee', a->>'contact_id');
  IF contact_id IS NULL OR jsonb_typeof(a->'entries') IS DISTINCT FROM 'array' OR jsonb_array_length(a->'entries') NOT BETWEEN 1 AND 100
     OR (SELECT count(DISTINCT lower(value->>'id')) FROM jsonb_array_elements(a->'entries')) <> jsonb_array_length(a->'entries') THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
  -- All or nothing: the first entry that does not fit refuses the whole call.
  FOR item IN SELECT value FROM jsonb_array_elements(a->'entries') LOOP
   i := i + 1;
   SELECT * INTO e FROM accounting.journal_entries WHERE id = (item->>'id')::uuid;
   IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
   IF e.status = 'discarded' THEN RAISE EXCEPTION 'ACCT_DISCARDED'; END IF;
   -- Money between the business's own accounts has no contact.
   IF e.transfer_group_id IS NOT NULL OR e.pair_entry_id IS NOT NULL OR e.kind = 'transfer' THEN
    RAISE EXCEPTION 'API_CONTACT_TRANSFER %', jsonb_build_object('entry_id', e.id);
   END IF;
   -- Only a blank contact is filled; one already chosen stays the owner's call.
   IF e.payee_id IS NOT NULL THEN
    RAISE EXCEPTION 'API_CONTACT_ALREADY_SET %', jsonb_build_object('entry_id', e.id,
     'contact', (SELECT jsonb_build_object('id', p.id, 'name', p.name) FROM accounting.parties p WHERE p.id = e.payee_id));
   END IF;
   IF (item->>'expected_version')::integer IS DISTINCT FROM e.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
   -- A posted entry changes no lock of its own here, so the closed months are checked first.
   PERFORM accounting.require_open(e.entry_date);
   k := md5(p_key::text || ':' || i)::uuid;
   keys := array_append(keys, k);
   result := accounting.operate(jsonb_build_object('key', k, 'command',
    jsonb_build_object('type', 'entry.context', 'id', e.id, 'expected_version', e.version, 'payee_id', contact_id)));
   results := results || jsonb_build_array(jsonb_build_object('id', e.id, 'version', result->'version'));
  END LOOP;
  -- Remember: each bank description in the set fills this contact on future
  -- feed transactions, unless another contact already owns it.
  IF coalesce((a->>'remember')::boolean, false) THEN
   FOR descriptor IN SELECT DISTINCT je.descriptor_key FROM accounting.journal_entries je
     WHERE je.id IN (SELECT (value->>'id')::uuid FROM jsonb_array_elements(a->'entries')) AND nullif(btrim(je.descriptor_key), '') IS NOT NULL ORDER BY 1 LOOP
    SELECT jsonb_build_object('id', p.id, 'name', p.name) INTO alias_owner FROM accounting.payee_aliases al JOIN accounting.parties p ON p.id = al.party_id
     WHERE al.match_kind = 'key' AND al.pattern = descriptor;
    IF alias_owner IS NULL THEN
     k := md5(p_key::text || ':alias:' || descriptor)::uuid;
     keys := array_append(keys, k);
     PERFORM accounting.operate(jsonb_build_object('key', k, 'command', jsonb_build_object('type', 'alias.save',
      'id', md5('alias:' || p_key::text || ':' || descriptor)::uuid, 'expected_version', 0, 'party_id', contact_id,
      'match_kind', 'key', 'pattern', descriptor, 'enabled', true)));
     remembered := remembered || to_jsonb(descriptor);
    ELSIF alias_owner->>'id' = contact_id::text THEN
     already := already || to_jsonb(descriptor);
    ELSE
     skipped := skipped || jsonb_build_array(jsonb_build_object('descriptor_key', descriptor, 'contact', alias_owner));
    END IF;
   END LOOP;
  END IF;
  result := jsonb_build_object('id', contact_id, 'entries', results, 'remembered', remembered,
   'already_remembered', already, 'not_remembered', skipped);
 ELSIF p_operation = 'missed.create' THEN
  -- A bank, card or cash movement the feed missed: the one draft the API may write on a money account. It is
  -- accepted only while the reconciliation shows a gap on that account, only in the direction that shrinks the
  -- gap and never by more than the gap, never on top of a movement already recorded or imported, and it stays a
  -- draft for the owner. A retry replays its receipt in operate, so the checks only look at a new request.
  bank_id := public.api_books_ref('bank', a->>'bank_account_id');
  category_id := public.api_books_ref('category', a->>'account_id');
  IF a ? 'payee_id' THEN PERFORM public.api_books_ref('payee', a->>'payee_id'); END IF;
  IF coalesce(a->>'amount_cents', '') !~ '^-?[0-9]{1,13}$' OR coalesce(a->>'entry_date', '') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
  amount := (a->>'amount_cents')::bigint;
  missed_date := (a->>'entry_date')::date;
  IF bank_id IS NULL OR category_id IS NULL OR amount = 0 OR length(btrim(coalesce(a->>'description', ''))) = 0 THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
  missed_id := md5('missed:' || p_key::text)::uuid;
  zone := coalesce((SELECT books_timezone FROM public.business_profile WHERE id = 1), 'America/Phoenix');
  SELECT m.name INTO agent FROM public.team_members m WHERE m.auth_user_id = auth.uid();
  IF NOT EXISTS (SELECT 1 FROM accounting.command_receipts WHERE idempotency_key = p_key) THEN
   -- Not in the future, not before the books (or this account's feed coverage) start, and in an open month.
   IF missed_date > (now() AT TIME ZONE zone)::date
      OR missed_date < coalesce((SELECT earliest_history_date FROM public.business_profile WHERE id = 1), missed_date)
      OR missed_date < coalesce((SELECT b.coverage_from FROM accounting.bank_accounts b WHERE b.account_id = bank_id AND NOT b.is_closed), missed_date) THEN
    RAISE EXCEPTION 'API_MISSED_DATE';
   END IF;
   PERFORM accounting.require_open(missed_date);
   recon := accounting.reconciliation_status(jsonb_build_object('account', bank_id))->'accounts'->0;
   -- The gap as the ledger signs it (books minus bank, debit positive): the line added here moves it by its own amount.
   gap := (recon->>'gap_cents')::bigint * CASE WHEN recon->'account'->>'kind' = 'card' THEN -1 ELSE 1 END;
   candidate := jsonb_build_object('gap_cents', recon->'gap_cents', 'bank_cents', recon->'bank_cents', 'bank_observed_at', recon->'bank_observed_at',
    'closes_with_cents', CASE WHEN gap IS NULL THEN NULL ELSE (-gap)::text END);
   IF gap IS NULL OR gap = 0 THEN RAISE EXCEPTION 'API_MISSED_NO_GAP %', candidate; END IF;
   IF sign(amount) = sign(gap) THEN RAISE EXCEPTION 'API_MISSED_WRONG_DIRECTION %', candidate; END IF;
   IF abs(amount) > abs(gap) THEN RAISE EXCEPTION 'API_MISSED_EXCEEDS_GAP %', candidate; END IF;
   IF missed_date > ((recon->>'bank_observed_at')::timestamptz AT TIME ZONE zone)::date THEN RAISE EXCEPTION 'API_MISSED_AFTER_BALANCE %', candidate; END IF;
   -- The same amount on this account within ten days, in the books or among the bank's own records, is probably it.
   SELECT jsonb_build_object('entry_id', je.id, 'date', je.entry_date, 'amount_cents', jl.amount_cents::text, 'memo', je.memo, 'status', je.status) INTO candidate
    FROM accounting.journal_lines jl JOIN accounting.journal_entries je ON je.id = jl.entry_id
    WHERE jl.account_id = bank_id AND jl.amount_cents = amount AND je.status <> 'discarded' AND abs(je.entry_date - missed_date) <= 10
    ORDER BY abs(je.entry_date - missed_date), je.id LIMIT 1;
   IF candidate IS NULL THEN
    SELECT jsonb_build_object('bank_transaction_id', t.id, 'date', t.posted_date, 'amount_cents', t.amount_cents::text, 'description', t.description, 'state', t.state) INTO candidate
     FROM accounting.bank_transactions t JOIN accounting.bank_accounts b ON b.id = t.bank_account_id
     WHERE b.account_id = bank_id AND t.amount_cents = amount AND abs(t.posted_date - missed_date) <= 10
     ORDER BY abs(t.posted_date - missed_date), t.id LIMIT 1;
   END IF;
   IF candidate IS NOT NULL THEN RAISE EXCEPTION 'API_MISSED_DUPLICATE %', jsonb_build_object('candidate', candidate); END IF;
  END IF;
  -- The kind follows the category and the direction, by the rule public.api_category_kind applies to a categorized draft.
  SELECT CASE
    WHEN acc.subtype = 'owner_equity' THEN 'owner'
    WHEN acc.type = 'income' THEN CASE WHEN amount > 0 THEN 'income' ELSE 'refund' END
    WHEN acc.type = 'expense' THEN CASE WHEN amount > 0 THEN 'refund' ELSE 'expense' END
    WHEN acc.subtype = 'loan' THEN 'loan'
    WHEN acc.subtype = 'fixed_asset' THEN 'asset'
    WHEN amount > 0 THEN 'income' ELSE 'expense' END INTO missed_kind
   FROM accounting.accounts acc WHERE acc.id = category_id;
  cmd := jsonb_build_object('type', 'draft.save', 'id', missed_id, 'expected_version', 0, 'entry_date', missed_date,
   'memo', left(btrim(a->>'description'), 400) || ' (missed by the bank feed, added by ' || coalesce(agent, 'an agent') || ')',
   'source_description', btrim(a->>'description'), 'origin', 'manual', 'kind', missed_kind, 'payee_id', a->'payee_id',
   'reason', 'Added by ' || coalesce(agent, 'an agent') || ': missed by bank feed' || coalesce('. ' || nullif(btrim(a->>'note'), ''), ''),
   'lines', jsonb_build_array(jsonb_build_object('account_id', bank_id, 'amount_cents', amount::text, 'memo', ''),
    jsonb_build_object('account_id', category_id, 'amount_cents', (-amount)::text, 'memo', '')));
 END IF;

 IF p_operation = 'categorize.bulk' THEN
  IF jsonb_typeof(a->'items') <> 'array' OR jsonb_array_length(a->'items') NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'API_INVALID_INPUT'; END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(a->'items') LOOP
   i := i + 1;
   k := md5(p_key::text || ':' || i)::uuid;
   keys := array_append(keys, k);
   PERFORM public.api_books_ref('category', item->>'account_id');
   IF item ? 'payee_id' THEN PERFORM public.api_books_ref('payee', item->>'payee_id'); END IF;
   cmd := jsonb_strip_nulls(jsonb_build_object('type', 'entry.categorize', 'id', (item->>'id')::uuid,
    'expected_version', (item->>'expected_version')::integer, 'account_id', (item->>'account_id')::uuid,
    'kind', public.api_category_kind((item->>'id')::uuid, (item->>'account_id')::uuid),
    'payee_id', item->'payee_id')) || jsonb_build_object('remember', false);
   results := results || jsonb_build_array(accounting.operate(jsonb_build_object('key', k, 'command', cmd)));
  END LOOP;
  result := jsonb_build_object('results', results);
 ELSIF p_operation <> 'contact.assign' THEN
  keys := ARRAY[p_key];
  result := accounting.operate(jsonb_build_object('key', p_key, 'command', cmd));
 END IF;

 SELECT string_agg(DISTINCT l.table_name || ':' || l.action, ', ') INTO bad
 FROM accounting.audit_log l
 WHERE l.operation_id = ANY (keys) AND (
  l.table_name NOT IN ('journal_entries', 'journal_lines', 'rules', 'parties', 'payee_aliases', 'command_receipts', 'periods')
  -- A draft in a month with no period row opens one; it must stay open.
  OR (l.table_name = 'periods' AND (coalesce(l.after->>'status', 'open') <> 'open' OR coalesce(l.before->>'status', 'open') <> 'open'))
  OR (l.table_name = 'journal_entries' AND p_operation <> 'contact.assign' AND (coalesce(l.after->>'status', 'draft') <> 'draft' OR coalesce(l.before->>'status', 'draft') <> 'draft'))
  -- Assigning a contact changes exactly one thing on an entry: a blank contact becomes set.
  OR (l.table_name = 'journal_entries' AND p_operation = 'contact.assign' AND NOT (l.before IS NOT NULL AND l.after IS NOT NULL
   AND l.before->>'payee_id' IS NULL AND l.after->>'payee_id' IS NOT NULL
   AND (l.after - ARRAY['payee_id', 'version', 'updated_at']) = (l.before - ARRAY['payee_id', 'version', 'updated_at'])))
  OR (l.table_name = 'journal_lines' AND p_operation = 'contact.assign')
  OR (l.table_name = 'rules' AND (l.before IS NOT NULL OR coalesce((l.after->>'auto_post')::boolean, false) OR coalesce((l.after->>'enabled')::boolean, false)))
  -- A contact from the API is a suggestion, and only a suggestion changes.
  OR (l.table_name = 'parties' AND (coalesce(l.after->>'review_status', '') <> 'suggested'
   OR (l.before IS NOT NULL AND (p_operation <> 'contact.update' OR l.before->>'review_status' <> 'suggested'))))
  -- An alias is only ever added, and only by remember.
  OR (l.table_name = 'payee_aliases' AND (l.before IS NOT NULL OR p_operation <> 'contact.assign'))
  -- A missed bank movement inserts exactly one draft and its lines, and touches nothing else.
  OR (p_operation = 'missed.create' AND (l.table_name IN ('rules', 'parties', 'payee_aliases')
   OR (l.table_name = 'journal_entries' AND (l.before IS NOT NULL OR l.row_id IS DISTINCT FROM missed_id))
   OR (l.table_name = 'journal_lines' AND (l.before IS NOT NULL OR l.after->>'entry_id' IS DISTINCT FROM missed_id::text)))));
 IF p_operation = 'missed.create' AND (SELECT count(*) FROM accounting.audit_log l WHERE l.operation_id = ANY (keys) AND l.table_name = 'journal_lines') <> 2 THEN
  bad := concat_ws(', ', bad, 'journal_lines:count');
 END IF;
 IF bad IS NOT NULL THEN RAISE EXCEPTION 'API_DRAFTS_ONLY (%)', bad; END IF;
 RETURN result;
END $fn$;

REVOKE ALL ON FUNCTION public.api_books_ref(text, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.api_contact_check(text, uuid, jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.api_idempotency_claim(text, uuid, text), public.api_idempotency_finish(text, uuid, uuid, integer, jsonb), public.api_idempotency_release(text, uuid, uuid), public.api_books_command(text, text, uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.api_idempotency_claim(text, uuid, text), public.api_idempotency_finish(text, uuid, uuid, integer, jsonb), public.api_idempotency_release(text, uuid, uuid), public.api_books_command(text, text, uuid, jsonb) TO service_role;
-- ACCOUNTING API END

-- ACCOUNTING CATALOG BEGIN

-- Generated by scripts/regenerate-accounting-schema.ts from the applied fresh catalog.

CREATE SCHEMA accounting;

REVOKE ALL ON SCHEMA accounting FROM PUBLIC, anon, authenticated, service_role;

GRANT USAGE ON SCHEMA accounting TO authenticated, service_role;

SET check_function_bodies = false;

CREATE TABLE accounting.accounts (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "code" text,
  "name" text NOT NULL,
  "type" text NOT NULL,
  "subtype" text DEFAULT 'other'::text NOT NULL,
  "is_contra" boolean DEFAULT false NOT NULL,
  "parent_id" uuid,
  "system_purpose" text,
  "external_names" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "is_archived" boolean DEFAULT false NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  "closed_on" date,
  CONSTRAINT "accounts_check" CHECK (((parent_id IS NULL) OR (parent_id <> id))),
  CONSTRAINT "accounts_closed_kind_check" CHECK (((closed_on IS NULL) OR (subtype = ANY (ARRAY['bank'::text, 'card'::text, 'cash'::text])))),
  CONSTRAINT "accounts_code_check" CHECK (((code IS NULL) OR ((length(code) >= 1) AND (length(code) <= 20)))),
  CONSTRAINT "accounts_code_key" UNIQUE (code),
  CONSTRAINT "accounts_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "accounts_external_names_check" CHECK ((jsonb_typeof(external_names) = 'object'::text)),
  CONSTRAINT "accounts_external_names_not_null" NOT NULL external_names,
  CONSTRAINT "accounts_id_not_null" NOT NULL id,
  CONSTRAINT "accounts_is_archived_not_null" NOT NULL is_archived,
  CONSTRAINT "accounts_is_contra_not_null" NOT NULL is_contra,
  CONSTRAINT "accounts_name_check" CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 120))),
  CONSTRAINT "accounts_name_not_null" NOT NULL name,
  CONSTRAINT "accounts_parent_id_fkey" FOREIGN KEY (parent_id) REFERENCES accounting.accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "accounts_pkey" PRIMARY KEY (id),
  CONSTRAINT "accounts_subtype_check" CHECK (((length(subtype) >= 1) AND (length(subtype) <= 100))),
  CONSTRAINT "accounts_subtype_not_null" NOT NULL subtype,
  CONSTRAINT "accounts_system_purpose_key" UNIQUE (system_purpose),
  CONSTRAINT "accounts_type_check" CHECK ((type = ANY (ARRAY['asset'::text, 'liability'::text, 'equity'::text, 'income'::text, 'expense'::text]))),
  CONSTRAINT "accounts_type_not_null" NOT NULL type,
  CONSTRAINT "accounts_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "accounts_version_check" CHECK ((version > 0)),
  CONSTRAINT "accounts_version_not_null" NOT NULL version
);

ALTER TABLE accounting.accounts ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.audit_log (
  "id" bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  "at" timestamp with time zone DEFAULT now() NOT NULL,
  "actor_user_id" uuid,
  "actor_kind" text NOT NULL,
  "operation_id" uuid NOT NULL,
  "table_name" text NOT NULL,
  "row_id" uuid NOT NULL,
  "action" text NOT NULL,
  "before" jsonb,
  "after" jsonb,
  "reason" text DEFAULT ''::text NOT NULL,
  "api_key_id" uuid DEFAULT (NULLIF(current_setting('api.key_id'::text, true), ''::text))::uuid,
  CONSTRAINT "audit_log_action_not_null" NOT NULL action,
  CONSTRAINT "audit_log_actor_kind_check" CHECK ((actor_kind = ANY (ARRAY['owner'::text, 'worker'::text, 'system'::text, 'api'::text]))),
  CONSTRAINT "audit_log_actor_kind_not_null" NOT NULL actor_kind,
  CONSTRAINT "audit_log_actor_user_id_fkey" FOREIGN KEY (actor_user_id) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "audit_log_at_not_null" NOT NULL at,
  CONSTRAINT "audit_log_id_not_null" NOT NULL id,
  CONSTRAINT "audit_log_operation_id_not_null" NOT NULL operation_id,
  CONSTRAINT "audit_log_pkey" PRIMARY KEY (id),
  CONSTRAINT "audit_log_reason_not_null" NOT NULL reason,
  CONSTRAINT "audit_log_row_id_not_null" NOT NULL row_id,
  CONSTRAINT "audit_log_table_name_not_null" NOT NULL table_name
);

ALTER TABLE accounting.audit_log ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.bank_connections (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "provider" text DEFAULT 'simplefin'::text NOT NULL,
  "name" text NOT NULL,
  "status" text DEFAULT 'active'::text NOT NULL,
  "access_url_encrypted" text NOT NULL,
  "key_version" smallint DEFAULT 1 NOT NULL,
  "scheduled" boolean DEFAULT true NOT NULL,
  "next_sync_at" timestamp with time zone,
  "last_success_at" timestamp with time zone,
  "last_error" text DEFAULT ''::text NOT NULL,
  "lease_run_id" uuid,
  "lease_until" timestamp with time zone,
  "checkpoint" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "bank_connections_access_url_encrypted_not_null" NOT NULL access_url_encrypted,
  CONSTRAINT "bank_connections_check" CHECK (((lease_run_id IS NULL) = (lease_until IS NULL))),
  CONSTRAINT "bank_connections_checkpoint_check" CHECK ((jsonb_typeof(checkpoint) = 'object'::text)),
  CONSTRAINT "bank_connections_checkpoint_not_null" NOT NULL checkpoint,
  CONSTRAINT "bank_connections_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "bank_connections_id_not_null" NOT NULL id,
  CONSTRAINT "bank_connections_key_version_check" CHECK ((key_version > 0)),
  CONSTRAINT "bank_connections_key_version_not_null" NOT NULL key_version,
  CONSTRAINT "bank_connections_last_error_not_null" NOT NULL last_error,
  CONSTRAINT "bank_connections_name_check" CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 120))),
  CONSTRAINT "bank_connections_name_not_null" NOT NULL name,
  CONSTRAINT "bank_connections_pkey" PRIMARY KEY (id),
  CONSTRAINT "bank_connections_provider_check" CHECK ((provider = 'simplefin'::text)),
  CONSTRAINT "bank_connections_provider_not_null" NOT NULL provider,
  CONSTRAINT "bank_connections_scheduled_not_null" NOT NULL scheduled,
  CONSTRAINT "bank_connections_status_check" CHECK ((status = ANY (ARRAY['active'::text, 'reconnect_required'::text, 'disconnected'::text]))),
  CONSTRAINT "bank_connections_status_not_null" NOT NULL status,
  CONSTRAINT "bank_connections_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "bank_connections_version_check" CHECK ((version > 0)),
  CONSTRAINT "bank_connections_version_not_null" NOT NULL version
);

ALTER TABLE accounting.bank_connections ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.bank_accounts (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "account_id" uuid NOT NULL,
  "connection_id" uuid,
  "provider_account_id" text,
  "institution" text DEFAULT ''::text NOT NULL,
  "mask" text DEFAULT ''::text NOT NULL,
  "movement_sign" smallint DEFAULT 1 NOT NULL,
  "coverage_from" date,
  "observed_balance_cents" bigint,
  "observed_at" timestamp with time zone,
  "is_closed" boolean DEFAULT false NOT NULL,
  "closed_on" date,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "bank_accounts_account_id_fkey" FOREIGN KEY (account_id) REFERENCES accounting.accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "bank_accounts_account_id_not_null" NOT NULL account_id,
  CONSTRAINT "bank_accounts_check" CHECK (((NOT is_closed) OR (closed_on IS NOT NULL))),
  CONSTRAINT "bank_accounts_connection_id_fkey" FOREIGN KEY (connection_id) REFERENCES accounting.bank_connections(id) ON DELETE RESTRICT,
  CONSTRAINT "bank_accounts_connection_id_provider_account_id_key" UNIQUE (connection_id, provider_account_id),
  CONSTRAINT "bank_accounts_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "bank_accounts_id_not_null" NOT NULL id,
  CONSTRAINT "bank_accounts_institution_not_null" NOT NULL institution,
  CONSTRAINT "bank_accounts_is_closed_not_null" NOT NULL is_closed,
  CONSTRAINT "bank_accounts_mask_not_null" NOT NULL mask,
  CONSTRAINT "bank_accounts_movement_sign_check" CHECK ((movement_sign = ANY (ARRAY['-1'::integer, 1]))),
  CONSTRAINT "bank_accounts_movement_sign_not_null" NOT NULL movement_sign,
  CONSTRAINT "bank_accounts_pkey" PRIMARY KEY (id),
  CONSTRAINT "bank_accounts_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "bank_accounts_version_check" CHECK ((version > 0)),
  CONSTRAINT "bank_accounts_version_not_null" NOT NULL version
);

ALTER TABLE accounting.bank_accounts ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.balance_observations (
  "bank_account_id" uuid NOT NULL,
  "observed_at" timestamp with time zone NOT NULL,
  "balance_cents" bigint NOT NULL,
  "recorded_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "balance_observations_balance_cents_not_null" NOT NULL balance_cents,
  CONSTRAINT "balance_observations_bank_account_id_fkey" FOREIGN KEY (bank_account_id) REFERENCES accounting.bank_accounts(id) ON DELETE CASCADE,
  CONSTRAINT "balance_observations_bank_account_id_not_null" NOT NULL bank_account_id,
  CONSTRAINT "balance_observations_observed_at_not_null" NOT NULL observed_at,
  CONSTRAINT "balance_observations_pkey" PRIMARY KEY (bank_account_id, observed_at),
  CONSTRAINT "balance_observations_recorded_at_not_null" NOT NULL recorded_at
);

ALTER TABLE accounting.balance_observations ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.feed_worker (
  "id" smallint DEFAULT 1 NOT NULL,
  "last_tick_at" timestamp with time zone NOT NULL,
  "last_tick_due" smallint DEFAULT 0 NOT NULL,
  "source" text DEFAULT ''::text NOT NULL,
  CONSTRAINT "feed_worker_id_check" CHECK ((id = 1)),
  CONSTRAINT "feed_worker_id_not_null" NOT NULL id,
  CONSTRAINT "feed_worker_last_tick_at_not_null" NOT NULL last_tick_at,
  CONSTRAINT "feed_worker_last_tick_due_not_null" NOT NULL last_tick_due,
  CONSTRAINT "feed_worker_pkey" PRIMARY KEY (id),
  CONSTRAINT "feed_worker_source_not_null" NOT NULL source
);

ALTER TABLE accounting.feed_worker ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.command_receipts (
  "idempotency_key" uuid NOT NULL,
  "payload_hash" text NOT NULL,
  "actor_user_id" uuid NOT NULL,
  "result" jsonb NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "command_receipts_actor_user_id_fkey" FOREIGN KEY (actor_user_id) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "command_receipts_actor_user_id_not_null" NOT NULL actor_user_id,
  CONSTRAINT "command_receipts_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "command_receipts_idempotency_key_not_null" NOT NULL idempotency_key,
  CONSTRAINT "command_receipts_payload_hash_not_null" NOT NULL payload_hash,
  CONSTRAINT "command_receipts_pkey" PRIMARY KEY (idempotency_key),
  CONSTRAINT "command_receipts_result_not_null" NOT NULL result
);

ALTER TABLE accounting.command_receipts ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.documents (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "storage_path" text NOT NULL,
  "name" text NOT NULL,
  "mime" text NOT NULL,
  "size_bytes" bigint NOT NULL,
  "sha256" text NOT NULL,
  "kind" text DEFAULT 'receipt'::text NOT NULL,
  "status" text DEFAULT 'inbox'::text NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "uploaded_by" uuid,
  "uploaded_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "documents_id_not_null" NOT NULL id,
  CONSTRAINT "documents_kind_check" CHECK ((kind = ANY (ARRAY['receipt'::text, 'statement'::text, 'payroll_register'::text, 'source_export'::text, 'report'::text, 'other'::text]))),
  CONSTRAINT "documents_kind_not_null" NOT NULL kind,
  CONSTRAINT "documents_mime_not_null" NOT NULL mime,
  CONSTRAINT "documents_name_check" CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 240))),
  CONSTRAINT "documents_name_not_null" NOT NULL name,
  CONSTRAINT "documents_pkey" PRIMARY KEY (id),
  CONSTRAINT "documents_sha256_check" CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
  CONSTRAINT "documents_sha256_not_null" NOT NULL sha256,
  CONSTRAINT "documents_size_bytes_check" CHECK (((size_bytes >= 1) AND (size_bytes <= 26214400))),
  CONSTRAINT "documents_size_bytes_not_null" NOT NULL size_bytes,
  CONSTRAINT "documents_status_check" CHECK ((status = ANY (ARRAY['inbox'::text, 'linked'::text, 'archived'::text]))),
  CONSTRAINT "documents_status_not_null" NOT NULL status,
  CONSTRAINT "documents_storage_path_key" UNIQUE (storage_path),
  CONSTRAINT "documents_storage_path_not_null" NOT NULL storage_path,
  CONSTRAINT "documents_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "documents_uploaded_at_not_null" NOT NULL uploaded_at,
  CONSTRAINT "documents_uploaded_by_fkey" FOREIGN KEY (uploaded_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "documents_version_check" CHECK ((version > 0)),
  CONSTRAINT "documents_version_not_null" NOT NULL version
);

ALTER TABLE accounting.documents ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.bank_transactions (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "bank_account_id" uuid NOT NULL,
  "source" text NOT NULL,
  "external_id" text NOT NULL,
  "posted_date" date NOT NULL,
  "transacted_at" timestamp with time zone,
  "amount_cents" bigint NOT NULL,
  "description" text NOT NULL,
  "descriptor_key" text NOT NULL,
  "content_hash" text NOT NULL,
  "raw_payload" jsonb NOT NULL,
  "state" text NOT NULL,
  "review" text DEFAULT 'unmatched'::text NOT NULL,
  "excluded_reason" text DEFAULT ''::text NOT NULL,
  "observed_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "bank_transactions_amount_cents_check" CHECK ((amount_cents > '-9223372036854775808'::bigint)),
  CONSTRAINT "bank_transactions_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "bank_transactions_bank_account_id_external_id_key" UNIQUE (bank_account_id, external_id),
  CONSTRAINT "bank_transactions_bank_account_id_fkey" FOREIGN KEY (bank_account_id) REFERENCES accounting.bank_accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "bank_transactions_bank_account_id_not_null" NOT NULL bank_account_id,
  CONSTRAINT "bank_transactions_check" CHECK (((review <> 'excluded'::text) OR (length(btrim(excluded_reason)) > 0))),
  CONSTRAINT "bank_transactions_content_hash_not_null" NOT NULL content_hash,
  CONSTRAINT "bank_transactions_description_not_null" NOT NULL description,
  CONSTRAINT "bank_transactions_descriptor_key_not_null" NOT NULL descriptor_key,
  CONSTRAINT "bank_transactions_excluded_reason_not_null" NOT NULL excluded_reason,
  CONSTRAINT "bank_transactions_external_id_check" CHECK ((length(external_id) > 0)),
  CONSTRAINT "bank_transactions_external_id_not_null" NOT NULL external_id,
  CONSTRAINT "bank_transactions_id_not_null" NOT NULL id,
  CONSTRAINT "bank_transactions_observed_at_not_null" NOT NULL observed_at,
  CONSTRAINT "bank_transactions_pkey" PRIMARY KEY (id),
  CONSTRAINT "bank_transactions_posted_date_not_null" NOT NULL posted_date,
  CONSTRAINT "bank_transactions_raw_payload_not_null" NOT NULL raw_payload,
  CONSTRAINT "bank_transactions_review_check" CHECK ((review = ANY (ARRAY['unmatched'::text, 'matched'::text, 'excluded'::text]))),
  CONSTRAINT "bank_transactions_review_not_null" NOT NULL review,
  CONSTRAINT "bank_transactions_source_check" CHECK ((source = ANY (ARRAY['simplefin'::text, 'csv'::text, 'wave'::text]))),
  CONSTRAINT "bank_transactions_source_not_null" NOT NULL source,
  CONSTRAINT "bank_transactions_state_check" CHECK ((state = ANY (ARRAY['pending'::text, 'posted'::text]))),
  CONSTRAINT "bank_transactions_state_not_null" NOT NULL state
);

ALTER TABLE accounting.bank_transactions ENABLE ROW LEVEL SECURITY;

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

CREATE OR REPLACE FUNCTION accounting.contact_name_key(value text)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v text := lower(btrim(value));
BEGIN
 IF v IS NULL THEN RETURN NULL; END IF;
 -- Case, punctuation and spacing never make a different contact: "GitHub", "Github, Inc." and "GITHUB INC" share one key.
 v:=btrim(regexp_replace(replace(v,'&',' and '),'[^a-z0-9]+',' ','g'));
 -- Legal suffixes at the end go, however many there are; a name that is only a suffix keeps it.
 v:=regexp_replace(v,'( (inc|llc|ltd|co|corp|corporation|company|pbc|plc|lp|llp))+$','');
 RETURN coalesce(nullif(v,''),lower(btrim(value)));
END $function$
;

CREATE TABLE accounting.parties (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "name" text NOT NULL,
  "default_account_id" uuid,
  "contractor_classification" text DEFAULT 'unknown'::text NOT NULL,
  "documentation_status" text DEFAULT 'missing'::text NOT NULL,
  "notes" text DEFAULT ''::text NOT NULL,
  "is_archived" boolean DEFAULT false NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  "roles" text[] NOT NULL,
  "email" text,
  "phone" text,
  "website" text,
  "review_status" text DEFAULT 'confirmed'::text NOT NULL,
  "suggested_by" uuid,
  "name_key" text GENERATED ALWAYS AS (accounting.contact_name_key(name)) STORED,
  CONSTRAINT "parties_contractor_classification_check" CHECK ((contractor_classification = ANY (ARRAY['unknown'::text, 'individual'::text, 'corporation'::text, 'foreign'::text, 'other'::text]))),
  CONSTRAINT "parties_contractor_classification_not_null" NOT NULL contractor_classification,
  CONSTRAINT "parties_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "parties_default_account_id_fkey" FOREIGN KEY (default_account_id) REFERENCES accounting.accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "parties_documentation_status_check" CHECK ((documentation_status = ANY (ARRAY['missing'::text, 'received'::text, 'not_required'::text]))),
  CONSTRAINT "parties_documentation_status_not_null" NOT NULL documentation_status,
  CONSTRAINT "parties_email_check" CHECK (((email IS NULL) OR ((length(btrim(email)) >= 3) AND (length(btrim(email)) <= 254) AND (POSITION(('@'::text) IN (email)) > 1)))),
  CONSTRAINT "parties_id_not_null" NOT NULL id,
  CONSTRAINT "parties_is_archived_not_null" NOT NULL is_archived,
  CONSTRAINT "parties_name_check" CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 120))),
  CONSTRAINT "parties_name_key_unique" UNIQUE (name_key),
  CONSTRAINT "parties_name_not_null" NOT NULL name,
  CONSTRAINT "parties_notes_not_null" NOT NULL notes,
  CONSTRAINT "parties_phone_check" CHECK (((phone IS NULL) OR ((length(btrim(phone)) >= 1) AND (length(btrim(phone)) <= 40)))),
  CONSTRAINT "parties_pkey" PRIMARY KEY (id),
  CONSTRAINT "parties_review_status_check" CHECK ((review_status = ANY (ARRAY['suggested'::text, 'confirmed'::text]))),
  CONSTRAINT "parties_review_status_not_null" NOT NULL review_status,
  CONSTRAINT "parties_roles_check" CHECK (((roles <@ ARRAY['client'::text, 'vendor'::text, 'contractor'::text, 'employee'::text, 'government'::text, 'financial'::text, 'owner'::text]) AND (cardinality(roles) >= 1))),
  CONSTRAINT "parties_roles_not_null" NOT NULL roles,
  CONSTRAINT "parties_suggested_by_fkey" FOREIGN KEY (suggested_by) REFERENCES public.team_members(id) ON DELETE SET NULL,
  CONSTRAINT "parties_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "parties_version_check" CHECK ((version > 0)),
  CONSTRAINT "parties_version_not_null" NOT NULL version,
  CONSTRAINT "parties_website_check" CHECK (((website IS NULL) OR ((length(btrim(website)) >= 1) AND (length(btrim(website)) <= 300))))
);

ALTER TABLE accounting.parties ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.payee_aliases (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "party_id" uuid NOT NULL,
  "match_kind" text NOT NULL,
  "pattern" text NOT NULL,
  "enabled" boolean DEFAULT true NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  "created_by" uuid,
  CONSTRAINT "payee_aliases_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "payee_aliases_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "payee_aliases_enabled_not_null" NOT NULL enabled,
  CONSTRAINT "payee_aliases_id_not_null" NOT NULL id,
  CONSTRAINT "payee_aliases_match_kind_check" CHECK ((match_kind = ANY (ARRAY['key'::text, 'exact'::text, 'prefix'::text]))),
  CONSTRAINT "payee_aliases_match_kind_not_null" NOT NULL match_kind,
  CONSTRAINT "payee_aliases_match_kind_pattern_key" UNIQUE (match_kind, pattern),
  CONSTRAINT "payee_aliases_party_id_fkey" FOREIGN KEY (party_id) REFERENCES accounting.parties(id) ON DELETE RESTRICT,
  CONSTRAINT "payee_aliases_party_id_not_null" NOT NULL party_id,
  CONSTRAINT "payee_aliases_pattern_check" CHECK (((length(btrim(pattern)) >= 1) AND (length(btrim(pattern)) <= 1000))),
  CONSTRAINT "payee_aliases_pattern_not_null" NOT NULL pattern,
  CONSTRAINT "payee_aliases_pkey" PRIMARY KEY (id),
  CONSTRAINT "payee_aliases_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "payee_aliases_version_check" CHECK ((version > 0)),
  CONSTRAINT "payee_aliases_version_not_null" NOT NULL version
);

ALTER TABLE accounting.payee_aliases ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.periods (
  "month" date NOT NULL,
  "status" text DEFAULT 'open'::text NOT NULL,
  "locked_at" timestamp with time zone,
  "locked_by" uuid,
  "close_snapshot" jsonb,
  "reopen_reason" text DEFAULT ''::text NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "periods_check" CHECK (((status = 'locked'::text) = (locked_at IS NOT NULL))),
  CONSTRAINT "periods_locked_by_fkey" FOREIGN KEY (locked_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "periods_month_check" CHECK ((EXTRACT(day FROM month) = (1)::numeric)),
  CONSTRAINT "periods_month_not_null" NOT NULL month,
  CONSTRAINT "periods_pkey" PRIMARY KEY (month),
  CONSTRAINT "periods_reopen_reason_not_null" NOT NULL reopen_reason,
  CONSTRAINT "periods_status_check" CHECK ((status = ANY (ARRAY['open'::text, 'locked'::text]))),
  CONSTRAINT "periods_status_not_null" NOT NULL status,
  CONSTRAINT "periods_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "periods_version_check" CHECK ((version > 0)),
  CONSTRAINT "periods_version_not_null" NOT NULL version
);

ALTER TABLE accounting.periods ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.reconciliations (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "bank_account_id" uuid NOT NULL,
  "statement_start" date NOT NULL,
  "statement_end" date NOT NULL,
  "opening_balance_cents" bigint NOT NULL,
  "ending_balance_cents" bigint NOT NULL,
  "document_id" uuid,
  "status" text DEFAULT 'in_progress'::text NOT NULL,
  "difference_cents" bigint NOT NULL,
  "notes" text DEFAULT ''::text NOT NULL,
  "completed_at" timestamp with time zone,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "reconciliations_bank_account_id_fkey" FOREIGN KEY (bank_account_id) REFERENCES accounting.bank_accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "reconciliations_bank_account_id_not_null" NOT NULL bank_account_id,
  CONSTRAINT "reconciliations_check" CHECK ((statement_end >= statement_start)),
  CONSTRAINT "reconciliations_check1" CHECK (((status = 'completed'::text) = (completed_at IS NOT NULL))),
  CONSTRAINT "reconciliations_check2" CHECK (((status <> 'completed'::text) OR (difference_cents = 0))),
  CONSTRAINT "reconciliations_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "reconciliations_difference_cents_not_null" NOT NULL difference_cents,
  CONSTRAINT "reconciliations_document_id_fkey" FOREIGN KEY (document_id) REFERENCES accounting.documents(id) ON DELETE RESTRICT,
  CONSTRAINT "reconciliations_ending_balance_cents_not_null" NOT NULL ending_balance_cents,
  CONSTRAINT "reconciliations_id_not_null" NOT NULL id,
  CONSTRAINT "reconciliations_notes_not_null" NOT NULL notes,
  CONSTRAINT "reconciliations_opening_balance_cents_not_null" NOT NULL opening_balance_cents,
  CONSTRAINT "reconciliations_pkey" PRIMARY KEY (id),
  CONSTRAINT "reconciliations_statement_end_not_null" NOT NULL statement_end,
  CONSTRAINT "reconciliations_statement_start_not_null" NOT NULL statement_start,
  CONSTRAINT "reconciliations_status_check" CHECK ((status = ANY (ARRAY['in_progress'::text, 'completed'::text]))),
  CONSTRAINT "reconciliations_status_not_null" NOT NULL status,
  CONSTRAINT "reconciliations_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "reconciliations_version_check" CHECK ((version > 0)),
  CONSTRAINT "reconciliations_version_not_null" NOT NULL version
);

ALTER TABLE accounting.reconciliations ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.registers (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "kind" text NOT NULL,
  "name" text NOT NULL,
  "account_id" uuid NOT NULL,
  "contra_account_id" uuid,
  "started_on" date NOT NULL,
  "amount_cents" bigint NOT NULL,
  "in_service_on" date,
  "method" text DEFAULT ''::text NOT NULL,
  "schedule" jsonb DEFAULT '[]'::jsonb NOT NULL,
  "status" text DEFAULT 'active'::text NOT NULL,
  "ended_on" date,
  "notes" text DEFAULT ''::text NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "registers_account_id_fkey" FOREIGN KEY (account_id) REFERENCES accounting.accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "registers_account_id_not_null" NOT NULL account_id,
  CONSTRAINT "registers_amount_cents_check" CHECK ((amount_cents >= 0)),
  CONSTRAINT "registers_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "registers_check" CHECK (((status = 'active'::text) OR (ended_on IS NOT NULL))),
  CONSTRAINT "registers_contra_account_id_fkey" FOREIGN KEY (contra_account_id) REFERENCES accounting.accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "registers_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "registers_id_not_null" NOT NULL id,
  CONSTRAINT "registers_kind_check" CHECK ((kind = ANY (ARRAY['fixed_asset'::text, 'loan'::text]))),
  CONSTRAINT "registers_kind_not_null" NOT NULL kind,
  CONSTRAINT "registers_method_not_null" NOT NULL method,
  CONSTRAINT "registers_name_check" CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 160))),
  CONSTRAINT "registers_name_not_null" NOT NULL name,
  CONSTRAINT "registers_notes_not_null" NOT NULL notes,
  CONSTRAINT "registers_pkey" PRIMARY KEY (id),
  CONSTRAINT "registers_schedule_check" CHECK ((jsonb_typeof(schedule) = 'array'::text)),
  CONSTRAINT "registers_schedule_not_null" NOT NULL schedule,
  CONSTRAINT "registers_started_on_not_null" NOT NULL started_on,
  CONSTRAINT "registers_status_check" CHECK ((status = ANY (ARRAY['active'::text, 'disposed'::text, 'paid_off'::text]))),
  CONSTRAINT "registers_status_not_null" NOT NULL status,
  CONSTRAINT "registers_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "registers_version_check" CHECK ((version > 0)),
  CONSTRAINT "registers_version_not_null" NOT NULL version
);

ALTER TABLE accounting.registers ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.report_snapshots (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "kind" text NOT NULL,
  "params" jsonb NOT NULL,
  "from_date" date NOT NULL,
  "to_date" date NOT NULL,
  "financial_revision" bigint NOT NULL,
  "data" jsonb NOT NULL,
  "document_id" uuid,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "created_by" uuid,
  CONSTRAINT "report_snapshots_check" CHECK ((to_date >= from_date)),
  CONSTRAINT "report_snapshots_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "report_snapshots_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "report_snapshots_data_not_null" NOT NULL data,
  CONSTRAINT "report_snapshots_document_id_fkey" FOREIGN KEY (document_id) REFERENCES accounting.documents(id) ON DELETE RESTRICT,
  CONSTRAINT "report_snapshots_financial_revision_not_null" NOT NULL financial_revision,
  CONSTRAINT "report_snapshots_from_date_not_null" NOT NULL from_date,
  CONSTRAINT "report_snapshots_id_not_null" NOT NULL id,
  CONSTRAINT "report_snapshots_kind_check" CHECK ((kind = ANY (ARRAY['profit_loss'::text, 'balance_sheet'::text, 'trial_balance'::text, 'general_ledger'::text, 'cash_movements'::text, 'year_end_package'::text, 'month_close'::text]))),
  CONSTRAINT "report_snapshots_kind_not_null" NOT NULL kind,
  CONSTRAINT "report_snapshots_params_not_null" NOT NULL params,
  CONSTRAINT "report_snapshots_pkey" PRIMARY KEY (id),
  CONSTRAINT "report_snapshots_to_date_not_null" NOT NULL to_date
);

ALTER TABLE accounting.report_snapshots ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.rules (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "name" text NOT NULL,
  "priority" integer DEFAULT 100 NOT NULL,
  "enabled" boolean DEFAULT false NOT NULL,
  "conditions" jsonb NOT NULL,
  "actions" jsonb NOT NULL,
  "auto_post" boolean DEFAULT false NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  "review_status" text DEFAULT 'confirmed'::text NOT NULL,
  "suggested_by" uuid,
  CONSTRAINT "rules_actions_check" CHECK ((jsonb_typeof(actions) = 'object'::text)),
  CONSTRAINT "rules_actions_not_null" NOT NULL actions,
  CONSTRAINT "rules_auto_post_not_null" NOT NULL auto_post,
  CONSTRAINT "rules_conditions_check" CHECK ((jsonb_typeof(conditions) = 'object'::text)),
  CONSTRAINT "rules_conditions_not_null" NOT NULL conditions,
  CONSTRAINT "rules_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "rules_enabled_not_null" NOT NULL enabled,
  CONSTRAINT "rules_id_not_null" NOT NULL id,
  CONSTRAINT "rules_name_check" CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 120))),
  CONSTRAINT "rules_name_not_null" NOT NULL name,
  CONSTRAINT "rules_pkey" PRIMARY KEY (id),
  CONSTRAINT "rules_priority_check" CHECK (((priority >= 0) AND (priority <= 10000))),
  CONSTRAINT "rules_priority_not_null" NOT NULL priority,
  CONSTRAINT "rules_review_status_check" CHECK ((review_status = ANY (ARRAY['suggested'::text, 'confirmed'::text]))),
  CONSTRAINT "rules_review_status_not_null" NOT NULL review_status,
  CONSTRAINT "rules_suggested_by_fkey" FOREIGN KEY (suggested_by) REFERENCES public.team_members(id) ON DELETE SET NULL,
  CONSTRAINT "rules_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "rules_version_check" CHECK ((version > 0)),
  CONSTRAINT "rules_version_not_null" NOT NULL version
);

ALTER TABLE accounting.rules ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.journal_entries (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "entry_date" date NOT NULL,
  "memo" text NOT NULL,
  "source_description" text,
  "descriptor_key" text,
  "origin" text DEFAULT 'manual'::text NOT NULL,
  "kind" text DEFAULT 'manual'::text NOT NULL,
  "status" text DEFAULT 'draft'::text NOT NULL,
  "payee_id" uuid,
  "applied_rule_id" uuid,
  "transfer_group_id" uuid,
  "register_id" uuid,
  "reverses_entry_id" uuid,
  "replaces_entry_id" uuid,
  "reason" text DEFAULT ''::text NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_by" uuid,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  "posted_at" timestamp with time zone,
  "review_pending" boolean DEFAULT false NOT NULL,
  "restores_entry_id" uuid REFERENCES accounting.journal_entries(id) UNIQUE,
  "bank_restore_matches" jsonb NOT NULL DEFAULT '[]'::jsonb,
  "fill_source" text,
  "pair_entry_id" uuid,
  "category_source" text,
  "category_actor" uuid,
  CONSTRAINT "entries_category_actor_check" CHECK (((category_actor IS NULL) OR (category_source = ANY (ARRAY['person'::text, 'api'::text])))),
  CONSTRAINT "entries_category_actor_fk" FOREIGN KEY (category_actor) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "entries_category_source_check" CHECK ((category_source = ANY (ARRAY['person'::text, 'api'::text, 'rule'::text, 'prior'::text, 'payee_default'::text, 'transfer_pair'::text, 'wave_import'::text, 'gusto_import'::text, 'patriot_import'::text]))),
  CONSTRAINT "entries_fill_draft_check" CHECK (((status = 'draft'::text) OR ((fill_source IS NULL) AND (pair_entry_id IS NULL)))),
  CONSTRAINT "entries_fill_source_check" CHECK ((fill_source = ANY (ARRAY['rule'::text, 'prior'::text, 'payee_default'::text, 'transfer_pair'::text]))),
  CONSTRAINT "entries_pair_fk" FOREIGN KEY (pair_entry_id) REFERENCES accounting.journal_entries(id) ON DELETE RESTRICT,
  CONSTRAINT "entries_pair_self_check" CHECK ((pair_entry_id <> id)),
  CONSTRAINT "entries_payee_fk" FOREIGN KEY (payee_id) REFERENCES accounting.parties(id) ON DELETE RESTRICT,
  CONSTRAINT "entries_register_fk" FOREIGN KEY (register_id) REFERENCES accounting.registers(id) ON DELETE RESTRICT,
  CONSTRAINT "entries_rule_fk" FOREIGN KEY (applied_rule_id) REFERENCES accounting.rules(id) ON DELETE RESTRICT,
  CONSTRAINT "journal_entries_check" CHECK ((reverses_entry_id <> id)),
  CONSTRAINT "journal_entries_check1" CHECK ((replaces_entry_id <> id)),
  CONSTRAINT "journal_entries_check2" CHECK (((status = 'posted'::text) = (posted_at IS NOT NULL))),
  CONSTRAINT "journal_entries_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "journal_entries_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "journal_entries_entry_date_check" CHECK (((entry_date >= '1900-01-01'::date) AND (entry_date <= '2100-12-31'::date))),
  CONSTRAINT "journal_entries_entry_date_not_null" NOT NULL entry_date,
  CONSTRAINT "journal_entries_id_not_null" NOT NULL id,
  CONSTRAINT "journal_entries_kind_check" CHECK ((kind = ANY (ARRAY['manual'::text, 'income'::text, 'expense'::text, 'transfer'::text, 'payroll'::text, 'opening'::text, 'owner'::text, 'asset'::text, 'loan'::text, 'refund'::text, 'correction'::text]))),
  CONSTRAINT "journal_entries_kind_not_null" NOT NULL kind,
  CONSTRAINT "journal_entries_memo_check" CHECK (((length(btrim(memo)) >= 1) AND (length(btrim(memo)) <= 1000))),
  CONSTRAINT "journal_entries_memo_not_null" NOT NULL memo,
  CONSTRAINT "journal_entries_origin_check" CHECK ((origin = ANY (ARRAY['manual'::text, 'simplefin'::text, 'csv'::text, 'wave'::text, 'internal'::text]))),
  CONSTRAINT "journal_entries_origin_not_null" NOT NULL origin,
  CONSTRAINT "journal_entries_pkey" PRIMARY KEY (id),
  CONSTRAINT "journal_entries_reason_not_null" NOT NULL reason,
  CONSTRAINT "journal_entries_replaces_entry_id_fkey" FOREIGN KEY (replaces_entry_id) REFERENCES accounting.journal_entries(id) ON DELETE RESTRICT,
  CONSTRAINT "journal_entries_reverses_entry_id_fkey" FOREIGN KEY (reverses_entry_id) REFERENCES accounting.journal_entries(id) ON DELETE RESTRICT,
  CONSTRAINT "journal_entries_reverses_entry_id_key" UNIQUE (reverses_entry_id),
  CONSTRAINT "journal_entries_status_check" CHECK ((status = ANY (ARRAY['draft'::text, 'posted'::text, 'discarded'::text]))),
  CONSTRAINT "journal_entries_status_not_null" NOT NULL status,
  CONSTRAINT "journal_entries_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "journal_entries_version_check" CHECK ((version > 0)),
  CONSTRAINT "journal_entries_version_not_null" NOT NULL version
);

ALTER TABLE accounting.journal_entries ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.journal_lines (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "entry_id" uuid NOT NULL,
  "account_id" uuid NOT NULL,
  "amount_cents" bigint NOT NULL,
  "memo" text DEFAULT ''::text NOT NULL,
  "sort_order" smallint NOT NULL,
  "cash_class" text,
  CONSTRAINT "journal_lines_account_id_fkey" FOREIGN KEY (account_id) REFERENCES accounting.accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "journal_lines_account_id_not_null" NOT NULL account_id,
  CONSTRAINT "journal_lines_amount_cents_check" CHECK (((amount_cents <> 0) AND (amount_cents > '-9223372036854775808'::bigint))),
  CONSTRAINT "journal_lines_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "journal_lines_cash_class_check" CHECK ((cash_class = ANY (ARRAY['operating'::text, 'investing'::text, 'financing'::text, 'transfer'::text]))),
  CONSTRAINT "journal_lines_entry_id_fkey" FOREIGN KEY (entry_id) REFERENCES accounting.journal_entries(id) ON DELETE RESTRICT,
  CONSTRAINT "journal_lines_entry_id_not_null" NOT NULL entry_id,
  CONSTRAINT "journal_lines_entry_id_sort_order_key" UNIQUE (entry_id, sort_order),
  CONSTRAINT "journal_lines_id_not_null" NOT NULL id,
  CONSTRAINT "journal_lines_memo_check" CHECK ((length(memo) <= 500)),
  CONSTRAINT "journal_lines_memo_not_null" NOT NULL memo,
  CONSTRAINT "journal_lines_pkey" PRIMARY KEY (id),
  CONSTRAINT "journal_lines_sort_order_check" CHECK (((sort_order >= 0) AND (sort_order <= 999))),
  CONSTRAINT "journal_lines_sort_order_not_null" NOT NULL sort_order
);

ALTER TABLE accounting.journal_lines ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.bank_matches (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "bank_transaction_id" uuid NOT NULL,
  "journal_line_id" uuid NOT NULL,
  "amount_cents" bigint NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "created_by" uuid,
  CONSTRAINT "bank_matches_amount_cents_check" CHECK ((amount_cents >= 0)),
  CONSTRAINT "bank_matches_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "bank_matches_bank_transaction_id_fkey" FOREIGN KEY (bank_transaction_id) REFERENCES accounting.bank_transactions(id) ON DELETE RESTRICT,
  CONSTRAINT "bank_matches_bank_transaction_id_journal_line_id_key" UNIQUE (bank_transaction_id, journal_line_id),
  CONSTRAINT "bank_matches_bank_transaction_id_not_null" NOT NULL bank_transaction_id,
  CONSTRAINT "bank_matches_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "bank_matches_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "bank_matches_id_not_null" NOT NULL id,
  CONSTRAINT "bank_matches_journal_line_id_fkey" FOREIGN KEY (journal_line_id) REFERENCES accounting.journal_lines(id) ON DELETE RESTRICT,
  CONSTRAINT "bank_matches_journal_line_id_not_null" NOT NULL journal_line_id,
  CONSTRAINT "bank_matches_pkey" PRIMARY KEY (id)
);

ALTER TABLE accounting.bank_matches ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.payroll_runs (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "provider" text DEFAULT 'patriot'::text NOT NULL,
  "provider_run_id" text NOT NULL,
  "pay_date" date NOT NULL,
  "period_start" date NOT NULL,
  "period_end" date NOT NULL,
  "gross_cents" bigint NOT NULL,
  "net_cents" bigint NOT NULL,
  "employee_withholding_cents" bigint NOT NULL,
  "employer_tax_cents" bigint NOT NULL,
  "components" jsonb NOT NULL,
  "entry_id" uuid,
  "document_id" uuid,
  "ytd" jsonb,
  "status" text DEFAULT 'draft'::text NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "created_by" uuid,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  "entry_shared" boolean DEFAULT false NOT NULL,
  CONSTRAINT "payroll_runs_check" CHECK ((period_end >= period_start)),
  CONSTRAINT "payroll_runs_check1" CHECK (((status <> 'posted'::text) OR (entry_id IS NOT NULL))),
  CONSTRAINT "payroll_runs_components_check" CHECK ((jsonb_typeof(components) = 'array'::text)),
  CONSTRAINT "payroll_runs_components_not_null" NOT NULL components,
  CONSTRAINT "payroll_runs_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "payroll_runs_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "payroll_runs_document_id_fkey" FOREIGN KEY (document_id) REFERENCES accounting.documents(id) ON DELETE RESTRICT,
  CONSTRAINT "payroll_runs_employee_withholding_cents_check" CHECK ((employee_withholding_cents >= 0)),
  CONSTRAINT "payroll_runs_employee_withholding_cents_not_null" NOT NULL employee_withholding_cents,
  CONSTRAINT "payroll_runs_employer_tax_cents_check" CHECK ((employer_tax_cents >= 0)),
  CONSTRAINT "payroll_runs_employer_tax_cents_not_null" NOT NULL employer_tax_cents,
  CONSTRAINT "payroll_runs_entry_id_fkey" FOREIGN KEY (entry_id) REFERENCES accounting.journal_entries(id) ON DELETE RESTRICT,
  CONSTRAINT "payroll_runs_entry_shared_not_null" NOT NULL entry_shared,
  CONSTRAINT "payroll_runs_gross_cents_check" CHECK ((gross_cents >= 0)),
  CONSTRAINT "payroll_runs_gross_cents_not_null" NOT NULL gross_cents,
  CONSTRAINT "payroll_runs_id_not_null" NOT NULL id,
  CONSTRAINT "payroll_runs_net_cents_check" CHECK ((net_cents >= 0)),
  CONSTRAINT "payroll_runs_net_cents_not_null" NOT NULL net_cents,
  CONSTRAINT "payroll_runs_pay_date_not_null" NOT NULL pay_date,
  CONSTRAINT "payroll_runs_period_end_not_null" NOT NULL period_end,
  CONSTRAINT "payroll_runs_period_start_not_null" NOT NULL period_start,
  CONSTRAINT "payroll_runs_pkey" PRIMARY KEY (id),
  CONSTRAINT "payroll_runs_provider_check" CHECK ((provider = ANY (ARRAY['patriot'::text, 'gusto'::text]))),
  CONSTRAINT "payroll_runs_provider_not_null" NOT NULL provider,
  CONSTRAINT "payroll_runs_provider_run_id_key" UNIQUE (provider_run_id),
  CONSTRAINT "payroll_runs_provider_run_id_not_null" NOT NULL provider_run_id,
  CONSTRAINT "payroll_runs_status_check" CHECK ((status = ANY (ARRAY['draft'::text, 'posted'::text, 'void'::text]))),
  CONSTRAINT "payroll_runs_status_not_null" NOT NULL status,
  CONSTRAINT "payroll_runs_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "payroll_runs_version_check" CHECK ((version > 0)),
  CONSTRAINT "payroll_runs_version_not_null" NOT NULL version
);

ALTER TABLE accounting.payroll_runs ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.document_links (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "document_id" uuid NOT NULL,
  "entry_id" uuid,
  "bank_transaction_id" uuid,
  "reconciliation_id" uuid,
  "payroll_run_id" uuid,
  "register_id" uuid,
  "party_id" uuid,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "created_by" uuid,
  CONSTRAINT "document_links_bank_transaction_id_fkey" FOREIGN KEY (bank_transaction_id) REFERENCES accounting.bank_transactions(id) ON DELETE RESTRICT,
  CONSTRAINT "document_links_check" CHECK ((num_nonnulls(entry_id, bank_transaction_id, reconciliation_id, payroll_run_id, register_id, party_id) = 1)),
  CONSTRAINT "document_links_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "document_links_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "document_links_document_id_fkey" FOREIGN KEY (document_id) REFERENCES accounting.documents(id) ON DELETE RESTRICT,
  CONSTRAINT "document_links_document_id_not_null" NOT NULL document_id,
  CONSTRAINT "document_links_entry_id_fkey" FOREIGN KEY (entry_id) REFERENCES accounting.journal_entries(id) ON DELETE RESTRICT,
  CONSTRAINT "document_links_id_not_null" NOT NULL id,
  CONSTRAINT "document_links_party_id_fkey" FOREIGN KEY (party_id) REFERENCES accounting.parties(id) ON DELETE RESTRICT,
  CONSTRAINT "document_links_pkey" PRIMARY KEY (id),
  CONSTRAINT "document_payroll_fk" FOREIGN KEY (payroll_run_id) REFERENCES accounting.payroll_runs(id) ON DELETE RESTRICT,
  CONSTRAINT "document_reconciliation_fk" FOREIGN KEY (reconciliation_id) REFERENCES accounting.reconciliations(id) ON DELETE RESTRICT,
  CONSTRAINT "document_register_fk" FOREIGN KEY (register_id) REFERENCES accounting.registers(id) ON DELETE RESTRICT
);

ALTER TABLE accounting.document_links ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.reconciliation_items (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "reconciliation_id" uuid NOT NULL,
  "journal_line_id" uuid NOT NULL,
  "amount_cents" bigint NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "reconciliation_items_amount_cents_check" CHECK (((amount_cents <> 0) AND (amount_cents > '-9223372036854775808'::bigint))),
  CONSTRAINT "reconciliation_items_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "reconciliation_items_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "reconciliation_items_id_not_null" NOT NULL id,
  CONSTRAINT "reconciliation_items_journal_line_id_fkey" FOREIGN KEY (journal_line_id) REFERENCES accounting.journal_lines(id) ON DELETE RESTRICT,
  CONSTRAINT "reconciliation_items_journal_line_id_key" UNIQUE (journal_line_id),
  CONSTRAINT "reconciliation_items_journal_line_id_not_null" NOT NULL journal_line_id,
  CONSTRAINT "reconciliation_items_pkey" PRIMARY KEY (id),
  CONSTRAINT "reconciliation_items_reconciliation_id_fkey" FOREIGN KEY (reconciliation_id) REFERENCES accounting.reconciliations(id) ON DELETE RESTRICT,
  CONSTRAINT "reconciliation_items_reconciliation_id_not_null" NOT NULL reconciliation_id
);

ALTER TABLE accounting.reconciliation_items ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.settings (
  "id" smallint DEFAULT 1 NOT NULL,
  "owner_user_id" uuid NOT NULL,
  "primary_system" text DEFAULT 'wave'::text NOT NULL,
  "primary_system_since" date,
  "transfer_window_days" smallint DEFAULT 5 NOT NULL,
  "financial_revision" bigint DEFAULT 0 NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  "setup" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "accrual_start" date,
  CONSTRAINT "settings_accrual_start_check" CHECK (((accrual_start IS NULL) OR (EXTRACT(day FROM accrual_start) = (1)::numeric))),
  CONSTRAINT "settings_financial_revision_check" CHECK ((financial_revision >= 0)),
  CONSTRAINT "settings_financial_revision_not_null" NOT NULL financial_revision,
  CONSTRAINT "settings_id_check" CHECK ((id = 1)),
  CONSTRAINT "settings_id_not_null" NOT NULL id,
  CONSTRAINT "settings_owner_user_id_fkey" FOREIGN KEY (owner_user_id) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "settings_owner_user_id_not_null" NOT NULL owner_user_id,
  CONSTRAINT "settings_pkey" PRIMARY KEY (id),
  CONSTRAINT "settings_primary_system_check" CHECK ((primary_system = ANY (ARRAY['wave'::text, 'admin'::text]))),
  CONSTRAINT "settings_primary_system_not_null" NOT NULL primary_system,
  CONSTRAINT "settings_setup_not_null" NOT NULL setup,
  CONSTRAINT "settings_transfer_window_days_check" CHECK (((transfer_window_days >= 0) AND (transfer_window_days <= 30))),
  CONSTRAINT "settings_transfer_window_days_not_null" NOT NULL transfer_window_days,
  CONSTRAINT "settings_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "settings_version_check" CHECK ((version > 0)),
  CONSTRAINT "settings_version_not_null" NOT NULL version
);

ALTER TABLE accounting.settings ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.invoice_sources (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "name" text NOT NULL,
  "base_url" text NOT NULL,
  "api_key_encrypted" text NOT NULL,
  "key_version" smallint DEFAULT 1 NOT NULL,
  "account_map" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "party_map" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "auto_link" boolean DEFAULT true NOT NULL,
  "status" text DEFAULT 'active'::text NOT NULL,
  "last_synced_at" timestamp with time zone,
  "last_error" text DEFAULT ''::text NOT NULL,
  "lease_run_id" uuid,
  "lease_until" timestamp with time zone,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "invoice_sources_account_map_check" CHECK ((jsonb_typeof(account_map) = 'object'::text)),
  CONSTRAINT "invoice_sources_account_map_not_null" NOT NULL account_map,
  CONSTRAINT "invoice_sources_api_key_encrypted_not_null" NOT NULL api_key_encrypted,
  CONSTRAINT "invoice_sources_auto_link_not_null" NOT NULL auto_link,
  CONSTRAINT "invoice_sources_base_url_check" CHECK (((base_url ~ '^https://[^[:space:]/?#]+(/[^[:space:]?#]*[^[:space:]?#/])?$'::text) AND (length(base_url) <= 500))),
  CONSTRAINT "invoice_sources_base_url_key" UNIQUE (base_url),
  CONSTRAINT "invoice_sources_base_url_not_null" NOT NULL base_url,
  CONSTRAINT "invoice_sources_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "invoice_sources_id_not_null" NOT NULL id,
  CONSTRAINT "invoice_sources_key_version_check" CHECK ((key_version > 0)),
  CONSTRAINT "invoice_sources_key_version_not_null" NOT NULL key_version,
  CONSTRAINT "invoice_sources_last_error_check" CHECK ((length(last_error) <= 1000)),
  CONSTRAINT "invoice_sources_last_error_not_null" NOT NULL last_error,
  CONSTRAINT "invoice_sources_lease_check" CHECK (((lease_run_id IS NULL) = (lease_until IS NULL))),
  CONSTRAINT "invoice_sources_name_check" CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 120))),
  CONSTRAINT "invoice_sources_name_not_null" NOT NULL name,
  CONSTRAINT "invoice_sources_party_map_check" CHECK ((jsonb_typeof(party_map) = 'object'::text)),
  CONSTRAINT "invoice_sources_party_map_not_null" NOT NULL party_map,
  CONSTRAINT "invoice_sources_pkey" PRIMARY KEY (id),
  CONSTRAINT "invoice_sources_status_check" CHECK ((status = ANY (ARRAY['active'::text, 'paused'::text, 'auth_failed'::text, 'disconnected'::text]))),
  CONSTRAINT "invoice_sources_status_not_null" NOT NULL status,
  CONSTRAINT "invoice_sources_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "invoice_sources_version_check" CHECK ((version > 0)),
  CONSTRAINT "invoice_sources_version_not_null" NOT NULL version
);

ALTER TABLE accounting.invoice_sources ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.invoices (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "source_id" uuid NOT NULL,
  "external_id" text NOT NULL,
  "number" text DEFAULT ''::text NOT NULL,
  "project_ref" text NOT NULL,
  "project_name" text DEFAULT ''::text NOT NULL,
  "customer_name" text DEFAULT ''::text NOT NULL,
  "issue_date" date NOT NULL,
  "due_date" date,
  "status" text NOT NULL,
  "total_cents" bigint NOT NULL,
  "lines" jsonb DEFAULT '[]'::jsonb NOT NULL,
  "payments" jsonb DEFAULT '[]'::jsonb NOT NULL,
  "source_updated_at" timestamp with time zone,
  "synced_at" timestamp with time zone DEFAULT now() NOT NULL,
  "removed_at" timestamp with time zone,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "invoices_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "invoices_customer_name_check" CHECK ((length(customer_name) <= 200)),
  CONSTRAINT "invoices_customer_name_not_null" NOT NULL customer_name,
  CONSTRAINT "invoices_external_id_check" CHECK (((length(external_id) >= 1) AND (length(external_id) <= 200))),
  CONSTRAINT "invoices_external_id_not_null" NOT NULL external_id,
  CONSTRAINT "invoices_id_not_null" NOT NULL id,
  CONSTRAINT "invoices_issue_date_not_null" NOT NULL issue_date,
  CONSTRAINT "invoices_lines_check" CHECK ((jsonb_typeof(lines) = 'array'::text)),
  CONSTRAINT "invoices_lines_not_null" NOT NULL lines,
  CONSTRAINT "invoices_number_check" CHECK ((length(number) <= 100)),
  CONSTRAINT "invoices_number_not_null" NOT NULL number,
  CONSTRAINT "invoices_payments_check" CHECK ((jsonb_typeof(payments) = 'array'::text)),
  CONSTRAINT "invoices_payments_not_null" NOT NULL payments,
  CONSTRAINT "invoices_pkey" PRIMARY KEY (id),
  CONSTRAINT "invoices_project_name_check" CHECK ((length(project_name) <= 200)),
  CONSTRAINT "invoices_project_name_not_null" NOT NULL project_name,
  CONSTRAINT "invoices_project_ref_check" CHECK (((length(project_ref) >= 1) AND (length(project_ref) <= 200))),
  CONSTRAINT "invoices_project_ref_not_null" NOT NULL project_ref,
  CONSTRAINT "invoices_source_id_external_id_key" UNIQUE (source_id, external_id),
  CONSTRAINT "invoices_source_id_fkey" FOREIGN KEY (source_id) REFERENCES accounting.invoice_sources(id) ON DELETE RESTRICT,
  CONSTRAINT "invoices_source_id_not_null" NOT NULL source_id,
  CONSTRAINT "invoices_status_check" CHECK ((status = ANY (ARRAY['draft'::text, 'issued'::text, 'paid'::text, 'void'::text]))),
  CONSTRAINT "invoices_status_not_null" NOT NULL status,
  CONSTRAINT "invoices_synced_at_not_null" NOT NULL synced_at,
  CONSTRAINT "invoices_total_cents_check" CHECK ((total_cents >= 0)),
  CONSTRAINT "invoices_total_cents_not_null" NOT NULL total_cents,
  CONSTRAINT "invoices_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "invoices_version_check" CHECK ((version > 0)),
  CONSTRAINT "invoices_version_not_null" NOT NULL version
);

ALTER TABLE accounting.invoices ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.invoice_payments (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "invoice_id" uuid NOT NULL,
  "entry_id" uuid NOT NULL,
  "amount_cents" bigint NOT NULL,
  "matched_by" text NOT NULL,
  "sync_state" text DEFAULT 'pending'::text NOT NULL,
  "attempts" smallint DEFAULT 0 NOT NULL,
  "next_attempt_at" timestamp with time zone,
  "external_payment_id" text,
  "last_error" text DEFAULT ''::text NOT NULL,
  "removed_at" timestamp with time zone,
  "removed_reason" text DEFAULT ''::text NOT NULL,
  "created_by" uuid,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "invoice_payments_amount_cents_check" CHECK ((amount_cents > 0)),
  CONSTRAINT "invoice_payments_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "invoice_payments_attempts_check" CHECK ((attempts >= 0)),
  CONSTRAINT "invoice_payments_attempts_not_null" NOT NULL attempts,
  CONSTRAINT "invoice_payments_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "invoice_payments_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "invoice_payments_entry_id_fkey" FOREIGN KEY (entry_id) REFERENCES accounting.journal_entries(id) ON DELETE RESTRICT,
  CONSTRAINT "invoice_payments_entry_id_not_null" NOT NULL entry_id,
  CONSTRAINT "invoice_payments_id_not_null" NOT NULL id,
  CONSTRAINT "invoice_payments_invoice_id_fkey" FOREIGN KEY (invoice_id) REFERENCES accounting.invoices(id) ON DELETE RESTRICT,
  CONSTRAINT "invoice_payments_invoice_id_not_null" NOT NULL invoice_id,
  CONSTRAINT "invoice_payments_last_error_check" CHECK ((length(last_error) <= 1000)),
  CONSTRAINT "invoice_payments_last_error_not_null" NOT NULL last_error,
  CONSTRAINT "invoice_payments_matched_by_check" CHECK ((matched_by = ANY (ARRAY['rule'::text, 'owner'::text, 'settle'::text]))),
  CONSTRAINT "invoice_payments_matched_by_not_null" NOT NULL matched_by,
  CONSTRAINT "invoice_payments_pkey" PRIMARY KEY (id),
  CONSTRAINT "invoice_payments_removed_check" CHECK ((((sync_state <> ALL (ARRAY['removing'::text, 'removed'::text])) OR (removed_at IS NOT NULL)) AND ((removed_at IS NULL) OR (length(btrim(removed_reason)) > 0)))),
  CONSTRAINT "invoice_payments_removed_reason_not_null" NOT NULL removed_reason,
  CONSTRAINT "invoice_payments_sync_state_check" CHECK ((sync_state = ANY (ARRAY['pending'::text, 'synced'::text, 'removing'::text, 'removed'::text, 'failed'::text]))),
  CONSTRAINT "invoice_payments_sync_state_not_null" NOT NULL sync_state,
  CONSTRAINT "invoice_payments_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "invoice_payments_version_check" CHECK ((version > 0)),
  CONSTRAINT "invoice_payments_version_not_null" NOT NULL version
);

ALTER TABLE accounting.invoice_payments ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.earned_work (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "source_id" uuid NOT NULL,
  "kind" text NOT NULL,
  "external_ref" text NOT NULL,
  "project_ref" text NOT NULL,
  "earned_from" date NOT NULL,
  "earned_to" date NOT NULL,
  "amount_cents" bigint NOT NULL,
  "synced_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "earned_work_amount_cents_check" CHECK ((amount_cents > 0)),
  CONSTRAINT "earned_work_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "earned_work_dates_check" CHECK ((earned_to >= earned_from)),
  CONSTRAINT "earned_work_earned_from_not_null" NOT NULL earned_from,
  CONSTRAINT "earned_work_earned_to_not_null" NOT NULL earned_to,
  CONSTRAINT "earned_work_external_ref_check" CHECK (((length(external_ref) >= 1) AND (length(external_ref) <= 200))),
  CONSTRAINT "earned_work_external_ref_not_null" NOT NULL external_ref,
  CONSTRAINT "earned_work_id_not_null" NOT NULL id,
  CONSTRAINT "earned_work_kind_check" CHECK ((kind = ANY (ARRAY['time'::text, 'scheduled'::text]))),
  CONSTRAINT "earned_work_kind_not_null" NOT NULL kind,
  CONSTRAINT "earned_work_pkey" PRIMARY KEY (id),
  CONSTRAINT "earned_work_project_ref_check" CHECK (((length(project_ref) >= 1) AND (length(project_ref) <= 200))),
  CONSTRAINT "earned_work_project_ref_not_null" NOT NULL project_ref,
  CONSTRAINT "earned_work_source_id_fkey" FOREIGN KEY (source_id) REFERENCES accounting.invoice_sources(id) ON DELETE RESTRICT,
  CONSTRAINT "earned_work_source_id_kind_external_ref_key" UNIQUE (source_id, kind, external_ref),
  CONSTRAINT "earned_work_source_id_not_null" NOT NULL source_id,
  CONSTRAINT "earned_work_synced_at_not_null" NOT NULL synced_at
);

ALTER TABLE accounting.earned_work ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.tax_adjustments (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "tax_year" smallint NOT NULL,
  "concept" text NOT NULL,
  "effective_date" date NOT NULL,
  "amount_cents" bigint NOT NULL,
  "reason" text NOT NULL,
  "document_id" uuid,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "created_by" uuid,
  CONSTRAINT "tax_adjustments_amount_cents_check" CHECK ((amount_cents <> 0)),
  CONSTRAINT "tax_adjustments_amount_cents_not_null" NOT NULL amount_cents,
  CONSTRAINT "tax_adjustments_check" CHECK ((EXTRACT(year FROM effective_date) = (tax_year)::numeric)),
  CONSTRAINT "tax_adjustments_concept_not_null" NOT NULL concept,
  CONSTRAINT "tax_adjustments_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "tax_adjustments_created_by_fkey" FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE RESTRICT,
  CONSTRAINT "tax_adjustments_document_id_fkey" FOREIGN KEY (document_id) REFERENCES accounting.documents(id) ON DELETE RESTRICT,
  CONSTRAINT "tax_adjustments_effective_date_not_null" NOT NULL effective_date,
  CONSTRAINT "tax_adjustments_id_not_null" NOT NULL id,
  CONSTRAINT "tax_adjustments_pkey" PRIMARY KEY (id),
  CONSTRAINT "tax_adjustments_reason_check" CHECK ((length(TRIM(BOTH FROM reason)) > 0)),
  CONSTRAINT "tax_adjustments_reason_not_null" NOT NULL reason,
  CONSTRAINT "tax_adjustments_tax_year_check" CHECK (((tax_year >= 1900) AND (tax_year <= 2100))),
  CONSTRAINT "tax_adjustments_tax_year_not_null" NOT NULL tax_year
);

ALTER TABLE accounting.tax_adjustments ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.tax_links (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "tax_estimate_id" uuid NOT NULL,
  "tax_year" smallint NOT NULL,
  "cutoff_mode" text NOT NULL,
  "cutoff_date" date,
  "forecast_method" text NOT NULL,
  "forecast_inputs" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "inputs" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "results" jsonb DEFAULT '{}'::jsonb NOT NULL,
  "financial_revision" bigint DEFAULT '-1'::integer NOT NULL,
  "status" text DEFAULT 'stale'::text NOT NULL,
  "error" text,
  "computed_at" timestamp with time zone,
  "version" integer DEFAULT 1 NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "tax_links_check" CHECK (((cutoff_mode <> 'fixed'::text) OR (cutoff_date IS NOT NULL))),
  CONSTRAINT "tax_links_check1" CHECK (((cutoff_date IS NULL) OR (EXTRACT(year FROM cutoff_date) = (tax_year)::numeric))),
  CONSTRAINT "tax_links_created_at_not_null" NOT NULL created_at,
  CONSTRAINT "tax_links_cutoff_mode_check" CHECK ((cutoff_mode = ANY (ARRAY['today'::text, 'fixed'::text]))),
  CONSTRAINT "tax_links_cutoff_mode_not_null" NOT NULL cutoff_mode,
  CONSTRAINT "tax_links_financial_revision_not_null" NOT NULL financial_revision,
  CONSTRAINT "tax_links_forecast_inputs_not_null" NOT NULL forecast_inputs,
  CONSTRAINT "tax_links_forecast_method_check" CHECK ((forecast_method = ANY (ARRAY['manual'::text, 'average_months'::text, 'prior_year_pattern'::text]))),
  CONSTRAINT "tax_links_forecast_method_not_null" NOT NULL forecast_method,
  CONSTRAINT "tax_links_id_not_null" NOT NULL id,
  CONSTRAINT "tax_links_inputs_not_null" NOT NULL inputs,
  CONSTRAINT "tax_links_pkey" PRIMARY KEY (id),
  CONSTRAINT "tax_links_results_not_null" NOT NULL results,
  CONSTRAINT "tax_links_status_check" CHECK ((status = ANY (ARRAY['fresh'::text, 'stale'::text, 'error'::text]))),
  CONSTRAINT "tax_links_status_not_null" NOT NULL status,
  CONSTRAINT "tax_links_tax_estimate_id_fkey" FOREIGN KEY (tax_estimate_id) REFERENCES tax_estimates(id) ON DELETE RESTRICT,
  CONSTRAINT "tax_links_tax_estimate_id_key" UNIQUE (tax_estimate_id),
  CONSTRAINT "tax_links_tax_estimate_id_not_null" NOT NULL tax_estimate_id,
  CONSTRAINT "tax_links_tax_year_check" CHECK (((tax_year >= 1900) AND (tax_year <= 2100))),
  CONSTRAINT "tax_links_tax_year_not_null" NOT NULL tax_year,
  CONSTRAINT "tax_links_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "tax_links_version_not_null" NOT NULL version
);

ALTER TABLE accounting.tax_links ENABLE ROW LEVEL SECURITY;

CREATE TABLE accounting.tax_mappings (
  "id" uuid DEFAULT gen_random_uuid() NOT NULL,
  "tax_year" smallint NOT NULL,
  "account_id" uuid NOT NULL,
  "concept" text NOT NULL,
  "deductible_bps" integer DEFAULT 10000 NOT NULL,
  "separately_stated" boolean DEFAULT false NOT NULL,
  "notes" text DEFAULT ''::text NOT NULL,
  "version" integer DEFAULT 1 NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "tax_mappings_account_id_fkey" FOREIGN KEY (account_id) REFERENCES accounting.accounts(id) ON DELETE RESTRICT,
  CONSTRAINT "tax_mappings_account_id_not_null" NOT NULL account_id,
  CONSTRAINT "tax_mappings_concept_not_null" NOT NULL concept,
  CONSTRAINT "tax_mappings_deductible_bps_check" CHECK (((deductible_bps >= 0) AND (deductible_bps <= 10000))),
  CONSTRAINT "tax_mappings_deductible_bps_not_null" NOT NULL deductible_bps,
  CONSTRAINT "tax_mappings_id_not_null" NOT NULL id,
  CONSTRAINT "tax_mappings_notes_not_null" NOT NULL notes,
  CONSTRAINT "tax_mappings_pkey" PRIMARY KEY (id),
  CONSTRAINT "tax_mappings_separately_stated_not_null" NOT NULL separately_stated,
  CONSTRAINT "tax_mappings_tax_year_account_id_key" UNIQUE (tax_year, account_id),
  CONSTRAINT "tax_mappings_tax_year_check" CHECK (((tax_year >= 1900) AND (tax_year <= 2100))),
  CONSTRAINT "tax_mappings_tax_year_not_null" NOT NULL tax_year,
  CONSTRAINT "tax_mappings_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "tax_mappings_version_not_null" NOT NULL version
);

ALTER TABLE accounting.tax_mappings ENABLE ROW LEVEL SECURITY;

CREATE TABLE public.business_profile (
  "id" smallint DEFAULT 1 NOT NULL,
  "legal_name" text NOT NULL,
  "dba" text,
  "entity_type" text NOT NULL,
  "ein" text,
  "formation_date" date,
  "state_of_formation" text,
  "address" jsonb,
  "phone" text,
  "email" text,
  "tax_classification" text NOT NULL,
  "tax_classification_since" smallint,
  "home_state" text,
  "is_sstb" boolean DEFAULT false NOT NULL,
  "fiscal_year_start_month" smallint DEFAULT 1 NOT NULL,
  "books_timezone" text DEFAULT 'America/Phoenix'::text NOT NULL,
  "earliest_history_date" date DEFAULT '2022-12-31'::date NOT NULL,
  "owner_name" text,
  "owner_title" text,
  "accountant_name" text,
  "accountant_email" text,
  "default_email_account_id" uuid,
  "version" integer DEFAULT 1 NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT "business_profile_address_check" CHECK (((address IS NULL) OR (jsonb_typeof(address) = 'object'::text))),
  CONSTRAINT "business_profile_books_timezone_not_null" NOT NULL books_timezone,
  CONSTRAINT "business_profile_earliest_history_date_not_null" NOT NULL earliest_history_date,
  CONSTRAINT "business_profile_ein_check" CHECK (((ein IS NULL) OR (ein ~ '^[0-9]{2}-?[0-9]{7}$'::text))),
  CONSTRAINT "business_profile_entity_type_check" CHECK ((entity_type = ANY (ARRAY['llc'::text, 'corporation'::text, 'sole_proprietorship'::text, 'partnership'::text]))),
  CONSTRAINT "business_profile_entity_type_not_null" NOT NULL entity_type,
  CONSTRAINT "business_profile_fiscal_year_start_month_check" CHECK (((fiscal_year_start_month >= 1) AND (fiscal_year_start_month <= 12))),
  CONSTRAINT "business_profile_fiscal_year_start_month_not_null" NOT NULL fiscal_year_start_month,
  CONSTRAINT "business_profile_id_check" CHECK ((id = 1)),
  CONSTRAINT "business_profile_id_not_null" NOT NULL id,
  CONSTRAINT "business_profile_is_sstb_not_null" NOT NULL is_sstb,
  CONSTRAINT "business_profile_legal_name_check" CHECK (((length(btrim(legal_name)) >= 1) AND (length(btrim(legal_name)) <= 200))),
  CONSTRAINT "business_profile_legal_name_not_null" NOT NULL legal_name,
  CONSTRAINT "business_profile_pkey" PRIMARY KEY (id),
  CONSTRAINT "business_profile_tax_classification_check" CHECK ((tax_classification = ANY (ARRAY['disregarded'::text, 's_corp'::text, 'c_corp'::text, 'partnership'::text]))),
  CONSTRAINT "business_profile_tax_classification_not_null" NOT NULL tax_classification,
  CONSTRAINT "business_profile_tax_classification_since_check" CHECK (((tax_classification_since >= 1900) AND (tax_classification_since <= 2100))),
  CONSTRAINT "business_profile_updated_at_not_null" NOT NULL updated_at,
  CONSTRAINT "business_profile_version_check" CHECK ((version > 0)),
  CONSTRAINT "business_profile_version_not_null" NOT NULL version
);

ALTER TABLE public.business_profile ENABLE ROW LEVEL SECURITY;

CREATE UNIQUE INDEX accounts_wave_name ON accounting.accounts USING btree (((external_names ->> 'wave'::text))) WHERE ((external_names ->> 'wave'::text) IS NOT NULL);

CREATE INDEX audit_operation ON accounting.audit_log USING btree (operation_id, id);

CREATE INDEX audit_row ON accounting.audit_log USING btree (table_name, row_id, id DESC);

CREATE UNIQUE INDEX bank_accounts_one_open_link ON accounting.bank_accounts USING btree (account_id) WHERE (NOT is_closed);

CREATE INDEX bank_matches_line ON accounting.bank_matches USING btree (journal_line_id);

CREATE INDEX bank_transactions_descriptor ON accounting.bank_transactions USING btree (descriptor_key, posted_date);

CREATE INDEX bank_transactions_review ON accounting.bank_transactions USING btree (bank_account_id, review, posted_date);

CREATE UNIQUE INDEX document_link_unique ON accounting.document_links USING btree (document_id, COALESCE(entry_id, bank_transaction_id, reconciliation_id, payroll_run_id, register_id, party_id));

CREATE INDEX documents_hash ON accounting.documents USING btree (sha256);

CREATE INDEX earned_work_dates ON accounting.earned_work USING btree (source_id, earned_from);

CREATE INDEX entries_date ON accounting.journal_entries USING btree (entry_date, id);

CREATE INDEX entries_descriptor ON accounting.journal_entries USING btree (descriptor_key, entry_date DESC) WHERE (descriptor_key IS NOT NULL);

CREATE INDEX entries_pair ON accounting.journal_entries USING btree (pair_entry_id) WHERE (pair_entry_id IS NOT NULL);

CREATE INDEX entries_payee ON accounting.journal_entries USING btree (payee_id) WHERE (payee_id IS NOT NULL);

CREATE INDEX entries_reverses ON accounting.journal_entries USING btree (reverses_entry_id) WHERE (reverses_entry_id IS NOT NULL);

CREATE INDEX entries_review ON accounting.journal_entries USING btree (entry_date DESC, id) WHERE (status = 'draft'::text OR (status = 'posted'::text AND review_pending));

CREATE INDEX invoice_payments_entry ON accounting.invoice_payments USING btree (entry_id);

CREATE UNIQUE INDEX invoice_payments_live ON accounting.invoice_payments USING btree (invoice_id, entry_id) WHERE (removed_at IS NULL);

CREATE INDEX invoice_payments_outbox ON accounting.invoice_payments USING btree (next_attempt_at) WHERE (sync_state = ANY (ARRAY['pending'::text, 'removing'::text]));

CREATE INDEX invoices_project ON accounting.invoices USING btree (source_id, project_ref);

CREATE INDEX lines_account ON accounting.journal_lines USING btree (account_id, entry_id);

CREATE INDEX payroll_runs_entry ON accounting.payroll_runs USING btree (entry_id) WHERE (entry_id IS NOT NULL);

CREATE UNIQUE INDEX payroll_runs_entry_single ON accounting.payroll_runs USING btree (entry_id) WHERE (NOT entry_shared);

CREATE INDEX tax_adjustments_year_date ON accounting.tax_adjustments USING btree (tax_year, effective_date);

CREATE OR REPLACE FUNCTION accounting.accrual_lines(params jsonb, boundaries date[])
 RETURNS TABLE(id uuid, entry_id uuid, entry_date date, account_id uuid, amount_cents bigint, payee_id uuid, memo text, sort_order integer, kind text, ref uuid)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- The accrual view's adjustment lines, computed from the source mirror, earned work and deposit links. Nothing here is ever posted.
-- Every synthetic entry balances on its own:
--  * per source project and day: revenue credits for what was earned that day, receivable debits for invoices issued that day, and the
--    change in the project's contract position (earned less billed) as Unbilled work when positive or Billed in advance when negative;
--  * per linked deposit: the deposit's cash revenue taken back (its credit lines, mapped revenue accounts first) against the receivable;
--  * before the accrual start: one opening set dated the day before, with the offset in opening retained earnings, so the cash books'
--    earlier revenue is never counted twice.
-- Straight-line items (retainers, dated fees) earn day by day with cumulative rounding, emitted in segments that end on the given
-- boundary dates, so any sum the reports take between those dates is exact to the cent.
DECLARE cutover date; receivable uuid; unbilled uuid; deferred uuid; opening uuid; suspense uuid; last_day date;
 working boolean:=coalesce(params->>'mode','posted')='working';
BEGIN
 SELECT s.accrual_start INTO cutover FROM accounting.settings s WHERE s.id=1;
 SELECT a.id INTO receivable FROM accounting.accounts a WHERE a.system_purpose='accounts_receivable';
 SELECT a.id INTO unbilled FROM accounting.accounts a WHERE a.system_purpose='unbilled_revenue';
 SELECT a.id INTO deferred FROM accounting.accounts a WHERE a.system_purpose='deferred_revenue';
 SELECT a.id INTO opening FROM accounting.accounts a WHERE a.system_purpose='opening_retained_earnings';
 SELECT a.id INTO suspense FROM accounting.accounts a WHERE a.system_purpose='uncategorized_income';
 IF cutover IS NULL OR receivable IS NULL OR unbilled IS NULL OR deferred IS NULL OR opening IS NULL OR suspense IS NULL THEN RAISE EXCEPTION 'ACCT_ACCRUAL_NOT_SET_UP'; END IF;
 last_day:=(SELECT max(b) FROM unnest(boundaries) b);
 IF last_day IS NULL OR last_day<cutover-1 THEN RETURN; END IF;
 RETURN QUERY
 WITH billed_lines AS (
  SELECT i.id invoice_id,i.source_id,i.project_ref,i.issue_date,l->>'type' line_type,(l->>'amount_cents')::bigint amount,(l->>'service_from')::date service_from,(l->>'service_to')::date service_to
  FROM accounting.invoices i CROSS JOIN LATERAL jsonb_array_elements(i.lines) l
  WHERE i.removed_at IS NULL AND i.status IN ('issued','paid')
 ), items AS (
  -- What earns: every billed line except hourly ones (the time an hourly line bills is earned when worked, from earned work), plus
  -- earned work itself. Fixed and recurring lines with service dates earn across them; everything else on its issue date.
  SELECT b.source_id,b.project_ref,b.line_type,
   CASE WHEN b.line_type IN ('fixed','recurring') AND b.service_from IS NOT NULL THEN b.service_from ELSE b.issue_date END f,
   CASE WHEN b.line_type IN ('fixed','recurring') AND b.service_from IS NOT NULL THEN b.service_to ELSE b.issue_date END t,
   b.amount,CASE WHEN b.line_type IN ('fixed','recurring') AND b.service_from IS NOT NULL THEN 'retainer' ELSE 'invoice' END origin
  FROM billed_lines b WHERE b.line_type<>'hourly' AND b.amount<>0
  UNION ALL
  SELECT w.source_id,w.project_ref,CASE w.kind WHEN 'time' THEN 'hourly' ELSE 'recurring' END,w.earned_from,w.earned_to,w.amount_cents,CASE w.kind WHEN 'time' THEN 'time' ELSE 'retainer' END
  FROM accounting.earned_work w
 ), earned AS (
  SELECT it.source_id,it.project_ref,it.line_type,it.origin,greatest(seg.d,cutover-1) d,sum(
   (CASE WHEN seg.d>=it.t THEN it.amount ELSE round(it.amount*((seg.d-it.f)+1)::numeric/((it.t-it.f)+1))::bigint END)
   -(CASE WHEN seg.prior<it.f THEN 0 WHEN seg.prior>=it.t THEN it.amount ELSE round(it.amount*((seg.prior-it.f)+1)::numeric/((it.t-it.f)+1))::bigint END))::bigint cents
  FROM items it CROSS JOIN LATERAL (
   SELECT x.d,coalesce(lag(x.d) OVER (ORDER BY x.d),it.f-1) prior FROM (
    SELECT b d FROM unnest(boundaries||(cutover-1)) b WHERE b>=it.f AND b<it.t
    UNION SELECT it.t) x) seg
  WHERE seg.d<=last_day
  GROUP BY 1,2,3,4,5
 ), billed AS (
  SELECT i.id invoice_id,i.source_id,i.project_ref,greatest(i.issue_date,cutover-1) d,i.total_cents cents
  FROM accounting.invoices i WHERE i.removed_at IS NULL AND i.status IN ('issued','paid') AND i.issue_date<=last_day
 ), positions AS (
  SELECT p.source_id,p.project_ref,p.d,sum(p.earned)::bigint earned,sum(p.billed)::bigint billed FROM (
   SELECT e.source_id,e.project_ref,e.d,e.cents earned,0::bigint billed FROM earned e
   UNION ALL SELECT b.source_id,b.project_ref,b.d,0,b.cents FROM billed b) p
  GROUP BY 1,2,3
 ), contract AS (
  -- The project's position after each day, and before it: only the change in its positive part is unbilled, in its negative part deferred.
  SELECT c.*,
   sum(c.earned-c.billed) OVER (PARTITION BY c.source_id,c.project_ref ORDER BY c.d ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) after_day,
   coalesce(sum(c.earned-c.billed) OVER (PARTITION BY c.source_id,c.project_ref ORDER BY c.d ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0) before_day
  FROM positions c
 ), projects AS (
  SELECT s.id source_id,k.key project_ref,CASE WHEN k.value#>>'{}' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN (k.value#>>'{}')::uuid END party_id
  FROM accounting.invoice_sources s CROSS JOIN LATERAL jsonb_each(s.party_map) k
 ), names AS (
  SELECT i.source_id,i.project_ref,max(nullif(i.project_name,'')) project_name FROM accounting.invoices i GROUP BY 1,2
 ), project_lines AS (
  SELECT e.source_id,e.project_ref,e.d,
   CASE WHEN e.d<cutover THEN opening ELSE coalesce((SELECT a.id FROM accounting.accounts a JOIN accounting.invoice_sources s ON s.id=e.source_id WHERE a.id::text=s.account_map->>e.line_type),suspense) END account_id,
   -e.cents amount,CASE WHEN e.d<cutover THEN 'opening' ELSE e.origin END kind,NULL::uuid ref,1 n
  FROM earned e WHERE e.cents<>0
  UNION ALL SELECT b.source_id,b.project_ref,b.d,receivable,b.cents,CASE WHEN b.d<cutover THEN 'opening' ELSE 'billing' END,b.invoice_id,2 FROM billed b WHERE b.cents<>0
  UNION ALL SELECT c.source_id,c.project_ref,c.d,unbilled,greatest(c.after_day,0)-greatest(c.before_day,0),'contract',NULL,3 FROM contract c WHERE greatest(c.after_day,0)<>greatest(c.before_day,0)
  UNION ALL SELECT c.source_id,c.project_ref,c.d,deferred,-(greatest(-c.after_day,0)-greatest(-c.before_day,0)),'contract',NULL,4 FROM contract c WHERE greatest(-c.after_day,0)<>greatest(-c.before_day,0)
 ), links AS (
  -- Links that count, whose deposit is in this report's books (posted, or a balanced draft in working mode), in link order per deposit.
  SELECT p.id link_id,p.invoice_id,p.entry_id,p.amount_cents,e.entry_date,e.payee_id,i.source_id,i.number,
   sum(p.amount_cents) OVER (PARTITION BY p.entry_id ORDER BY p.created_at,p.id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)-p.amount_cents link_from
  FROM accounting.live_invoice_payments() lp JOIN accounting.invoice_payments p ON p.id=lp.id
  JOIN accounting.journal_entries e ON e.id=p.entry_id JOIN accounting.invoices i ON i.id=p.invoice_id
  WHERE (e.status='posted' OR (working AND e.status='draft' AND (SELECT count(*)>=2 AND coalesce(sum(bl.amount_cents),0)=0 FROM accounting.journal_lines bl WHERE bl.entry_id=e.id)))
   AND e.entry_date<=last_day
 ), credits AS (
  -- A deposit's credit lines, the source's mapped revenue accounts first, laid end to end.
  SELECT l.entry_id,l.account_id,-l.amount_cents credit,
   sum(-l.amount_cents) OVER (PARTITION BY l.entry_id ORDER BY (EXISTS(SELECT 1 FROM accounting.invoice_sources s,jsonb_each_text(s.account_map) m WHERE m.value=l.account_id::text)) DESC,l.sort_order,l.id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)+l.amount_cents credit_from
  FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id
  WHERE l.amount_cents<0 AND a.subtype NOT IN ('bank','cash','card') AND l.entry_id IN (SELECT k.entry_id FROM links k)
 ), applied AS (
  -- Each link takes back the stretch of credit it covers; a link beyond what the deposit now credits takes back only what is there.
  SELECT k.link_id,k.invoice_id,k.entry_id,k.entry_date,k.payee_id,k.number,c.account_id,
   greatest(least(k.link_from+k.amount_cents,c.credit_from+c.credit)-greatest(k.link_from,c.credit_from),0) cents
  FROM links k JOIN credits c ON c.entry_id=k.entry_id
 ), collections AS (
  SELECT a.link_id,a.invoice_id,a.number,a.payee_id,greatest(a.entry_date,cutover-1) d,CASE WHEN a.entry_date<cutover THEN opening ELSE a.account_id END account_id,a.cents
  FROM applied a WHERE a.cents>0
 ), source_collected AS (
  -- Before the accrual start the source's own payment record stands in for links the books never made.
  SELECT i.id invoice_id,i.number,greatest(
   coalesce((SELECT sum((pay->>'amount_cents')::bigint) FROM jsonb_array_elements(i.payments) pay WHERE (pay->>'paid_date')::date<cutover),0)
   -coalesce((SELECT sum(c.cents) FROM collections c WHERE c.invoice_id=i.id AND c.d<cutover),0),0)::bigint cents
  FROM accounting.invoices i WHERE i.removed_at IS NULL AND i.status IN ('issued','paid') AND i.issue_date<cutover
 ), all_lines AS (
  SELECT 'project:'||pl.source_id||':'||pl.project_ref||':'||pl.d entry_key,pl.d,pl.account_id,pl.amount,pr.party_id,
   CASE WHEN pl.d<cutover THEN 'Accrual opening balance' ELSE 'Accrual: '||coalesce(nm.project_name,pl.project_ref) END memo,pl.n,pl.kind,pl.ref
  FROM project_lines pl LEFT JOIN projects pr ON pr.source_id=pl.source_id AND pr.project_ref=pl.project_ref LEFT JOIN names nm ON nm.source_id=pl.source_id AND nm.project_ref=pl.project_ref
  WHERE pl.amount<>0
  UNION ALL SELECT 'link:'||c.link_id,c.d,c.account_id,c.cents,c.payee_id,'Accrual: '||coalesce(nullif(c.number,''),'invoice')||' paid',1,CASE WHEN c.d<cutover THEN 'opening' ELSE 'collection' END,NULL FROM collections c
  UNION ALL SELECT 'link:'||c.link_id,c.d,receivable,-sum(c.cents)::bigint,max(c.payee_id::text)::uuid,'Accrual: '||coalesce(nullif(max(c.number),''),'invoice')||' paid',2,CASE WHEN c.d<cutover THEN 'opening' ELSE 'collection' END,c.invoice_id FROM collections c GROUP BY c.link_id,c.d,c.invoice_id
  UNION ALL SELECT 'collected:'||s.invoice_id,cutover-1,opening,s.cents,NULL,'Accrual opening balance',1,'opening',NULL FROM source_collected s WHERE s.cents>0
  UNION ALL SELECT 'collected:'||s.invoice_id,cutover-1,receivable,-s.cents,NULL,'Accrual opening balance',2,'opening',s.invoice_id FROM source_collected s WHERE s.cents>0
 )
 SELECT md5('accrual-line:'||l.entry_key||':'||l.account_id||':'||l.n||':'||coalesce(l.ref::text,''))::uuid,md5('accrual:'||l.entry_key)::uuid,l.d,l.account_id,l.amount::bigint,l.party_id,l.memo,l.n::integer,l.kind,l.ref
 FROM all_lines l WHERE l.amount<>0;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.accrual_summary(params jsonb, start_date date, end_date date, boundaries date[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- What the accrual view rests on, said plainly so it is never silently wrong: where it starts, what was earned in the range by kind,
-- the receivable split from customer credits, and every gap that would make it double count or miss revenue.
DECLARE cutover date; result jsonb;
BEGIN
 SELECT s.accrual_start INTO cutover FROM accounting.settings s WHERE s.id=1;
 WITH lines AS (SELECT * FROM accounting.accrual_lines(params,boundaries)),
 clients AS (SELECT DISTINCT (k.value#>>'{}') party FROM accounting.invoice_sources s CROSS JOIN LATERAL jsonb_each(s.party_map) k),
 receivables AS (SELECT l.ref invoice_id,sum(l.amount_cents) cents FROM lines l JOIN accounting.accounts a ON a.id=l.account_id
  WHERE a.system_purpose='accounts_receivable' AND l.entry_date<=end_date AND l.ref IS NOT NULL GROUP BY l.ref),
 deposits AS (
  -- Client money since the start that no invoice link accounts for: the cash books count it as income, and so may the accrual view.
  SELECT e.id,(SELECT -sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND l.amount_cents<0 AND a.type='income')
   -coalesce((SELECT sum(p.amount_cents) FROM accounting.live_invoice_payments() p WHERE p.entry_id=e.id),0) cents
  FROM accounting.journal_entries e
  WHERE e.payee_id::text IN (SELECT party FROM clients) AND e.entry_date BETWEEN greatest(start_date,cutover) AND end_date
   AND (e.status='posted' OR (params->>'mode'='working' AND e.status='draft')) AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=e.id)
 )
 SELECT jsonb_build_object(
  'accrual_start',cutover,
  'partial',start_date<cutover,
  'earned',(SELECT jsonb_build_object('time_cents',coalesce(sum(-l.amount_cents) FILTER(WHERE l.kind='time'),0)::text,'retainer_cents',coalesce(sum(-l.amount_cents) FILTER(WHERE l.kind='retainer'),0)::text,
    'invoice_cents',coalesce(sum(-l.amount_cents) FILTER(WHERE l.kind='invoice'),0)::text,'collected_back_cents',coalesce(sum(-l.amount_cents) FILTER(WHERE l.kind='collection'),0)::text)
   FROM lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE a.type='income' AND l.entry_date BETWEEN start_date AND end_date),
  'receivable_cents',(SELECT coalesce(sum(cents) FILTER(WHERE cents>0),0)::text FROM receivables),
  'customer_credit_cents',(SELECT coalesce(-sum(cents) FILTER(WHERE cents<0),0)::text FROM receivables),
  'unlinked_client_deposits',(SELECT jsonb_build_object('count',count(*),'cents',coalesce(sum(cents),0)::text) FROM deposits WHERE cents>0),
  'paid_at_source_unlinked',(SELECT jsonb_build_object('count',count(*),'cents',coalesce(sum(i.total_cents-coalesce(lk.cents,0)),0)::text)
   FROM accounting.invoices i LEFT JOIN (SELECT p.invoice_id,sum(p.amount_cents) cents FROM accounting.live_invoice_payments() p GROUP BY 1) lk ON lk.invoice_id=i.id
   WHERE i.removed_at IS NULL AND i.status='paid' AND i.issue_date>=cutover AND i.issue_date<=end_date AND coalesce(lk.cents,0)<i.total_cents),
  'unmapped_line_types',(SELECT coalesce(jsonb_agg(DISTINCT l->>'type'),'[]') FROM accounting.invoices i JOIN accounting.invoice_sources s ON s.id=i.source_id CROSS JOIN LATERAL jsonb_array_elements(i.lines) l
   WHERE i.removed_at IS NULL AND i.status IN ('issued','paid') AND NOT s.account_map ? (l->>'type')),
  'unmapped_projects',(SELECT count(DISTINCT (i.source_id,i.project_ref)) FROM accounting.invoices i JOIN accounting.invoice_sources s ON s.id=i.source_id
   WHERE i.removed_at IS NULL AND NOT s.party_map ? i.project_ref),
  'links_beyond_deposit',(SELECT count(*) FROM (SELECT p.entry_id FROM accounting.live_invoice_payments() p GROUP BY p.entry_id
   HAVING sum(p.amount_cents)>coalesce((SELECT -sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=p.entry_id AND l.amount_cents<0 AND a.subtype NOT IN ('bank','cash','card')),0)) x),
  'ended_links',(SELECT count(*) FROM accounting.invoice_payments p WHERE p.removed_at IS NOT NULL AND p.removed_reason IN ('Invoice removed at the source','Invoice voided at the source','Deposit discarded or reversed')),
  'stale_sources',(SELECT count(*) FROM accounting.invoice_sources s WHERE s.status='active' AND (s.last_synced_at IS NULL OR s.last_synced_at<now()-interval '24 hours')),
  'changed_after_lock',(SELECT count(*) FROM accounting.invoices i JOIN accounting.periods pr ON pr.status='locked' AND i.issue_date BETWEEN pr.month AND (pr.month+interval '1 month - 1 day')::date
   WHERE i.issue_date>=cutover AND i.updated_at>pr.locked_at)
 ) INTO result;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.apply_treatment(entry uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE e accounting.journal_entries; bank accounting.journal_lines; candidate jsonb; previous jsonb; result jsonb; party uuid; category uuid;
BEGIN
 SELECT * INTO e FROM accounting.journal_entries WHERE id=entry;
 IF e.status<>'draft' THEN RETURN jsonb_build_object('id',entry,'version',e.version); END IF;
 SELECT l.* INTO bank FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=entry AND a.subtype IN ('bank','cash','card');
 IF NOT FOUND THEN RETURN jsonb_build_object('id',entry,'version',e.version); END IF;
 SELECT party_id INTO party FROM accounting.payee_aliases a WHERE enabled AND ((match_kind='key' AND pattern=e.descriptor_key) OR (match_kind='exact' AND upper(pattern)=upper(regexp_replace(btrim(coalesce(e.source_description,e.memo)),'\s+',' ','g'))) OR (match_kind='prefix' AND left(upper(regexp_replace(btrim(coalesce(e.source_description,e.memo)),'\s+',' ','g')),length(pattern))=upper(pattern)))
 ORDER BY CASE match_kind WHEN 'key' THEN 0 WHEN 'exact' THEN 1 ELSE 2 END,length(pattern) DESC,id LIMIT 1;
 IF party IS NOT NULL THEN UPDATE accounting.journal_entries SET payee_id=party WHERE id=entry RETURNING * INTO e; END IF;
 candidate:=accounting.rule_candidate(entry);
 IF candidate IS NOT NULL AND (candidate->>'eligible')::boolean THEN
  IF candidate->'actions'?'splits' THEN
   -- A split can round one share of a cents-sized charge to nothing. That charge waits for a person: a failure
   -- here would undo the whole sync batch, and every later run would stop at the same charge (Nov 2026).
   BEGIN
    result:=accounting.ledger_command(jsonb_build_object('type','entry.split','id',entry,'expected_version',e.version,'splits',candidate->'actions'->'splits','memo',coalesce(candidate->'actions'->>'memo',e.memo),'payee_id',coalesce(candidate->'actions'->>'payee_id',e.payee_id::text)));
   EXCEPTION WHEN raise_exception THEN
    IF SQLERRM<>'ACCT_INVALID_SPLIT' THEN RAISE; END IF;
    candidate:=NULL;
   END;
  ELSE
   result:=accounting.ledger_command(jsonb_build_object('type','entry.categorize','id',entry,'expected_version',e.version,'account_id',candidate->'actions'->>'account_id','memo',coalesce(candidate->'actions'->>'memo',e.memo),'payee_id',coalesce(candidate->'actions'->>'payee_id',e.payee_id::text)));
  END IF;
 END IF;
 IF candidate IS NOT NULL AND (candidate->>'eligible')::boolean THEN
  UPDATE accounting.journal_entries SET applied_rule_id=(candidate->>'rule_id')::uuid,fill_source='rule',category_source='rule',category_actor=NULL WHERE id=entry RETURNING * INTO e;
  INSERT INTO accounting.audit_log(actor_user_id,actor_kind,operation_id,table_name,row_id,action,before,after)
  VALUES(CASE WHEN current_setting('accounting.actor_kind',true)='worker' THEN NULL ELSE auth.uid() END,
   coalesce(nullif(current_setting('accounting.actor_kind',true),''),'owner'),
   coalesce(nullif(current_setting('accounting.operation_id',true),'')::uuid,gen_random_uuid()),'journal_entries',entry,'rule.applied',candidate,
   jsonb_build_object('version',e.version,'payee_id',e.payee_id,'lines',(SELECT jsonb_agg(jsonb_build_object('account_id',account_id,'amount_cents',amount_cents::text,'memo',memo) ORDER BY sort_order) FROM accounting.journal_lines WHERE entry_id=entry)));
  IF (candidate->>'auto_post')::boolean AND (SELECT primary_system FROM accounting.settings WHERE id=1)='admin' THEN
   RETURN accounting.ledger_command(jsonb_build_object('type','entry.post','id',entry,'expected_version',e.version));
  END IF;
 ELSIF e.descriptor_key IS NOT NULL THEN
  -- An earlier treatment of the same description, chosen by prior_choice: the latest when the
  -- recent ones agree, else the latest of the same amount still in use, else none (a person decides).
  previous:=accounting.prior_choice(accounting.prior_summary(e.descriptor_key,bank.account_id,10),abs(bank.amount_cents));
  category:=(previous->>'account_id')::uuid;
  IF category IS NOT NULL AND EXISTS(SELECT 1 FROM accounting.accounts WHERE id=category AND NOT is_archived) THEN
   result:=accounting.ledger_command(jsonb_build_object('type','entry.categorize','id',entry,'expected_version',e.version,'account_id',category,'payee_id',coalesce(e.payee_id::text,previous->>'payee_id'),'memo',coalesce(previous->>'memo',e.memo)));
   UPDATE accounting.journal_entries SET fill_source='prior',category_source='prior',category_actor=NULL WHERE id=entry RETURNING * INTO e;
  END IF;
 END IF;
 -- Still uncategorized after aliases, rules and prior treatment: fall back to the payee's default category.
 IF party IS NOT NULL AND EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=entry AND a.system_purpose IN ('uncategorized_income','uncategorized_expense')) THEN
  SELECT p.default_account_id INTO category FROM accounting.parties p WHERE p.id=party AND p.default_account_id IS NOT NULL;
  IF category IS NOT NULL AND EXISTS(SELECT 1 FROM accounting.accounts WHERE id=category AND NOT is_archived) THEN
   result:=accounting.ledger_command(jsonb_build_object('type','entry.categorize','id',entry,'expected_version',e.version,'account_id',category,'payee_id',party::text,'memo',e.memo));
   UPDATE accounting.journal_entries SET fill_source='payee_default',category_source='payee_default',category_actor=NULL WHERE id=entry RETURNING * INTO e;
  END IF;
 END IF;
 -- Last, so a rule or a known treatment always wins: a movement still uncategorized whose one counterpart sits on another own account is proposed as a transfer.
 candidate:=accounting.transfer_candidate(entry);
 IF candidate IS NOT NULL AND candidate->>'signal' IS NOT NULL AND NOT (candidate->>'ambiguous')::boolean THEN
  PERFORM accounting.transfer_pair(entry,(candidate->>'counterpart_id')::uuid,candidate->>'signal');
  SELECT * INTO e FROM accounting.journal_entries WHERE id=entry;
 END IF;
 RETURN jsonb_build_object('id',entry,'version',e.version);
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

CREATE OR REPLACE FUNCTION accounting.balance_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE entry uuid; e accounting.journal_entries; n integer; s numeric; reversed jsonb; original jsonb;
BEGIN
 IF TG_TABLE_NAME='journal_entries' THEN entry:=NEW.id; ELSIF TG_OP='DELETE' THEN entry:=OLD.entry_id; ELSE entry:=NEW.entry_id; END IF;
 SELECT * INTO e FROM accounting.journal_entries WHERE id=entry;
 IF e.status='posted' THEN
  SELECT count(*),coalesce(sum(amount_cents),0) INTO n,s FROM accounting.journal_lines WHERE entry_id=entry;
  IF n<2 OR s<>0 THEN RAISE EXCEPTION 'ACCT_UNBALANCED'; END IF;
  IF e.reverses_entry_id IS NOT NULL THEN
   SELECT jsonb_agg(jsonb_build_array(account_id,(-amount_cents)::text,sort_order) ORDER BY sort_order) INTO reversed FROM accounting.journal_lines WHERE entry_id=entry;
   SELECT jsonb_agg(jsonb_build_array(account_id,amount_cents::text,sort_order) ORDER BY sort_order) INTO original FROM accounting.journal_lines WHERE entry_id=e.reverses_entry_id;
   IF reversed IS DISTINCT FROM original THEN RAISE EXCEPTION 'ACCT_REVERSAL_MUST_BE_EXACT'; END IF;
  END IF;
 END IF;
 RETURN NULL;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.balance_off_since(bank_account uuid)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE ledger uuid; zone text; result timestamptz;
BEGIN
 -- Since when the books and the bank have disagreed without a break. Each balance the bank reported is compared
 -- with the working book balance (posted and balanced drafts) at the end of that day in the books time zone; the
 -- answer is the first observation after the last one that matched, or null when the latest one matches.
 SELECT b.account_id INTO ledger FROM accounting.bank_accounts b WHERE b.id=bank_account;
 IF ledger IS NULL THEN RETURN NULL; END IF;
 zone:=coalesce((SELECT books_timezone FROM public.business_profile WHERE id=1),'America/Phoenix');
 WITH events AS (
  SELECT e.entry_date AS day,0 AS ord,NULL::timestamptz AS observed_at,l.amount_cents::numeric AS moved,NULL::numeric AS bank
  FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id
  WHERE l.account_id=ledger AND (e.status='posted' OR (e.status='draft' AND (SELECT count(*)>=2 AND coalesce(sum(bl.amount_cents),0)=0 FROM accounting.journal_lines bl WHERE bl.entry_id=e.id)))
  UNION ALL
  SELECT (o.observed_at AT TIME ZONE zone)::date,1,o.observed_at,0,o.balance_cents::numeric FROM accounting.balance_observations o WHERE o.bank_account_id=bank_account
 ), running AS (
  -- A day's lines come before that day's observations, so each observation meets the balance at the end of its day.
  SELECT observed_at,bank,sum(moved) OVER (ORDER BY day,ord,observed_at ROWS UNBOUNDED PRECEDING) AS book FROM events
 ), gaps AS (SELECT observed_at,book<>bank AS off FROM running WHERE observed_at IS NOT NULL)
 SELECT CASE WHEN (SELECT g.off FROM gaps g ORDER BY g.observed_at DESC LIMIT 1)
  THEN (SELECT min(g.observed_at) FROM gaps g WHERE g.observed_at>coalesce((SELECT max(z.observed_at) FROM gaps z WHERE NOT z.off),'-infinity'::timestamptz)) END INTO result;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.bank_review(filter jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb;observation accounting.bank_transactions;ledger_account uuid;selected_id uuid:=(filter->>'id')::uuid;matches jsonb;drafts jsonb;candidates jsonb;candidate_count integer;
BEGIN
 PERFORM accounting.require_owner();
 IF selected_id IS NOT NULL THEN
  SELECT * INTO observation FROM accounting.bank_transactions WHERE id=selected_id;
  IF observation.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  SELECT account_id INTO ledger_account FROM accounting.bank_accounts WHERE id=observation.bank_account_id;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',m.id,'entry_id',e.id,'entry_date',e.entry_date,'memo',e.memo,'amount_cents',m.amount_cents::text,'release',NULL)),'[]') INTO matches FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE m.bank_transaction_id=observation.id;
  SELECT coalesce(jsonb_agg(accounting.entry_detail(id)),'[]') INTO drafts FROM accounting.journal_entries e WHERE e.status='draft' AND EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=e.id AND m.bank_transaction_id=observation.id);
  WITH matching AS(SELECT l.id line_id,e.id entry_id,e.entry_date,e.memo,l.amount_cents::text amount_cents,(abs(l.amount_cents::numeric)-coalesce((SELECT sum(amount_cents) FROM accounting.bank_matches WHERE journal_line_id=l.id),0))::text available_cents,abs(e.entry_date-observation.posted_date) days_apart
   FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE l.account_id=ledger_account AND e.status='posted' AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=e.id) AND sign(l.amount_cents)=sign(observation.amount_cents) AND abs(e.entry_date-observation.posted_date)<=(SELECT transfer_window_days FROM accounting.settings) AND (filter->>'query' IS NULL OR e.memo ILIKE '%'||(filter->>'query')||'%')),
  eligible AS(SELECT * FROM matching WHERE available_cents::numeric>0),paged AS(SELECT * FROM eligible ORDER BY days_apart,entry_date,line_id LIMIT 50 OFFSET coalesce((filter->>'offset')::integer,0))
  SELECT (SELECT count(*) FROM eligible),(SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY days_apart,entry_date,line_id),'[]') FROM paged p) INTO candidate_count,candidates;
  RETURN jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'remaining_cents',CASE WHEN observation.review='matched' THEN '0' ELSE (abs(observation.amount_cents::numeric)-coalesce((SELECT sum(amount_cents) FROM accounting.bank_matches WHERE bank_transaction_id=observation.id),0))::text END,
   'total',candidate_count,'group',jsonb_build_object('id',selected_id,'bank_transaction_id',observation.id,'entry_date',observation.posted_date,'memo',observation.description,'bank_amount_cents',observation.amount_cents::text,'account_name',(SELECT name FROM accounting.accounts WHERE id=ledger_account),'source_system',observation.source,'source_scope',ledger_account::text,'status',observation.review),'drafts',drafts,'candidates',candidates,'matches',matches);
 END IF;
 SELECT jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'transactions',coalesce(jsonb_agg(to_jsonb(o)||jsonb_build_object('amount_cents',o.amount_cents::text,
  'matches',(SELECT coalesce(jsonb_agg(to_jsonb(m)||jsonb_build_object('amount_cents',m.amount_cents::text)),'[]') FROM accounting.bank_matches m WHERE m.bank_transaction_id=o.id)) ORDER BY o.posted_date DESC,o.id),'[]')) INTO result
 FROM (SELECT * FROM accounting.bank_transactions WHERE (filter->>'bank_account_id' IS NULL OR bank_account_id=(filter->>'bank_account_id')::uuid) ORDER BY posted_date DESC,id LIMIT 100 OFFSET coalesce((filter->>'offset')::integer,0)) o;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.banking_command(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
<<banking_command>>
DECLARE t text:=c->>'type'; key uuid:=coalesce((c->>'id')::uuid,gen_random_uuid());actor uuid:=CASE WHEN current_setting('role',true)='service_role' AND current_setting('accounting.actor_kind',true)='worker' THEN NULL ELSE accounting.require_owner() END;
 v integer; current_version integer; candidate_count integer; x jsonb; result jsonb; candidate jsonb; observation accounting.bank_transactions; doc accounting.documents; item accounting.journal_lines; existing jsonb;
 cond jsonb; actions jsonb; mapping_connection uuid; mapping_details jsonb; mapped_row accounting.bank_accounts; account uuid; transit uuid; leg accounting.journal_entries; mate accounting.journal_entries; outgoing jsonb; incoming jsonb; out_id uuid; in_id uuid; amount bigint; match_amount bigint; out_date date; in_date date;
 party_roles text[]; merge_from accounting.parties; merge_into accounting.parties; moved_entries integer; moved_aliases integer; moved_documents integer; moved_rules integer;
 rule_row accounting.rules;
 previous_link accounting.bank_accounts; link_start date; last_movement date; books_today date;
BEGIN
 IF t='party.save' THEN
  SELECT version INTO current_version FROM accounting.parties WHERE id=key;
  IF (c->>'expected_version')::integer IS DISTINCT FROM coalesce(current_version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  -- One or more known roles, each stored once, in the list's own order.
  IF jsonb_typeof(c->'roles') IS DISTINCT FROM 'array' OR jsonb_array_length(c->'roles')=0
   OR EXISTS(SELECT 1 FROM jsonb_array_elements(c->'roles') r WHERE jsonb_typeof(r) IS DISTINCT FROM 'string' OR NOT ((r#>>'{}')=ANY(ARRAY['client','vendor','contractor','employee','government','financial','owner']))) THEN RAISE EXCEPTION 'ACCT_INVALID_ROLES'; END IF;
  party_roles:=ARRAY(SELECT known.r FROM unnest(ARRAY['client','vendor','contractor','employee','government','financial','owner']) WITH ORDINALITY AS known(r,n) WHERE c->'roles' ? known.r ORDER BY known.n);
  -- A contact an agent adds is a suggestion that names the agent; the owner's save confirms it.
  INSERT INTO accounting.parties(id,name,roles,email,phone,website,default_account_id,contractor_classification,documentation_status,notes,is_archived,review_status,suggested_by)
  VALUES(key,c->>'name',party_roles,nullif(btrim(c->>'email'),''),nullif(btrim(c->>'phone'),''),nullif(btrim(c->>'website'),''),(c->>'default_account_id')::uuid,
   CASE WHEN coalesce(c->>'contractor_classification',c->>'tax_classification','unknown')='unreviewed' THEN 'unknown' WHEN c->>'tax_classification'='partnership' THEN 'other' ELSE coalesce(c->>'contractor_classification',c->>'tax_classification','unknown') END,
   CASE WHEN c->>'documentation'='requested' THEN 'missing' ELSE coalesce(c->>'documentation_status',c->>'documentation','missing') END,coalesce(c->>'notes',''),coalesce((c->>'is_archived')::boolean,false),
   CASE WHEN current_setting('accounting.actor_kind',true)='api' THEN 'suggested' ELSE 'confirmed' END,
   CASE WHEN current_setting('accounting.actor_kind',true)='api' THEN (SELECT k.team_member_id FROM public.api_keys k WHERE k.id::text=current_setting('api.key_id',true)) END)
  ON CONFLICT(id) DO UPDATE SET name=excluded.name,roles=excluded.roles,email=excluded.email,phone=excluded.phone,website=excluded.website,default_account_id=excluded.default_account_id,contractor_classification=excluded.contractor_classification,documentation_status=excluded.documentation_status,notes=excluded.notes,is_archived=excluded.is_archived,review_status=excluded.review_status RETURNING version INTO v;
 ELSIF t='party.approve' THEN
  IF jsonb_typeof(c->'ids') IS DISTINCT FROM 'array' OR jsonb_array_length(c->'ids') NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  result:='[]';
  FOR x IN SELECT value FROM jsonb_array_elements(c->'ids') LOOP
   SELECT * INTO merge_from FROM accounting.parties WHERE id=(x#>>'{}')::uuid;
   IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
   IF c->'expected_versions' ? merge_from.id::text AND (c->'expected_versions'->>merge_from.id::text)::integer IS DISTINCT FROM merge_from.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
   IF merge_from.review_status='suggested' THEN
    UPDATE accounting.parties SET review_status='confirmed' WHERE id=merge_from.id RETURNING version INTO v;
    result:=result||jsonb_build_array(jsonb_build_object('id',merge_from.id,'version',v));
   END IF;
  END LOOP;
  RETURN jsonb_build_object('id',key,'approved',result,'count',jsonb_array_length(result));
 ELSIF t='party.merge' THEN
  SELECT * INTO merge_from FROM accounting.parties WHERE id=(c->>'from_id')::uuid;
  SELECT * INTO merge_into FROM accounting.parties WHERE id=(c->>'into_id')::uuid;
  IF merge_from.id IS NULL OR merge_into.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF merge_from.id=merge_into.id OR merge_into.is_archived THEN RAISE EXCEPTION 'ACCT_INVALID_MERGE'; END IF;
  IF (c->>'from_version')::integer IS DISTINCT FROM merge_from.version OR (c->>'into_version')::integer IS DISTINCT FROM merge_into.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  -- A locked month keeps the contact its reports were closed with, so the merge waits until it reopens.
  SELECT min(entry_date) INTO out_date FROM accounting.journal_entries WHERE payee_id=merge_from.id AND status<>'discarded';
  IF out_date IS NOT NULL THEN PERFORM accounting.require_open(out_date); END IF;
  -- Discarded entries keep their contact: they cannot change, and the merged contact stays (archived) for them.
  UPDATE accounting.journal_entries SET payee_id=merge_into.id WHERE payee_id=merge_from.id AND status<>'discarded';
  GET DIAGNOSTICS moved_entries=ROW_COUNT;
  -- Alias patterns are unique across contacts, so every alias moves without a clash.
  UPDATE accounting.payee_aliases SET party_id=merge_into.id WHERE party_id=merge_from.id;
  GET DIAGNOSTICS moved_aliases=ROW_COUNT;
  -- A document already linked to both stays linked to each; only the other links move.
  UPDATE accounting.document_links d SET party_id=merge_into.id WHERE d.party_id=merge_from.id
   AND NOT EXISTS(SELECT 1 FROM accounting.document_links o WHERE o.document_id=d.document_id AND o.party_id=merge_into.id);
  GET DIAGNOSTICS moved_documents=ROW_COUNT;
  UPDATE accounting.rules r SET conditions=CASE WHEN r.conditions->>'payee_id'=merge_from.id::text THEN jsonb_set(r.conditions,'{payee_id}',to_jsonb(merge_into.id::text)) ELSE r.conditions END,
   actions=CASE WHEN r.actions->>'payee_id'=merge_from.id::text THEN jsonb_set(r.actions,'{payee_id}',to_jsonb(merge_into.id::text)) ELSE r.actions END
   WHERE r.conditions->>'payee_id'=merge_from.id::text OR r.actions->>'payee_id'=merge_from.id::text;
  GET DIAGNOSTICS moved_rules=ROW_COUNT;
  -- The kept contact gains the other's roles and fills its own blanks from it.
  UPDATE accounting.parties SET roles=ARRAY(SELECT known.r FROM unnest(ARRAY['client','vendor','contractor','employee','government','financial','owner']) WITH ORDINALITY AS known(r,n) WHERE known.r=ANY(merge_into.roles) OR known.r=ANY(merge_from.roles) ORDER BY known.n),
   email=coalesce(merge_into.email,merge_from.email),phone=coalesce(merge_into.phone,merge_from.phone),website=coalesce(merge_into.website,merge_from.website),
   default_account_id=coalesce(merge_into.default_account_id,merge_from.default_account_id),
   contractor_classification=CASE WHEN merge_into.contractor_classification='unknown' THEN merge_from.contractor_classification ELSE merge_into.contractor_classification END,
   documentation_status=CASE WHEN merge_into.documentation_status='missing' THEN merge_from.documentation_status ELSE merge_into.documentation_status END,
   notes=CASE WHEN merge_into.notes='' THEN merge_from.notes ELSE merge_into.notes END,review_status='confirmed'
   WHERE id=merge_into.id RETURNING version INTO v;
  UPDATE accounting.parties SET is_archived=true,review_status='confirmed' WHERE id=merge_from.id;
  RETURN jsonb_build_object('id',merge_into.id,'version',v,'from_id',merge_from.id,'moved',jsonb_build_object('entries',moved_entries,'aliases',moved_aliases,'documents',moved_documents,'rules',moved_rules));
 ELSIF t='alias.save' THEN
  SELECT version INTO current_version FROM accounting.payee_aliases WHERE id=key;
  IF (c->>'expected_version')::integer IS DISTINCT FROM coalesce(current_version,0) AND c?'expected_version' THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  INSERT INTO accounting.payee_aliases(id,party_id,match_kind,pattern,enabled,created_by)
  VALUES(key,(c->>'party_id')::uuid,coalesce(c->>'match_kind',c->>'match_mode','key'),coalesce(c->>'pattern',c->>'description'),coalesce((c->>'enabled')::boolean,true),actor)
  ON CONFLICT(id) DO UPDATE SET party_id=excluded.party_id,match_kind=excluded.match_kind,pattern=excluded.pattern,enabled=excluded.enabled RETURNING id,version INTO key,v;
 ELSIF t IN ('rule.save','rule.activate') THEN
  SELECT version INTO current_version FROM accounting.rules WHERE id=key;
  IF (c->>'expected_version')::integer IS DISTINCT FROM coalesce(current_version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF t='rule.activate' THEN
   -- Switching a suggestion on after its preview is the owner's approval: it becomes theirs.
   UPDATE accounting.rules SET enabled=(c->>'enabled')::boolean,review_status=CASE WHEN (c->>'enabled')::boolean THEN 'confirmed' ELSE review_status END WHERE id=key RETURNING version INTO v;
  ELSE
   cond:=coalesce(c->'conditions',jsonb_strip_nulls(jsonb_build_object('description_mode',c->'description_mode','description',c->'description','bank_account_id',c->'bank_account_id','direction',c->'direction','amount_min',c->'min_cents','amount_max',c->'max_cents','payee_id',c->'match_payee_id')));
   actions:=coalesce(c->'actions',jsonb_strip_nulls(jsonb_build_object('account_id',c->'category_account_id','payee_id',c->'assign_payee_id')));
   IF EXISTS(SELECT 1 FROM jsonb_each(cond) v WHERE v.key IN ('amount_min','amount_max') AND (jsonb_typeof(value)<>'string' OR (value#>>'{}')!~'^[0-9]+$')) THEN RAISE EXCEPTION 'ACCT_INVALID_MONEY'; END IF;
   IF NOT(actions?'account_id' OR actions?'splits') OR (cond->>'amount_min')::numeric>(cond->>'amount_max')::numeric THEN RAISE EXCEPTION 'ACCT_INVALID_RULE'; END IF;
   IF actions?'account_id' AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(actions->>'account_id')::uuid AND NOT is_archived AND subtype NOT IN ('bank','card','cash')) THEN RAISE EXCEPTION 'ACCT_INVALID_RULE_ACCOUNT'; END IF;
   IF actions?'splits' THEN
    IF jsonb_typeof(actions->'splits') IS DISTINCT FROM 'array' OR jsonb_array_length(actions->'splits')<2 THEN RAISE EXCEPTION 'ACCT_INVALID_RULE'; END IF;
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(actions->'splits') s WHERE (s->>'share_bps') IS NULL OR (s->>'share_bps')!~'^[0-9]+$' OR (s->>'share_bps')::integer NOT BETWEEN 1 AND 9999
      OR NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(s->>'account_id')::uuid AND NOT is_archived AND subtype NOT IN ('bank','card','cash')))
      OR (SELECT sum((s->>'share_bps')::integer) FROM jsonb_array_elements(actions->'splits') s)<>10000 THEN RAISE EXCEPTION 'ACCT_INVALID_RULE'; END IF;
   END IF;
   -- A rule an agent adds is a suggestion that names the agent; the owner's save makes it theirs.
   INSERT INTO accounting.rules(id,name,priority,enabled,conditions,actions,auto_post,review_status,suggested_by) VALUES(key,c->>'name',coalesce((c->>'priority')::integer,100),coalesce((c->>'enabled')::boolean,false),cond,actions,coalesce((c->>'auto_post')::boolean,false),
    CASE WHEN current_setting('accounting.actor_kind',true)='api' THEN 'suggested' ELSE 'confirmed' END,
    CASE WHEN current_setting('accounting.actor_kind',true)='api' THEN (SELECT k.team_member_id FROM public.api_keys k WHERE k.id::text=current_setting('api.key_id',true)) END)
    ON CONFLICT(id) DO UPDATE SET name=excluded.name,priority=excluded.priority,conditions=excluded.conditions,actions=excluded.actions,enabled=excluded.enabled,auto_post=excluded.auto_post,review_status=excluded.review_status RETURNING version INTO v;
  END IF;
 ELSIF t='rule.dismiss' THEN
  SELECT * INTO rule_row FROM accounting.rules WHERE id=key;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM rule_row.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  -- Only a suggestion is dismissed; the owner pauses a rule of their own instead.
  IF rule_row.review_status<>'suggested' THEN RAISE EXCEPTION 'ACCT_RULE_NOT_SUGGESTED'; END IF;
  -- A rule that was ever switched on or filled a transaction stays, so the history that names it keeps its source.
  IF rule_row.enabled
   OR EXISTS(SELECT 1 FROM accounting.audit_log a WHERE a.table_name='rules' AND a.row_id=key AND coalesce((a.after->>'enabled')::boolean,false))
   OR EXISTS(SELECT 1 FROM accounting.journal_entries e WHERE e.applied_rule_id=key)
   OR EXISTS(SELECT 1 FROM accounting.audit_log a WHERE a.table_name='journal_entries' AND a.action='rule.applied' AND a.before->>'rule_id'=key::text) THEN RAISE EXCEPTION 'ACCT_RULE_IN_USE'; END IF;
  DELETE FROM accounting.rules WHERE id=key;
  RETURN jsonb_build_object('id',key,'dismissed',true);
 ELSIF t IN ('rule.apply','rule.apply_preview') THEN
  result:='[]';
  FOR x IN SELECT value FROM jsonb_array_elements(c->'entries') LOOP
   candidate:=accounting.rule_candidate((x->>'id')::uuid);
   IF t='rule.apply' AND (candidate IS NULL OR NOT (candidate->>'eligible')::boolean) THEN RAISE EXCEPTION 'ACCT_RULE_INELIGIBLE'; END IF;
   IF candidate IS NULL THEN CONTINUE; END IF;
   IF t='rule.apply' THEN
    IF (candidate->>'entry_version')::integer IS DISTINCT FROM (x->>'expected_version')::integer OR (candidate->>'rule_version')::integer IS DISTINCT FROM (x->>'rule_version')::integer OR candidate->>'rule_id' IS DISTINCT FROM x->>'rule_id' THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
    result:=result||jsonb_build_array(accounting.apply_treatment((x->>'id')::uuid));
   ELSE result:=result||jsonb_build_array(candidate); END IF;
  END LOOP;
  RETURN jsonb_build_object('id',key,'entries',result,'count',jsonb_array_length(result));
 ELSIF t='document.prepare' THEN
  INSERT INTO accounting.documents(id,storage_path,name,mime,size_bytes,sha256,kind,uploaded_by)
   VALUES(key,key::text||'/'||coalesce(c->>'sha256',c->>'content_hash'),coalesce(c->>'name',c->>'original_name'),coalesce(c->>'mime',c->>'mime_type'),(c->>'size_bytes')::bigint,coalesce(c->>'sha256',c->>'content_hash'),coalesce(c->>'kind','receipt'),actor) RETURNING version INTO v;
  RETURN jsonb_build_object('id',key,'version',v,'storage_path',key::text||'/'||coalesce(c->>'sha256',c->>'content_hash'));
 ELSIF t IN ('document.complete','document.link','document.archive','document.unlink') THEN
  SELECT * INTO doc FROM accounting.documents WHERE id=coalesce((c->>'document_id')::uuid,key);
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF c?'expected_version' AND (c->>'expected_version')::integer IS DISTINCT FROM doc.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF t NOT IN ('document.archive','document.unlink') AND NOT EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='accounting-private' AND name=doc.storage_path) THEN RAISE EXCEPTION 'ACCT_DOCUMENT_UNAVAILABLE'; END IF;
  IF t='document.link' THEN
   INSERT INTO accounting.document_links(document_id,entry_id,bank_transaction_id,reconciliation_id,payroll_run_id,register_id,party_id,created_by)
   VALUES(doc.id,(c->>'entry_id')::uuid,(c->>'bank_transaction_id')::uuid,(c->>'reconciliation_id')::uuid,(c->>'payroll_run_id')::uuid,(c->>'register_id')::uuid,(c->>'party_id')::uuid,actor) ON CONFLICT DO NOTHING;
  END IF;
  IF t IN ('document.archive','document.unlink') AND btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
  IF t='document.unlink' THEN
   PERFORM set_config('accounting.action','document.unlink',true);
   DELETE FROM accounting.document_links WHERE document_id=doc.id AND entry_id=(c->>'entry_id')::uuid;
   IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  END IF;
  UPDATE accounting.documents SET status=CASE t WHEN 'document.archive' THEN 'archived' WHEN 'document.link' THEN 'linked' WHEN 'document.unlink' THEN CASE WHEN EXISTS(SELECT 1 FROM accounting.document_links WHERE document_id=doc.id) THEN status ELSE 'inbox' END ELSE status END WHERE id=doc.id RETURNING version INTO v;
  key:=doc.id;
 ELSIF t='feed.claim' THEN
  IF c->>'claim_id' IS NOT NULL AND c->>'access_url_encrypted' IS NULL THEN
   INSERT INTO accounting.bank_connections(id,name,status,access_url_encrypted,checkpoint)
    VALUES(key,c->>'name','reconnect_required','',jsonb_build_object('claim',jsonb_build_object('id',c->>'claim_id','state','prepared'))) RETURNING version INTO v;
  ELSE
   IF length(coalesce(c->>'access_url_encrypted',''))<20 THEN RAISE EXCEPTION 'ACCT_ENCRYPTED_ACCESS_REQUIRED'; END IF;
   INSERT INTO accounting.bank_connections(id,name,access_url_encrypted,key_version) VALUES(key,c->>'name',c->>'access_url_encrypted',coalesce((c->>'key_version')::smallint,1)) RETURNING version INTO v;
  END IF;
 ELSIF t IN ('feed.disconnect','feed.schedule','bank.sync_request') THEN
  SELECT version INTO current_version FROM accounting.bank_connections WHERE id=key;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF t<>'bank.sync_request' AND (c->>'expected_version')::integer IS DISTINCT FROM current_version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF t='feed.disconnect' AND btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
  UPDATE accounting.bank_connections SET status=CASE WHEN t='feed.disconnect' THEN 'disconnected' ELSE status END,
   scheduled=CASE WHEN t='feed.disconnect' THEN false WHEN t='feed.schedule' THEN (c->>'enabled')::boolean ELSE scheduled END,
   next_sync_at=CASE WHEN t='bank.sync_request' THEN now() ELSE next_sync_at END,
   lease_run_id=CASE WHEN t='feed.disconnect' THEN NULL ELSE lease_run_id END,lease_until=CASE WHEN t='feed.disconnect' THEN NULL ELSE lease_until END
   WHERE id=key RETURNING version INTO v;
 ELSIF t='feed.map' THEN
  IF c->>'connection_id' IS NULL THEN
   SELECT b.id,d.value INTO mapping_connection,mapping_details FROM accounting.bank_connections b CROSS JOIN LATERAL jsonb_each(coalesce(b.checkpoint->'discovery','{}')) d WHERE d.key=banking_command.key::text;
   IF FOUND THEN c:=c||jsonb_build_object('connection_id',mapping_connection,'provider_account_id',mapping_details->>'provider_account_id','institution',mapping_details->>'institution'); END IF;
  END IF;
  SELECT version INTO current_version FROM accounting.bank_accounts WHERE id=key;
  IF (c->>'expected_version')::integer IS DISTINCT FROM coalesce(current_version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF coalesce(c->>'ownership','company')<>'company' THEN
   UPDATE accounting.bank_connections SET checkpoint=jsonb_set(checkpoint,ARRAY['discovery',key::text,'ownership'],c->'ownership',true) WHERE id=(c->>'connection_id')::uuid;
   RETURN jsonb_build_object('id',key,'version',coalesce(current_version,0));
  END IF;
  INSERT INTO accounting.bank_accounts(id,account_id,connection_id,provider_account_id,institution,mask,movement_sign,coverage_from)
  VALUES(key,(c->>'account_id')::uuid,(c->>'connection_id')::uuid,c->>'provider_account_id',coalesce(c->>'institution',''),coalesce(c->>'mask',''),coalesce((c->>'movement_sign')::smallint,1),coalesce((c->>'coverage_from')::date,(to_timestamp((c->>'history_start')::bigint) AT TIME ZONE (SELECT books_timezone FROM public.business_profile WHERE id=1))::date))
  ON CONFLICT(id) DO UPDATE SET account_id=excluded.account_id,connection_id=coalesce(excluded.connection_id,accounting.bank_accounts.connection_id),provider_account_id=coalesce(excluded.provider_account_id,accounting.bank_accounts.provider_account_id),movement_sign=excluded.movement_sign,coverage_from=excluded.coverage_from RETURNING version INTO v;
  IF c?'balance_sign' AND c->>'connection_id' IS NOT NULL THEN
   IF (c->>'balance_sign')::integer NOT IN (-1,1) THEN RAISE EXCEPTION 'ACCT_INVALID_BALANCE_SIGN'; END IF;
   IF EXISTS(SELECT 1 FROM accounting.bank_transactions WHERE bank_account_id=key) AND (c->>'balance_sign')::smallint IS DISTINCT FROM
     coalesce((SELECT (checkpoint->'balance_signs'->>key::text)::smallint FROM accounting.bank_connections WHERE id=(c->>'connection_id')::uuid),1)
     THEN RAISE EXCEPTION 'ACCT_BANK_MAPPING_FROZEN'; END IF;
   UPDATE accounting.bank_connections SET checkpoint=jsonb_set(checkpoint,ARRAY['balance_signs'],coalesce(checkpoint->'balance_signs','{}')||jsonb_build_object(key::text,(c->>'balance_sign')::smallint)) WHERE id=(c->>'connection_id')::uuid;
  END IF;
 ELSIF t='feed.link' THEN
  -- A discovered feed account joins a ledger account that may already have a feed (a reissued card). History stays on the one account.
  SELECT bc.id,d.value INTO mapping_connection,mapping_details FROM accounting.bank_connections bc CROSS JOIN LATERAL jsonb_each(coalesce(bc.checkpoint->'discovery','{}')) d WHERE d.key=banking_command.key::text;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF coalesce((c->>'expected_version')::integer,-1)<>0 OR EXISTS(SELECT 1 FROM accounting.bank_accounts WHERE id=key) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF coalesce(mapping_details->>'currency','USD')<>'USD' THEN RAISE EXCEPTION 'ACCT_FEED_CURRENCY'; END IF;
  account:=(c->>'account_id')::uuid;
  IF NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=account AND subtype IN ('bank','card') AND NOT is_archived) THEN RAISE EXCEPTION 'ACCT_BANK_ACCOUNT_REQUIRED'; END IF;
  IF EXISTS(SELECT 1 FROM accounting.accounts WHERE id=account AND closed_on IS NOT NULL) THEN RAISE EXCEPTION 'ACCT_ACCOUNT_CLOSED'; END IF;
  SELECT * INTO previous_link FROM accounting.bank_accounts WHERE account_id=account AND NOT is_closed FOR UPDATE;
  books_today:=(SELECT (now() AT TIME ZONE books_timezone)::date FROM public.business_profile WHERE id=1);
  -- The new feed starts the day after the last movement any earlier feed of this account imported, so the overlap is never pulled twice.
  SELECT max(o.posted_date) INTO last_movement FROM accounting.bank_transactions o JOIN accounting.bank_accounts ob ON ob.id=o.bank_account_id WHERE ob.account_id=account;
  link_start:=coalesce(last_movement+1,previous_link.coverage_from,(SELECT primary_system_since FROM accounting.settings WHERE id=1),books_today-90);
  IF previous_link.id IS NOT NULL THEN
   UPDATE accounting.bank_accounts SET is_closed=true,closed_on=least(books_today,link_start-1) WHERE id=previous_link.id;
  END IF;
  INSERT INTO accounting.bank_accounts(id,account_id,connection_id,provider_account_id,institution,mask,movement_sign,coverage_from)
   VALUES(key,account,mapping_connection,mapping_details->>'provider_account_id',coalesce(mapping_details->>'institution',''),'',coalesce(previous_link.movement_sign,1),link_start) RETURNING version INTO v;
  -- The bank reports the new card's balance the way it reported the old one's.
  UPDATE accounting.bank_connections SET checkpoint=jsonb_set(checkpoint,ARRAY['balance_signs'],coalesce(checkpoint->'balance_signs','{}')||jsonb_build_object(key::text,coalesce((SELECT (oc.checkpoint->'balance_signs'->>previous_link.id::text)::smallint FROM accounting.bank_connections oc WHERE oc.id=previous_link.connection_id),1))) WHERE id=mapping_connection;
 ELSIF t='feed.dismiss' THEN
  -- The owner says a discovered account is not a replacement for this feed; that suggestion stays away.
  SELECT bc.id INTO mapping_connection FROM accounting.bank_connections bc WHERE bc.checkpoint->'discovery' ? banking_command.key::text;
  IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM accounting.bank_accounts WHERE id=(c->>'replaces')::uuid) THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  UPDATE accounting.bank_connections SET checkpoint=jsonb_set(checkpoint,ARRAY['discovery',key::text,'not_replacing'],coalesce(checkpoint->'discovery'->key::text->'not_replacing','[]')||to_jsonb(c->>'replaces'),true) WHERE id=mapping_connection;
  v:=0;
 ELSIF t='feed.skip' THEN
  IF btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
  SELECT * INTO mapped_row FROM accounting.bank_accounts WHERE id=key;
  IF NOT FOUND OR mapped_row.version IS DISTINCT FROM (c->>'expected_version')::integer THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  UPDATE accounting.bank_connections SET checkpoint=jsonb_set(checkpoint,ARRAY[mapped_row.provider_account_id],to_jsonb(c->>'through')) WHERE id=mapped_row.connection_id;
  UPDATE accounting.bank_accounts SET updated_at=now() WHERE id=key RETURNING version INTO v;
 ELSIF t='bank.exclude' THEN
  UPDATE accounting.bank_transactions SET review=CASE WHEN coalesce((c->>'excluded')::boolean,true) THEN 'excluded' ELSE 'unmatched' END,excluded_reason=coalesce(c->>'reason','') WHERE id=key;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
 ELSIF t='bank.release' THEN
  IF btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
  DELETE FROM accounting.bank_matches WHERE id=(c->>'match_id')::uuid;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
 ELSIF t='bank.match' THEN
  SELECT * INTO observation FROM accounting.bank_transactions WHERE id=coalesce(c->>'bank_transaction_id',c->>'group_id',c->>'id')::uuid;
  IF observation.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(c->'discard_drafts','[]')) LOOP
   PERFORM accounting.ledger_command(x||jsonb_build_object('type','draft.discard','reason',c->>'reason'));
  END LOOP;
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(c->'allocations',jsonb_build_array(jsonb_build_object('line_id',c->'journal_line_id','amount_cents',c->'amount_cents')))) LOOP
   INSERT INTO accounting.bank_matches(bank_transaction_id,journal_line_id,amount_cents,created_by) VALUES(observation.id,(x->>'line_id')::uuid,(x->>'amount_cents')::bigint,actor);
  END LOOP;
 ELSIF t='transfer.create' THEN
  amount:=(c->>'amount_cents')::bigint;out_date:=(c->>'outgoing_date')::date;in_date:=(c->>'incoming_date')::date;
  IF amount<=0 OR c->>'from_account_id'=c->>'to_account_id' OR (SELECT count(*) FROM accounting.accounts WHERE id IN ((c->>'from_account_id')::uuid,(c->>'to_account_id')::uuid) AND subtype IN ('bank','cash','card'))<>2 THEN RAISE EXCEPTION 'ACCT_INVALID_TRANSFER'; END IF;
  SELECT id INTO transit FROM accounting.accounts WHERE system_purpose='transfers_in_transit';
  outgoing:=accounting.ledger_command(jsonb_build_object('type','draft.save','id',gen_random_uuid(),'expected_version',0,'entry_date',out_date,'memo',c->'memo','kind','transfer','lines',jsonb_build_array(jsonb_build_object('account_id',c->'from_account_id','amount_cents',(-amount)::text),jsonb_build_object('account_id',CASE WHEN out_date=in_date THEN (c->>'to_account_id')::uuid ELSE transit END,'amount_cents',amount::text))));
  out_id:=(outgoing->>'id')::uuid;
  UPDATE accounting.journal_entries SET transfer_group_id=key WHERE id=out_id RETURNING version INTO v;
  outgoing:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',out_id,'expected_version',v));
  in_id:=out_id;
  IF out_date<>in_date THEN
   incoming:=accounting.ledger_command(jsonb_build_object('type','draft.save','id',gen_random_uuid(),'expected_version',0,'entry_date',in_date,'memo',c->'memo','kind','transfer','lines',jsonb_build_array(jsonb_build_object('account_id',transit,'amount_cents',(-amount)::text),jsonb_build_object('account_id',c->'to_account_id','amount_cents',amount::text))));
   in_id:=(incoming->>'id')::uuid;
   UPDATE accounting.journal_entries SET transfer_group_id=key WHERE id=in_id RETURNING version INTO v;
   incoming:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',in_id,'expected_version',v));
  END IF;
  -- Explicit creation of a transfer consumes only unambiguous matching bank evidence.
  FOR item IN SELECT l.* FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id IN(out_id,in_id) AND a.subtype IN ('bank','cash','card') LOOP
   SELECT count(*) INTO candidate_count FROM accounting.bank_transactions o JOIN accounting.bank_accounts b ON b.id=o.bank_account_id
    WHERE b.account_id=item.account_id AND o.amount_cents=item.amount_cents AND o.state='posted' AND o.review<>'excluded'
      AND o.posted_date=(SELECT entry_date FROM accounting.journal_entries WHERE id=item.entry_id)
      AND NOT EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE m.bank_transaction_id=o.id AND (e.status<>'draft' OR e.origin NOT IN ('simplefin','csv')));
   IF candidate_count=1 THEN
    SELECT o.* INTO observation FROM accounting.bank_transactions o JOIN accounting.bank_accounts b ON b.id=o.bank_account_id
     WHERE b.account_id=item.account_id AND o.amount_cents=item.amount_cents AND o.state='posted' AND o.review<>'excluded'
       AND o.posted_date=(SELECT entry_date FROM accounting.journal_entries WHERE id=item.entry_id)
       AND NOT EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE m.bank_transaction_id=o.id AND (e.status<>'draft' OR e.origin NOT IN ('simplefin','csv')));
    FOR existing IN SELECT DISTINCT jsonb_build_object('id',e.id,'version',e.version) FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE m.bank_transaction_id=observation.id LOOP
     PERFORM set_config('accounting.reason','Replaced by owner-created transfer',true);
     PERFORM accounting.ledger_command(jsonb_build_object('type','draft.discard','id',existing->'id','expected_version',existing->'version','reason','Replaced by owner-created transfer'));
    END LOOP;
    INSERT INTO accounting.bank_matches(bank_transaction_id,journal_line_id,amount_cents,created_by) VALUES(observation.id,item.id,abs(item.amount_cents),actor);
   END IF;
  END LOOP;
  RETURN jsonb_build_object('id',key,'version',1,'outgoing_entry_id',out_id,'incoming_entry_id',in_id);
 ELSIF t='transfer.link' THEN
  out_id:=(c->>'outgoing_entry_id')::uuid;in_id:=(c->>'incoming_entry_id')::uuid;amount:=(c->>'amount_cents')::bigint;
  SELECT id INTO transit FROM accounting.accounts WHERE system_purpose='transfers_in_transit';
  IF amount<=0 OR c->>'from_account_id'=c->>'to_account_id' THEN RAISE EXCEPTION 'ACCT_INVALID_TRANSFER'; END IF;
  IF NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE id=out_id AND status='posted' AND transfer_group_id IS NULL)
   OR NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE id=in_id AND status='posted' AND transfer_group_id IS NULL) THEN RAISE EXCEPTION 'ACCT_TRANSFER_ALREADY_LINKED_OR_UNPOSTED'; END IF;
  IF NOT EXISTS(SELECT 1 FROM accounting.journal_lines WHERE entry_id=out_id AND account_id=(c->>'from_account_id')::uuid AND amount_cents=-amount)
   OR NOT EXISTS(SELECT 1 FROM accounting.journal_lines WHERE entry_id=in_id AND account_id=(c->>'to_account_id')::uuid AND amount_cents=amount) THEN RAISE EXCEPTION 'ACCT_INVALID_TRANSFER'; END IF;
  IF out_id<>in_id AND (NOT EXISTS(SELECT 1 FROM accounting.journal_lines WHERE entry_id=out_id AND account_id=transit AND amount_cents=amount)
   OR NOT EXISTS(SELECT 1 FROM accounting.journal_lines WHERE entry_id=in_id AND account_id=transit AND amount_cents=-amount)) THEN RAISE EXCEPTION 'ACCT_INVALID_TRANSFER'; END IF;
  IF EXISTS(SELECT entry_id FROM accounting.journal_lines WHERE entry_id IN (out_id,in_id) GROUP BY entry_id HAVING count(*)<>2) THEN RAISE EXCEPTION 'ACCT_INVALID_TRANSFER'; END IF;
  UPDATE accounting.journal_entries SET transfer_group_id=key WHERE id IN(out_id,in_id);
  RETURN jsonb_build_object('id',key,'outgoing_entry_id',out_id,'incoming_entry_id',in_id);
 ELSIF t IN ('transfer.confirm','transfer.unpair') THEN
  SELECT * INTO leg FROM accounting.journal_entries WHERE id=key;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF (c->>'expected_version')::integer IS DISTINCT FROM leg.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF leg.status<>'draft' OR leg.pair_entry_id IS NULL THEN RAISE EXCEPTION 'ACCT_TRANSFER_NOT_PAIRED'; END IF;
  IF t='transfer.unpair' THEN
   PERFORM accounting.transfer_unpair(key);
   RETURN jsonb_build_object('id',key,'version',(SELECT version FROM accounting.journal_entries WHERE id=key),'pair_entry_id',leg.pair_entry_id);
  END IF;
  SELECT * INTO mate FROM accounting.journal_entries WHERE id=leg.pair_entry_id;
  IF mate.status IS DISTINCT FROM 'draft' OR mate.pair_entry_id IS DISTINCT FROM key THEN RAISE EXCEPTION 'ACCT_TRANSFER_NOT_PAIRED'; END IF;
  SELECT id INTO transit FROM accounting.accounts WHERE system_purpose='transfers_in_transit';
  -- The pair must still be exactly a transfer through transit: one bank line and one transit line a side, opposite amounts, two accounts.
  IF (SELECT count(*) FROM accounting.journal_lines WHERE entry_id IN (key,mate.id))<>4
   OR (SELECT count(*) FROM accounting.journal_lines WHERE entry_id IN (key,mate.id) AND account_id=transit)<>2
   OR (SELECT count(DISTINCT l.account_id)<>2 OR sum(l.amount_cents)<>0 OR count(DISTINCT l.entry_id)<>2 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id IN (key,mate.id) AND a.subtype IN ('bank','cash','card'))
  THEN RAISE EXCEPTION 'ACCT_INVALID_TRANSFER'; END IF;
  account:=gen_random_uuid();
  UPDATE accounting.journal_entries SET pair_entry_id=NULL,transfer_group_id=account WHERE id IN (key,mate.id);
  FOR x IN SELECT jsonb_build_object('id',e.id,'version',e.version) FROM accounting.journal_entries e WHERE e.id IN (key,mate.id) ORDER BY e.entry_date,e.id LOOP
   PERFORM accounting.ledger_command(jsonb_build_object('type','entry.post','id',x->'id','expected_version',x->'version'));
  END LOOP;
  RETURN jsonb_build_object('id',key,'version',(SELECT version FROM accounting.journal_entries WHERE id=key),'transfer_group_id',account,'pair_entry_id',mate.id);
 ELSIF t='transfer.reverse' THEN
  IF NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE transfer_group_id=key AND reverses_entry_id IS NULL) THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  FOR x IN SELECT to_jsonb(e) FROM accounting.journal_entries e WHERE transfer_group_id=key AND reverses_entry_id IS NULL ORDER BY entry_date,id LOOP
   PERFORM accounting.ledger_command(jsonb_build_object('type','entry.reverse','id',x->'id','expected_version',x->'version','entry_date',CASE WHEN EXISTS(SELECT 1 FROM accounting.journal_lines WHERE entry_id=(x->>'id')::uuid AND amount_cents<0 AND account_id<>(SELECT id FROM accounting.accounts WHERE system_purpose='transfers_in_transit')) THEN c->>'outgoing_date' ELSE c->>'incoming_date' END,'reason',c->'reason'));
  END LOOP;
 ELSE RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND: %',t;
 END IF;
 RETURN jsonb_strip_nulls(jsonb_build_object('id',key,'version',v));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.banking_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE observation accounting.bank_transactions; line accounting.journal_lines; movement accounting.bank_accounts; total numeric; capacity numeric; new_review text;
BEGIN
 IF TG_LEVEL='STATEMENT' THEN PERFORM accounting.write_lock(); RETURN NULL; END IF;
 IF TG_TABLE_NAME NOT IN ('journal_lines','journal_entries') THEN UPDATE accounting.settings SET financial_revision=financial_revision+1 WHERE id=1; END IF;
 IF TG_TABLE_NAME='journal_entries' THEN
  IF TG_OP='INSERT' AND NEW.reverses_entry_id IS NOT NULL AND EXISTS(SELECT 1 FROM accounting.journal_entries e WHERE e.id=NEW.reverses_entry_id AND e.transfer_group_id IS NOT NULL AND (SELECT count(*) FROM accounting.journal_entries g WHERE g.transfer_group_id=e.transfer_group_id AND g.reverses_entry_id IS NULL)>1)
    AND current_setting('accounting.action',true)<>'transfer.reverse' THEN RAISE EXCEPTION 'ACCT_TRANSFER_REVERSE_TOGETHER'; END IF;
  IF TG_OP='UPDATE' AND NEW.entry_date<>OLD.entry_date AND OLD.origin IN ('simplefin','csv') AND EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=OLD.id) THEN RAISE EXCEPTION 'ACCT_BANK_SOURCE_CHANGED'; END IF;
  RETURN NEW;
 ELSIF TG_TABLE_NAME='journal_lines' THEN
  IF EXISTS(SELECT 1 FROM accounting.bank_matches WHERE journal_line_id=OLD.id) THEN
   IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_MATCHED_LINE_IMMUTABLE'; END IF;
   IF (NEW.account_id,NEW.amount_cents,NEW.entry_id) IS DISTINCT FROM (OLD.account_id,OLD.amount_cents,OLD.entry_id) THEN RAISE EXCEPTION 'ACCT_MATCHED_LINE_IMMUTABLE'; END IF;
  END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
 ELSIF TG_TABLE_NAME='bank_transactions' THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_EVIDENCE'; END IF;
  IF TG_OP='UPDATE' AND (to_jsonb(NEW)-ARRAY['state','review','excluded_reason']) IS DISTINCT FROM (to_jsonb(OLD)-ARRAY['state','review','excluded_reason']) THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_EVIDENCE'; END IF;
  IF TG_OP='UPDATE' AND OLD.state='posted' AND NEW.state<>'posted' THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_EVIDENCE'; END IF;
  IF TG_OP='INSERT' THEN NEW.descriptor_key:=coalesce(accounting.descriptor_key(NEW.description),''); END IF;
  IF NEW.review='excluded' AND EXISTS(SELECT 1 FROM accounting.bank_matches WHERE bank_transaction_id=NEW.id) THEN RAISE EXCEPTION 'ACCT_MATCH_EXISTS'; END IF;
 ELSIF TG_TABLE_NAME='bank_matches' THEN
  IF TG_OP='UPDATE' THEN RAISE EXCEPTION 'ACCT_MATCH_IMMUTABLE'; END IF;
  IF TG_OP='DELETE' THEN
   IF btrim(coalesce(current_setting('accounting.reason',true),''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
   IF OLD.amount_cents>0 AND EXISTS(SELECT 1 FROM accounting.bank_matches WHERE journal_line_id=OLD.journal_line_id AND amount_cents=0) THEN RAISE EXCEPTION 'ACCT_RELEASE_CORROBORATION_FIRST'; END IF;
   RETURN OLD;
  END IF;
  SELECT * INTO observation FROM accounting.bank_transactions WHERE id=NEW.bank_transaction_id;
  SELECT * INTO line FROM accounting.journal_lines WHERE id=NEW.journal_line_id;
  SELECT * INTO movement FROM accounting.bank_accounts WHERE id=observation.bank_account_id;
  IF observation.state<>'posted' OR observation.review='excluded' OR line.account_id<>movement.account_id OR sign(line.amount_cents)<>sign(observation.amount_cents) THEN RAISE EXCEPTION 'ACCT_MATCH_MISMATCH'; END IF;
  IF (SELECT status FROM accounting.journal_entries WHERE id=line.entry_id)='discarded' THEN RAISE EXCEPTION 'ACCT_MATCH_DISCARDED'; END IF;
  IF NEW.amount_cents=0 THEN
   -- Additional independent source evidence carries no second financial allocation.
   IF abs(line.amount_cents)<>abs(observation.amount_cents) OR NOT EXISTS(
    SELECT 1 FROM accounting.bank_matches m JOIN accounting.bank_transactions other ON other.id=m.bank_transaction_id
    WHERE m.journal_line_id=line.id AND m.amount_cents=abs(line.amount_cents) AND other.source<>observation.source
      AND other.bank_account_id=observation.bank_account_id AND other.amount_cents=observation.amount_cents
      AND abs(other.posted_date-observation.posted_date)<=(SELECT transfer_window_days FROM accounting.settings WHERE id=1)
   ) THEN RAISE EXCEPTION 'ACCT_INVALID_CORROBORATION'; END IF;
  END IF;
  SELECT coalesce(sum(amount_cents),0) INTO total FROM accounting.bank_matches WHERE bank_transaction_id=observation.id;
  IF total+NEW.amount_cents>abs(observation.amount_cents::numeric) THEN RAISE EXCEPTION 'ACCT_MATCH_OVERALLOCATED'; END IF;
  SELECT coalesce(sum(amount_cents),0) INTO total FROM accounting.bank_matches WHERE journal_line_id=line.id;
  IF total+NEW.amount_cents>abs(line.amount_cents::numeric) THEN RAISE EXCEPTION 'ACCT_MATCH_OVERALLOCATED'; END IF;
 ELSIF TG_TABLE_NAME='bank_accounts' THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_NO_HARD_DELETE'; END IF;
  IF NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=NEW.account_id AND subtype IN ('bank','card','cash')) THEN RAISE EXCEPTION 'ACCT_BANK_ACCOUNT_REQUIRED'; END IF;
  IF NOT NEW.is_closed AND EXISTS(SELECT 1 FROM accounting.accounts WHERE id=NEW.account_id AND closed_on IS NOT NULL) THEN RAISE EXCEPTION 'ACCT_ACCOUNT_CLOSED'; END IF;
  IF TG_OP='UPDATE' AND (NEW.account_id,NEW.movement_sign) IS DISTINCT FROM (OLD.account_id,OLD.movement_sign) AND EXISTS(SELECT 1 FROM accounting.bank_transactions WHERE bank_account_id=OLD.id) THEN RAISE EXCEPTION 'ACCT_FEED_MAPPING_FROZEN'; END IF;
 ELSIF TG_TABLE_NAME='document_links' AND TG_OP='DELETE' AND current_setting('accounting.action',true)='document.unlink' THEN RETURN OLD;
 -- A dismissed suggestion that never ran leaves nothing to keep; banking_command checks that before it deletes.
 ELSIF TG_TABLE_NAME='rules' AND TG_OP='DELETE' AND current_setting('accounting.action',true)='rule.dismiss' THEN
  IF OLD.review_status='suggested' AND NOT OLD.enabled THEN RETURN OLD; END IF;
  RAISE EXCEPTION 'ACCT_NO_HARD_DELETE';
 ELSIF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_NO_HARD_DELETE';
 END IF;
 IF TG_OP='UPDATE' AND TG_TABLE_NAME IN ('parties','payee_aliases','bank_accounts','bank_connections','documents','rules') THEN
  NEW.version:=OLD.version+1;NEW.updated_at:=now();
 END IF;
 RETURN NEW;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.books_package(params jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r jsonb;detail jsonb;result jsonb;support jsonb;inventory jsonb:='[]';issues jsonb:='[]';item text;mode text:=coalesce(params->>'view','preview');start_date date:=make_date((params->>'year')::integer,1,1);end_date date:=(params->>'through')::date;
BEGIN
 PERFORM accounting.require_owner();
 IF mode='history' THEN
  RETURN jsonb_build_object('count',(SELECT count(*) FROM accounting.report_snapshots WHERE kind='year_end_package' AND data->>'type'='books_package' AND (books_package.params->>'year' IS NULL OR extract(year FROM from_date)=(books_package.params->>'year')::integer)),
   'rows',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'from_date',from_date,'to_date',to_date,'revision',financial_revision::text,'created_at',created_at,'review_items',data->'review_items') ORDER BY created_at DESC,id),'[]') FROM (SELECT * FROM accounting.report_snapshots WHERE kind='year_end_package' AND data->>'type'='books_package' AND (books_package.params->>'year' IS NULL OR extract(year FROM from_date)=(books_package.params->>'year')::integer) ORDER BY created_at DESC,id LIMIT 50 OFFSET coalesce((books_package.params->>'offset')::integer,0)) q));
 END IF;
 IF end_date IS NULL OR start_date IS NULL OR extract(year FROM end_date)<>(books_package.params->>'year')::integer OR end_date>(now() AT TIME ZONE (SELECT books_timezone FROM public.business_profile WHERE id=1))::date THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE';END IF;
 r:=accounting.report('summary',jsonb_build_object('from',start_date,'to',end_date));detail:=accounting.report_lines('general_ledger',jsonb_build_object('from',start_date,'to',end_date));
 FOREACH item IN ARRAY ARRAY['payroll-register','contractor-worksheet','asset-register','loan-register','tax-workpapers'] LOOP
  support:=accounting.support_report(jsonb_build_object('from',start_date,'to',end_date,'report_id',item,'limit',1));
  inventory:=inventory||jsonb_build_array(jsonb_build_object('id',item,'rows',support->'count'));
  IF support?'controls' AND NOT coalesce((support->'controls'->>'ready')::boolean,false) THEN issues:=issues||jsonb_build_array(jsonb_build_object('kind',item,'message','Register balances need review.'));END IF;
  IF item='tax-workpapers' AND (coalesce((support->'tax_workpaper'->>'unmapped_accounts')::integer,0)>0 OR coalesce((support->'tax_workpaper'->>'unavailable_adjustments')::integer,0)>0) THEN issues:=issues||jsonb_build_array(jsonb_build_object('kind','tax','message','Tax mappings or adjustment evidence need review.'));END IF;
 END LOOP;
 IF NOT coalesce((accounting.payroll(jsonb_build_object('year',extract(year FROM end_date)::integer,'through',end_date))->'coverage'->>'current')::boolean,false) THEN issues:=issues||jsonb_build_array(jsonb_build_object('kind','payroll','message','Provider year-to-date payroll evidence needs review.'));END IF;
 IF (r->'quality'->>'draft_count')::integer>0 THEN issues:=issues||jsonb_build_array(jsonb_build_object('kind','drafts','message','Draft transactions are excluded from posted reports.'));END IF;
 RETURN jsonb_build_object('year',(books_package.params->>'year')::integer,'through',end_date,'revision',r->'revision','legal_name',r->'legal_name','ledger_count',detail->'total',
 'review_items',issues,
 'notes',jsonb_build_array('Financial statements, ledger, payroll, contractor, register and tax support share one captured revision.'),
 'reports',inventory);
END $function$
;

CREATE OR REPLACE FUNCTION public.business_profile_get()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'ACCT_AUTH_REQUIRED'; END IF;
  IF public.current_team_member_id() IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  RETURN (SELECT to_jsonb(p) FROM public.business_profile p WHERE id=1);
END
$function$
;

CREATE OR REPLACE FUNCTION public.business_profile_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE has_observations boolean;
BEGIN
  IF TG_LEVEL = 'STATEMENT' THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(64219071);
    RETURN NULL;
  END IF;
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'ACCT_PROFILE_REQUIRED'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names WHERE name=NEW.books_timezone) THEN
    RAISE EXCEPTION 'ACCT_INVALID_TIMEZONE';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.id IS DISTINCT FROM OLD.id THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_ID'; END IF;
    IF NEW.books_timezone IS DISTINCT FROM OLD.books_timezone AND to_regclass('accounting.bank_transactions') IS NOT NULL THEN
      EXECUTE 'SELECT EXISTS(SELECT 1 FROM accounting.bank_transactions)' INTO has_observations;
      IF has_observations THEN RAISE EXCEPTION 'ACCT_TIMEZONE_FROZEN'; END IF;
    END IF;
    NEW.version := OLD.version + 1;
    NEW.updated_at := now();
  END IF;
  RETURN NEW;
END
$function$
;

CREATE OR REPLACE FUNCTION accounting.breakdown(params jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE start_date date; end_date date; compare_start date; compare_end date; shift interval; unit text; step interval; top_n integer; timed boolean; result jsonb;
 measure text:=coalesce(params->>'measure','activity'); dimension text:=params->>'group_by'; working boolean:=coalesce(params->>'mode','posted')='working';
 accrual boolean:=coalesce(params->>'basis','cash')='accrual'; bounds date[]:='{}';
BEGIN
 PERFORM accounting.require_reader();
 PERFORM accounting.report_validate(params);
 start_date:=(params->>'from')::date; end_date:=(params->>'to')::date; top_n:=coalesce((params->>'top')::integer,20);
 compare_start:=(params->>'compare_from')::date; compare_end:=(params->>'compare_to')::date;
 IF start_date IS NULL OR end_date IS NULL OR start_date>end_date OR (compare_start IS NULL)<>(compare_end IS NULL) OR compare_start>compare_end THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE'; END IF;
 IF measure NOT IN ('activity','balance') OR coalesce(dimension,'') NOT IN ('month','quarter','category','contact','bank_account','role') OR top_n NOT BETWEEN 1 AND 100
  OR coalesce(params->>'role','client') NOT IN ('client','vendor','contractor','employee','government','financial','owner')
  OR coalesce(params->>'kind','manual') NOT IN ('manual','income','expense','transfer','payroll','opening','owner','asset','loan','refund','correction')
  OR coalesce(params->>'compare','previous_period') NOT IN ('previous_period','previous_year') OR (params ? 'compare' AND compare_start IS NOT NULL)
  OR (params->>'bank_account' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM accounting.accounts a WHERE a.id::text=params->>'bank_account' AND a.subtype IN ('bank','card','cash')))
  -- Activity is the profit and loss, so only income and expense accounts; a balance has no contact, role or kind.
  OR (measure='activity' AND EXISTS(SELECT 1 FROM accounting.accounts a WHERE a.id::text IN (SELECT jsonb_array_elements_text(coalesce(params->'account_ids','[]'::jsonb))) AND a.type NOT IN ('income','expense')))
  OR (measure='activity' AND EXISTS(SELECT 1 FROM jsonb_array_elements_text(coalesce(params->'account_types','[]'::jsonb)) t WHERE t.value NOT IN ('income','expense')))
  OR (measure='balance' AND (dimension IN ('contact','role') OR params ?| ARRAY['payee','role','kind','bank_account']))
  -- The accrual view's adjustment lines carry a contact but no kind, role or bank account.
  OR (accrual AND (dimension IN ('bank_account','role') OR params ?| ARRAY['role','kind','bank_account'])) THEN
  RAISE EXCEPTION 'ACCT_INVALID_FILTER';
 END IF;
 timed:=dimension IN ('month','quarter');
 unit:=CASE WHEN dimension='quarter' THEN 'quarter' ELSE 'month' END;
 step:=CASE WHEN dimension='quarter' THEN interval '3 months' ELSE interval '1 month' END;
 IF timed AND (SELECT count(*) FROM generate_series(date_trunc(unit,start_date),date_trunc(unit,end_date),step))>120 THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE'; END IF;
 -- The comparison: the period just before (whole months shift by whole months, so September compares with August,
 -- not the 30 days before it) or the same dates a year earlier. A month bucket meets the bucket the shift maps to it.
 IF params->>'compare'='previous_year' THEN
  shift:=interval '1 year';
 ELSIF params->>'compare'='previous_period' THEN
  shift:=CASE WHEN start_date=date_trunc('month',start_date)::date AND end_date=(date_trunc('month',end_date)+interval '1 month -1 day')::date
   THEN make_interval(months=>((extract(year FROM end_date)-extract(year FROM start_date))*12+extract(month FROM end_date)-extract(month FROM start_date)+1)::integer)
   ELSE make_interval(days=>end_date-start_date+1) END;
 ELSIF compare_start IS NOT NULL THEN
  shift:=CASE WHEN start_date=date_trunc('month',start_date)::date AND compare_start=date_trunc('month',compare_start)::date
   THEN make_interval(months=>((extract(year FROM start_date)-extract(year FROM compare_start))*12+extract(month FROM start_date)-extract(month FROM compare_start))::integer)
   ELSE make_interval(days=>start_date-compare_start) END;
 END IF;
 IF params ? 'compare' THEN
  compare_start:=(start_date-shift)::date;
  compare_end:=CASE WHEN extract(day FROM shift)=0 AND end_date=(date_trunc('month',end_date)+interval '1 month -1 day')::date
   THEN (date_trunc('month',(end_date-shift)::date)+interval '1 month -1 day')::date ELSE (end_date-shift)::date END;
 END IF;
 -- The accrual basis reads the reports' own lines (report_source), cut on every date a sum below ends at, as the reports
 -- cut them, so a chart matches its statement. The ledger alone is the cash basis (the charts mixed the two, Nov 2026).
 IF accrual THEN
  bounds:=ARRAY[start_date-1,end_date]||CASE WHEN compare_start IS NULL THEN '{}'::date[] ELSE ARRAY[compare_start-1,compare_end] END
   ||(SELECT coalesce(array_agg((d+interval '1 month - 1 day')::date),'{}') FROM generate_series(date_trunc('month',start_date),date_trunc('month',end_date),interval '1 month') d)
   ||CASE WHEN compare_start IS NULL THEN '{}'::date[] ELSE (SELECT coalesce(array_agg((d+interval '1 month - 1 day')::date),'{}') FROM generate_series(date_trunc('month',compare_start),date_trunc('month',compare_end),interval '1 month') d) END;
 END IF;
 IF measure='activity' THEN
  WITH live AS (
   -- The reports' live entries (posted, or balanced drafts in working mode) in either period, after the entry filters.
   SELECT e.id,e.entry_date,e.payee_id,m.money_account
   FROM accounting.journal_entries e CROSS JOIN LATERAL (
    SELECT count(*) AS line_count,coalesce(sum(l.amount_cents),0) AS balance,
     CASE WHEN count(DISTINCT l.account_id) FILTER(WHERE a.subtype IN ('bank','card','cash'))=1 THEN (min(l.account_id::text) FILTER(WHERE a.subtype IN ('bank','card','cash')))::uuid END AS money_account
    FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id) m
   WHERE (e.entry_date BETWEEN start_date AND end_date OR e.entry_date BETWEEN compare_start AND compare_end)
    AND (e.status='posted' OR (working AND e.status='draft' AND m.line_count>=2 AND m.balance=0))
    AND (params->>'payee' IS NULL OR (params->>'payee'='unassigned' AND e.payee_id IS NULL) OR e.payee_id::text=params->>'payee')
    AND (params->>'kind' IS NULL OR e.kind=params->>'kind')
    AND (params->>'role' IS NULL OR EXISTS(SELECT 1 FROM accounting.parties p WHERE p.id=e.payee_id AND params->>'role'=ANY(p.roles)))
    AND (params->>'bank_account' IS NULL OR EXISTS(SELECT 1 FROM accounting.journal_lines bl WHERE bl.entry_id=e.id AND bl.account_id::text=params->>'bank_account'))
  ), lines AS (
   -- Income and expense lines, once for the period they fall in and once for the comparison they fall in.
   SELECT w.is_compare,x.id,x.payee_id,x.money_account,l.account_id,
    CASE WHEN a.type='income' THEN -l.amount_cents ELSE 0 END AS income,CASE WHEN a.type='expense' THEN l.amount_cents ELSE 0 END AS expense,
    date_trunc(unit,CASE WHEN w.is_compare THEN (x.entry_date+shift)::date ELSE x.entry_date END)::date AS bucket
   FROM live x CROSS JOIN (VALUES (false),(true)) AS w(is_compare) JOIN accounting.journal_lines l ON l.entry_id=x.id JOIN accounting.accounts a ON a.id=l.account_id
   WHERE NOT accrual AND CASE WHEN w.is_compare THEN x.entry_date BETWEEN compare_start AND compare_end ELSE x.entry_date BETWEEN start_date AND end_date END
    AND a.type IN ('income','expense')
    AND (NOT params?'account_ids' OR a.id::text IN (SELECT jsonb_array_elements_text(params->'account_ids')))
    AND (NOT params?'account_types' OR a.type IN (SELECT jsonb_array_elements_text(params->'account_types')))
   UNION ALL
   SELECT w.is_compare,s.entry_id,s.payee_id,NULL::uuid,s.account_id,
    CASE WHEN a.type='income' THEN -s.amount_cents ELSE 0 END,CASE WHEN a.type='expense' THEN s.amount_cents ELSE 0 END,
    date_trunc(unit,CASE WHEN w.is_compare THEN (s.entry_date+shift)::date ELSE s.entry_date END)::date
   FROM accounting.report_source(params,bounds) s CROSS JOIN (VALUES (false),(true)) AS w(is_compare) JOIN accounting.accounts a ON a.id=s.account_id
   WHERE accrual AND CASE WHEN w.is_compare THEN s.entry_date BETWEEN compare_start AND compare_end ELSE s.entry_date BETWEEN start_date AND end_date END
    AND a.type IN ('income','expense')
    AND (NOT params?'account_ids' OR a.id::text IN (SELECT jsonb_array_elements_text(params->'account_ids')))
    AND (NOT params?'account_types' OR a.type IN (SELECT jsonb_array_elements_text(params->'account_types')))
  ), keyed AS (
   SELECT l.*,CASE dimension
     WHEN 'category' THEN l.account_id::text
     WHEN 'contact' THEN coalesce(l.payee_id::text,'none')
     WHEN 'bank_account' THEN coalesce(l.money_account::text,'none')
     -- One role per contact, the most specific first, so each line counts once.
     WHEN 'role' THEN coalesce((SELECT r.role FROM accounting.parties p CROSS JOIN LATERAL unnest(ARRAY['owner','employee','contractor','government','financial','client','vendor']) WITH ORDINALITY AS r(role,n)
      WHERE p.id=l.payee_id AND r.role=ANY(p.roles) ORDER BY r.n LIMIT 1),'none')
     ELSE l.bucket::text END AS key
   FROM lines l
  ), grouped AS (
   SELECT k.key,coalesce(sum(k.income) FILTER(WHERE NOT k.is_compare),0) AS income,coalesce(sum(k.expense) FILTER(WHERE NOT k.is_compare),0) AS expense,count(DISTINCT k.id) FILTER(WHERE NOT k.is_compare) AS n,
    coalesce(sum(k.income) FILTER(WHERE k.is_compare),0) AS c_income,coalesce(sum(k.expense) FILTER(WHERE k.is_compare),0) AS c_expense
   FROM keyed k GROUP BY k.key
  ), buckets AS (
   SELECT d::date::text AS key FROM generate_series(date_trunc(unit,start_date),date_trunc(unit,end_date),step) d WHERE timed
  ), grouped_rows AS (
   -- Every period in the range, empty ones included; other dimensions list the groups that have money.
   SELECT b.key,coalesce(g.income,0) AS income,coalesce(g.expense,0) AS expense,coalesce(g.n,0) AS n,coalesce(g.c_income,0) AS c_income,coalesce(g.c_expense,0) AS c_expense FROM buckets b LEFT JOIN grouped g ON g.key=b.key
   UNION ALL SELECT g.key,g.income,g.expense,g.n,g.c_income,g.c_expense FROM grouped g WHERE NOT timed
  ), ranked AS (
   SELECT r.*,CASE dimension
     WHEN 'month' THEN to_char(r.key::date,'Mon YYYY')
     WHEN 'quarter' THEN 'Q'||extract(quarter FROM r.key::date)||' '||extract(year FROM r.key::date)
     WHEN 'category' THEN (SELECT a.name FROM accounting.accounts a WHERE a.id::text=r.key)
     WHEN 'bank_account' THEN coalesce((SELECT a.name FROM accounting.accounts a WHERE a.id::text=r.key),'No single bank account')
     WHEN 'contact' THEN coalesce((SELECT p.name FROM accounting.parties p WHERE p.id::text=r.key),'No contact')
     ELSE CASE WHEN r.key='none' THEN 'No contact' ELSE initcap(r.key) END END AS label,
    CASE WHEN dimension='category' THEN (SELECT a.type FROM accounting.accounts a WHERE a.id::text=r.key) END AS account_type,
    row_number() OVER (ORDER BY CASE WHEN timed THEN r.key END,abs(r.income)+abs(r.expense) DESC,abs(r.c_income)+abs(r.c_expense) DESC,r.key) AS position
   FROM grouped_rows r
  )
  SELECT jsonb_build_object(
   'rows',coalesce((SELECT jsonb_agg(jsonb_build_object('key',r.key,'label',r.label)||CASE WHEN r.account_type IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('type',r.account_type) END
    ||accounting.breakdown_amounts(r.income,r.expense,r.n,r.c_income,r.c_expense,compare_start IS NOT NULL) ORDER BY r.position) FROM ranked r WHERE timed OR r.position<=top_n),'[]'::jsonb),
   'other',(SELECT jsonb_build_object('label','Other ('||(SELECT count(*) FROM ranked r WHERE r.position>top_n)||CASE dimension WHEN 'category' THEN ' categories)' WHEN 'contact' THEN ' contacts)' WHEN 'role' THEN ' roles)' ELSE ' accounts)' END,
     'groups',(SELECT count(*) FROM ranked r WHERE r.position>top_n))
    ||accounting.breakdown_amounts(coalesce(sum(k.income) FILTER(WHERE NOT k.is_compare),0),coalesce(sum(k.expense) FILTER(WHERE NOT k.is_compare),0),count(DISTINCT k.id) FILTER(WHERE NOT k.is_compare),
     coalesce(sum(k.income) FILTER(WHERE k.is_compare),0),coalesce(sum(k.expense) FILTER(WHERE k.is_compare),0),compare_start IS NOT NULL)
    FROM keyed k WHERE NOT timed AND k.key IN (SELECT r.key FROM ranked r WHERE r.position>top_n) HAVING count(*)>0),
   'total',(SELECT accounting.breakdown_amounts(coalesce(sum(l.income) FILTER(WHERE NOT l.is_compare),0),coalesce(sum(l.expense) FILTER(WHERE NOT l.is_compare),0),count(DISTINCT l.id) FILTER(WHERE NOT l.is_compare),
     coalesce(sum(l.income) FILTER(WHERE l.is_compare),0),coalesce(sum(l.expense) FILTER(WHERE l.is_compare),0),compare_start IS NOT NULL) FROM lines l)) INTO result;
 ELSE
  WITH chosen AS (
   -- The accounts asked for, or every bank and cash account (the cash position); each on its normal side.
   SELECT a.id,CASE WHEN (a.type IN ('asset','expense'))<>a.is_contra THEN 1 ELSE -1 END AS sign
   FROM accounting.accounts a
   WHERE CASE WHEN params?'account_ids' THEN a.id::text IN (SELECT jsonb_array_elements_text(params->'account_ids'))
    WHEN params?'account_types' THEN a.type IN (SELECT jsonb_array_elements_text(params->'account_types'))
    ELSE a.subtype IN ('bank','cash') END
  ), moves AS (
   SELECT l.account_id,e.entry_date,l.amount_cents*c.sign AS amount
   FROM accounting.journal_lines l JOIN chosen c ON c.id=l.account_id JOIN accounting.journal_entries e ON e.id=l.entry_id
   WHERE NOT accrual AND e.entry_date<=greatest(end_date,coalesce(compare_end,end_date))
    AND (e.status='posted' OR (working AND e.status='draft' AND (SELECT count(*)>=2 AND coalesce(sum(bl.amount_cents),0)=0 FROM accounting.journal_lines bl WHERE bl.entry_id=e.id)))
   UNION ALL
   SELECT s.account_id,s.entry_date,s.amount_cents*c.sign
   FROM accounting.report_source(params,bounds) s JOIN chosen c ON c.id=s.account_id
   WHERE accrual AND s.entry_date<=greatest(end_date,coalesce(compare_end,end_date))
  ), points AS (
   -- Each period's end (the last, partial one ends at `to`), or each account at `to`.
   SELECT d::date::text AS key,NULL::uuid AS account_id,least((d+step-interval '1 day')::date,end_date) AS at FROM generate_series(date_trunc(unit,start_date),date_trunc(unit,end_date),step) d WHERE timed
   UNION ALL SELECT c.id::text,c.id,end_date FROM chosen c WHERE NOT timed
  ), measured AS (
   SELECT p.*,CASE WHEN compare_start IS NULL THEN NULL WHEN NOT timed THEN compare_end
     WHEN extract(day FROM shift)=0 AND p.at=(date_trunc('month',p.at)+interval '1 month -1 day')::date THEN (date_trunc('month',(p.at-shift)::date)+interval '1 month -1 day')::date
     ELSE (p.at-shift)::date END AS compare_at
   FROM points p
  ), valued AS (
   SELECT m.*,coalesce((SELECT sum(v.amount) FROM moves v WHERE v.entry_date<=m.at AND (m.account_id IS NULL OR v.account_id=m.account_id)),0) AS balance,
    coalesce((SELECT sum(v.amount) FROM moves v WHERE v.entry_date<=m.compare_at AND (m.account_id IS NULL OR v.account_id=m.account_id)),0) AS compare_balance
   FROM measured m
  ), ranked AS (
   SELECT v.*,CASE dimension
     WHEN 'month' THEN to_char(v.key::date,'Mon YYYY')
     WHEN 'quarter' THEN 'Q'||extract(quarter FROM v.key::date)||' '||extract(year FROM v.key::date)
     ELSE (SELECT a.name FROM accounting.accounts a WHERE a.id=v.account_id) END AS label,
    (SELECT a.type FROM accounting.accounts a WHERE a.id=v.account_id) AS account_type,
    row_number() OVER (ORDER BY CASE WHEN timed THEN v.key END,abs(v.balance) DESC,abs(v.compare_balance) DESC,v.key) AS position
   FROM valued v
  )
  SELECT jsonb_build_object(
   'rows',coalesce((SELECT jsonb_agg(jsonb_build_object('key',r.key,'label',r.label)||CASE WHEN r.account_type IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('type',r.account_type) END
    ||jsonb_build_object('balance_cents',r.balance::text)
    ||CASE WHEN compare_start IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('compare',jsonb_build_object('balance_cents',r.compare_balance::text),'change',jsonb_build_object('balance_cents',(r.balance-r.compare_balance)::text)) END
    ORDER BY r.position) FROM ranked r WHERE timed OR r.position<=top_n),'[]'::jsonb),
   'other',(SELECT jsonb_build_object('label','Other ('||count(*)||' accounts)','groups',count(*),'balance_cents',sum(r.balance)::text)
     ||CASE WHEN compare_start IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('compare',jsonb_build_object('balance_cents',sum(r.compare_balance)::text),'change',jsonb_build_object('balance_cents',(sum(r.balance)-sum(r.compare_balance))::text)) END
    FROM ranked r WHERE NOT timed AND r.position>top_n HAVING count(*)>0),
   'total',(SELECT jsonb_build_object('balance_cents',coalesce(sum(v.amount) FILTER(WHERE v.entry_date<=end_date),0)::text)
     ||CASE WHEN compare_start IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('compare',jsonb_build_object('balance_cents',coalesce(sum(v.amount) FILTER(WHERE v.entry_date<=compare_end),0)::text),
      'change',jsonb_build_object('balance_cents',(coalesce(sum(v.amount) FILTER(WHERE v.entry_date<=end_date),0)-coalesce(sum(v.amount) FILTER(WHERE v.entry_date<=compare_end),0))::text)) END
    FROM moves v)) INTO result;
 END IF;
 RETURN jsonb_build_object('from',start_date,'to',end_date,'book_mode',CASE WHEN working THEN 'working' ELSE 'posted' END,'measure',measure,'group_by',dimension,'top',top_n,
  'compare',CASE WHEN compare_start IS NULL THEN NULL ELSE jsonb_build_object('from',compare_start,'to',compare_end) END)
  ||result
  ||jsonb_build_object('quality',jsonb_build_object(
   'draft_count',(SELECT count(*) FROM accounting.journal_entries WHERE status='draft' AND entry_date BETWEEN start_date AND end_date),
   'unbalanced_drafts',(SELECT count(*) FROM accounting.journal_entries e WHERE e.status='draft' AND e.entry_date BETWEEN start_date AND end_date AND (SELECT count(*)<2 OR coalesce(sum(amount_cents),0)<>0 FROM accounting.journal_lines WHERE entry_id=e.id)),
   'uncategorized_lines',(SELECT count(*) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE a.subtype='uncategorized' AND e.status='posted' AND e.entry_date BETWEEN start_date AND end_date),
   'unclassified_cash_lines',0),
   'revision',(SELECT financial_revision::text FROM accounting.settings WHERE id=1));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.breakdown_amounts(income numeric, expense numeric, entries bigint, compare_income numeric, compare_expense numeric, compared boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- One breakdown row's money: income and expense as the profit and loss shows them (both positive), their net,
 -- the entries counted, and with a comparison the compared figures and the change (this period less that one).
 SELECT jsonb_build_object('income_cents',income::text,'expense_cents',expense::text,'net_cents',(income-expense)::text,'count',entries)
  ||CASE WHEN compared THEN jsonb_build_object(
   'compare',jsonb_build_object('income_cents',compare_income::text,'expense_cents',compare_expense::text,'net_cents',(compare_income-compare_expense)::text),
   'change',jsonb_build_object('income_cents',(income-compare_income)::text,'expense_cents',(expense-compare_expense)::text,'net_cents',((income-expense)-(compare_income-compare_expense))::text))
  ELSE '{}'::jsonb END;
$function$
;

CREATE OR REPLACE FUNCTION accounting.cash_lines(params jsonb)
 RETURNS TABLE(id uuid, entry_id uuid, account_id uuid, amount_cents numeric, classification text, allocation_index bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 WITH cash AS (
 SELECT l.* FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id JOIN accounting.journal_entries e ON e.id=l.entry_id
 WHERE a.subtype IN ('bank','cash') AND e.entry_date BETWEEN (params->>'from')::date AND (params->>'to')::date AND (e.status='posted' OR (params->>'mode'='working' AND e.status='draft' AND (SELECT count(*)>=2 AND coalesce(sum(bl.amount_cents),0)=0 FROM accounting.journal_lines bl WHERE bl.entry_id=e.id)))
 AND (params->>'payee' IS NULL OR e.payee_id::text=params->>'payee' OR (params->>'payee'='unassigned' AND e.payee_id IS NULL))
 AND (NOT params?'account_ids' OR a.id::text IN(SELECT jsonb_array_elements_text(params->'account_ids'))) AND (NOT params?'account_types' OR a.type IN(SELECT jsonb_array_elements_text(params->'account_types')))
 ), weights AS (
 SELECT l.id,l.entry_id,l.account_id,l.amount_cents,c.id counter_id,c.sort_order,abs(c.amount_cents::numeric) weight,
 CASE WHEN l.cash_class IS NOT NULL THEN l.cash_class WHEN a.subtype IN ('bank','cash','transit') THEN 'transfer' WHEN a.type='equity' OR a.subtype='loan' THEN 'financing' WHEN a.subtype IN ('fixed_asset','accumulated_depreciation') THEN 'investing' ELSE 'operating' END classification,
 sum(abs(c.amount_cents::numeric)) OVER(PARTITION BY l.id) total_weight
 FROM cash l JOIN accounting.journal_lines c ON c.entry_id=l.entry_id AND sign(c.amount_cents)<>sign(l.amount_cents) JOIN accounting.accounts a ON a.id=c.account_id
 ), shares AS(SELECT *,floor(abs(amount_cents::numeric)*weight/total_weight) base,mod(abs(amount_cents::numeric)*weight,total_weight) remainder FROM weights),ranked AS (
 SELECT *,row_number() OVER(PARTITION BY id ORDER BY remainder DESC,sort_order,counter_id) rn,abs(amount_cents::numeric)-sum(base) OVER(PARTITION BY id) residual FROM shares)
 SELECT id,entry_id,account_id,sign(amount_cents)*(base+CASE WHEN rn<=residual THEN 1 ELSE 0 END),CASE classification WHEN 'transfer' THEN 'internal_transfer' ELSE classification END,sort_order::bigint
 FROM ranked WHERE base+CASE WHEN rn<=residual THEN 1 ELSE 0 END<>0
$function$
;

CREATE OR REPLACE FUNCTION accounting.close_checklist(month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE ending date:=(month+interval '1 month - 1 day')::date;drafts integer;balances jsonb;observations jsonb;
BEGIN
 PERFORM accounting.require_owner();IF extract(day FROM month)<>1 THEN RAISE EXCEPTION 'ACCT_MONTH_REQUIRED';END IF;
 SELECT count(*) INTO drafts FROM accounting.journal_entries WHERE entry_date BETWEEN month AND ending AND status='draft';
 balances:=accounting.report('account_balances',jsonb_build_object('from',month,'to',ending,'mode','working'));
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'account_id',b.account_id,'name',a.name,'book_cents',coalesce(r->>'ending_cents','0'),'observed_balance_cents',b.observed_balance_cents::text,'observed_at',b.observed_at,
  'difference_cents',CASE WHEN b.observed_balance_cents IS NULL THEN NULL ELSE (coalesce((r->>'ending_cents')::bigint,0)-b.observed_balance_cents)::text END) ORDER BY a.name),'[]') INTO observations
  FROM accounting.bank_accounts b JOIN accounting.accounts a ON a.id=b.account_id LEFT JOIN LATERAL (SELECT value r FROM jsonb_array_elements(balances->'rows') WHERE value->>'id'=b.account_id::text) q ON true WHERE NOT b.is_closed;
 RETURN jsonb_build_object('month',month,'month_start',month,'through',ending,'month_ended',ending<(SELECT (now() AT TIME ZONE books_timezone)::date FROM public.business_profile),'reports',accounting.workspace(month,ending),'accounts',observations,'revision',(SELECT financial_revision::text FROM accounting.settings),'drafts',drafts,'ready',drafts=0,'banks',observations,
  'period',(SELECT to_jsonb(p) FROM accounting.periods p WHERE p.month=close_checklist.month));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.close_command(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE t text:=c->>'type';key uuid:=coalesce((c->>'id')::uuid,gen_random_uuid());actor uuid:=accounting.require_owner();r accounting.reconciliations;period accounting.periods;
 v integer;bank uuid;x jsonb;month_date date:=(c->>'month')::date;ending date;checklist jsonb;snapshot jsonb;
BEGIN
 IF t='period.close' THEN t:='period.lock';END IF;
 IF t='reconciliation.unmatch' THEN t:='reconciliation.item.remove';c:=c||jsonb_build_object('item_id',c->'allocation_id');PERFORM set_config('accounting.reason',coalesce(nullif(c->>'reason',''),'Owner removed reconciliation selection'),true);END IF;
 IF t IN ('period.lock','period.reopen') THEN
  IF month_date IS NULL OR extract(day FROM month_date)<>1 THEN RAISE EXCEPTION 'ACCT_MONTH_REQUIRED';END IF;
  SELECT * INTO period FROM accounting.periods WHERE month=month_date;
  IF c?'expected_version' AND (c->>'expected_version')::integer IS DISTINCT FROM coalesce(period.version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF t='period.lock' THEN
   IF period.status='locked' THEN RAISE EXCEPTION 'ACCT_PERIOD_LOCKED';END IF;
   checklist:=accounting.close_checklist(month_date);
   IF (checklist->>'drafts')::integer<>0 THEN RAISE EXCEPTION 'ACCT_DRAFTS_EXIST';END IF;
   IF NOT (checklist->>'ready')::boolean THEN RAISE EXCEPTION 'ACCT_CLOSE_NOT_READY';END IF;
   ending:=(month_date+interval '1 month - 1 day')::date;
   snapshot:=jsonb_build_object('financial_revision',(SELECT financial_revision::text FROM accounting.settings),'trial_balance',accounting.report('trial_balance',jsonb_build_object('as_of',ending)),
    'profit_loss',accounting.report('profit_loss',jsonb_build_object('from',month_date,'to',ending)),'balance_sheet',accounting.report('balance_sheet',jsonb_build_object('as_of',ending)));
   -- With an invoice source the accrual view's month is kept too, so a locked month's accrual figures can be compared later. The legal snapshot above stays cash.
   IF EXISTS(SELECT 1 FROM accounting.invoice_sources) AND (SELECT accrual_start FROM accounting.settings WHERE id=1)<=ending THEN
    BEGIN
     snapshot:=snapshot||jsonb_build_object('accrual',jsonb_build_object('profit_loss',accounting.report('profit_loss',jsonb_build_object('from',month_date,'to',ending,'basis','accrual'))->'totals',
      'balance_sheet',accounting.report('balance_sheet',jsonb_build_object('as_of',ending,'basis','accrual'))->'totals'));
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
   END IF;
   INSERT INTO accounting.periods(month,status,locked_at,locked_by,close_snapshot) VALUES(month_date,'locked',now(),actor,snapshot)
    ON CONFLICT(month) DO UPDATE SET status='locked',locked_at=excluded.locked_at,locked_by=excluded.locked_by,close_snapshot=excluded.close_snapshot,reopen_reason='' RETURNING version INTO v;
  ELSE
   IF period.status IS DISTINCT FROM 'locked' THEN RAISE EXCEPTION 'ACCT_PERIOD_NOT_LOCKED';END IF;
   IF btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED';END IF;
   -- Reopening an earlier month also reopens dependent later snapshots atomically.
   UPDATE accounting.periods SET status='open',locked_at=NULL,locked_by=NULL,close_snapshot=NULL,reopen_reason=c->>'reason' WHERE month>=month_date AND status='locked';
   SELECT version INTO v FROM accounting.periods WHERE month=month_date;
  END IF;
 ELSIF t IN ('reconciliation.save','reconciliation.create') THEN
  SELECT * INTO r FROM accounting.reconciliations WHERE id=key;
  IF c?'expected_version' AND (c->>'expected_version')::integer IS DISTINCT FROM coalesce(r.version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF r.status='completed' THEN RAISE EXCEPTION 'ACCT_RECONCILIATION_COMPLETED';END IF;
  bank:=(c->>'bank_account_id')::uuid;
  IF bank IS NULL THEN
   -- The open link when there is one; a closed account reconciles on its latest link.
   SELECT id INTO bank FROM accounting.bank_accounts WHERE account_id=(c->>'account_id')::uuid ORDER BY is_closed,created_at DESC,id LIMIT 1;
   IF bank IS NULL THEN INSERT INTO accounting.bank_accounts(account_id,is_closed,closed_on) SELECT ra.id,ra.closed_on IS NOT NULL,ra.closed_on FROM accounting.accounts ra WHERE ra.id=(c->>'account_id')::uuid RETURNING id INTO bank;END IF;
  END IF;
  INSERT INTO accounting.reconciliations(id,bank_account_id,statement_start,statement_end,opening_balance_cents,ending_balance_cents,document_id,difference_cents,notes)
   VALUES(key,bank,coalesce(c->>'statement_start',c->>'from')::date,coalesce(c->>'statement_end',c->>'to')::date,coalesce(c->>'opening_balance_cents',c->>'opening_cents')::bigint,coalesce(c->>'ending_balance_cents',c->>'ending_cents')::bigint,(c->>'document_id')::uuid,0,coalesce(c->>'notes',''))
   ON CONFLICT(id) DO UPDATE SET statement_start=excluded.statement_start,statement_end=excluded.statement_end,opening_balance_cents=excluded.opening_balance_cents,ending_balance_cents=excluded.ending_balance_cents,document_id=excluded.document_id,notes=excluded.notes RETURNING version INTO v;
  IF c?'items' THEN
   PERFORM set_config('accounting.reason',coalesce(c->>'reason','Owner updated reconciliation selection'),true);
   DELETE FROM accounting.reconciliation_items WHERE reconciliation_id=key;
   FOR x IN SELECT value FROM jsonb_array_elements(c->'items') LOOP
    INSERT INTO accounting.reconciliation_items(id,reconciliation_id,journal_line_id,amount_cents) VALUES(coalesce((x->>'id')::uuid,gen_random_uuid()),key,coalesce(x->>'journal_line_id',x->>'line_id')::uuid,(x->>'amount_cents')::bigint);
   END LOOP;
   UPDATE accounting.reconciliations SET updated_at=now() WHERE id=key RETURNING version INTO v;
  END IF;
 ELSIF t='reconciliation.allocate' THEN
  SELECT * INTO r FROM accounting.reconciliations WHERE id=key;
  IF r.version IS DISTINCT FROM (c->>'expected_version')::integer THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(c->'allocations') LOOP
   INSERT INTO accounting.reconciliation_items(id,reconciliation_id,journal_line_id,amount_cents) VALUES((x->>'id')::uuid,key,coalesce(x->>'journal_line_id',x->>'entry_line_id')::uuid,(x->>'amount_cents')::bigint);
  END LOOP;
  UPDATE accounting.reconciliations SET updated_at=now() WHERE id=key RETURNING version INTO v;
 ELSIF t IN ('reconciliation.complete','reconciliation.reopen','reconciliation.item.remove') THEN
  SELECT * INTO r FROM accounting.reconciliations WHERE id=key;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  IF r.version IS DISTINCT FROM (c->>'expected_version')::integer THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF t='reconciliation.item.remove' THEN DELETE FROM accounting.reconciliation_items WHERE id=(c->>'item_id')::uuid AND reconciliation_id=key;
  ELSIF t='reconciliation.reopen' AND btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED';END IF;
  UPDATE accounting.reconciliations SET status=CASE t WHEN 'reconciliation.complete' THEN 'completed' ELSE 'in_progress' END,completed_at=CASE WHEN t='reconciliation.complete' THEN now() ELSE NULL END WHERE id=key RETURNING version INTO v;
 ELSE RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND: %',t;
 END IF;
 RETURN jsonb_build_object('id',key,'version',v);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.category_stamp(before_lines jsonb, after_lines jsonb, current_source text, current_actor uuid, actor uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE kind text:=coalesce(nullif(current_setting('accounting.actor_kind',true),''),'owner'); marker text:=nullif(current_setting('accounting.category_source',true),'');
BEGIN
 -- Nothing has a source while a line is still uncategorized.
 IF jsonb_typeof(after_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(after_lines)=0
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(after_lines) l JOIN accounting.accounts a ON a.id::text=lower(l->>'account_id') WHERE a.system_purpose IN ('uncategorized_income','uncategorized_expense')) THEN
  RETURN jsonb_build_object('source',NULL,'actor',NULL);
 END IF;
 -- The same accounts and amounts keep whoever or whatever chose them.
 IF before_lines IS NOT NULL AND accounting.lines_key(before_lines) IS NOT DISTINCT FROM accounting.lines_key(after_lines) THEN
  RETURN jsonb_build_object('source',current_source,'actor',current_actor);
 END IF;
 -- An import names itself; otherwise the person behind the session or the API key. The feed worker never categorizes as anyone.
 IF marker IS NOT NULL THEN RETURN jsonb_build_object('source',marker,'actor',NULL); END IF;
 IF actor IS NULL OR kind NOT IN ('owner','api') THEN RETURN jsonb_build_object('source',NULL,'actor',NULL); END IF;
 RETURN jsonb_build_object('source',CASE WHEN kind='api' THEN 'api' ELSE 'person' END,'actor',actor);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.close_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r accounting.reconciliations;l accounting.journal_lines;entry accounting.journal_entries;
BEGIN
 IF TG_LEVEL='STATEMENT' THEN PERFORM accounting.write_lock();RETURN NULL;END IF;
 IF TG_TABLE_NAME='journal_entries' THEN
  IF NEW.status='posted' AND (TG_OP='INSERT' OR OLD.status IS DISTINCT FROM 'posted') THEN
   UPDATE accounting.reconciliations SET status='in_progress',completed_at=NULL WHERE status='completed' AND NEW.entry_date BETWEEN statement_start AND statement_end
    AND bank_account_id IN(SELECT b.id FROM accounting.journal_lines jl JOIN accounting.bank_accounts b ON b.account_id=jl.account_id WHERE jl.entry_id=NEW.id);
  END IF;RETURN NEW;
 ELSIF TG_TABLE_NAME='reconciliations' THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_NO_HARD_DELETE';END IF;
  IF TG_OP='UPDATE' THEN
   IF OLD.status='completed' AND NEW.status='completed' THEN RAISE EXCEPTION 'ACCT_RECONCILIATION_COMPLETED';END IF;
   IF OLD.status='completed' AND (NEW.bank_account_id,NEW.statement_start,NEW.statement_end,NEW.opening_balance_cents,NEW.ending_balance_cents,NEW.document_id) IS DISTINCT FROM (OLD.bank_account_id,OLD.statement_start,OLD.statement_end,OLD.opening_balance_cents,OLD.ending_balance_cents,OLD.document_id) THEN RAISE EXCEPTION 'ACCT_RECONCILIATION_COMPLETED';END IF;
   NEW.version:=OLD.version+1;NEW.updated_at:=now();
  END IF;
  NEW.difference_cents:=NEW.ending_balance_cents-NEW.opening_balance_cents-coalesce((SELECT sum(amount_cents) FROM accounting.reconciliation_items WHERE reconciliation_id=NEW.id),0);
  IF NEW.status='completed' AND NEW.difference_cents<>0 THEN RAISE EXCEPTION 'ACCT_RECONCILIATION_DIFFERENCE';END IF;
 ELSE
  IF TG_OP='UPDATE' THEN RAISE EXCEPTION 'ACCT_ALLOCATION_IMMUTABLE';END IF;
  SELECT * INTO r FROM accounting.reconciliations WHERE id=CASE WHEN TG_OP='DELETE' THEN OLD.reconciliation_id ELSE NEW.reconciliation_id END;
  IF r.status='completed' THEN RAISE EXCEPTION 'ACCT_RECONCILIATION_COMPLETED';END IF;
  IF TG_OP='DELETE' THEN
   IF btrim(coalesce(current_setting('accounting.reason',true),''))='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED';END IF;
   RETURN OLD;
  END IF;
  SELECT * INTO l FROM accounting.journal_lines WHERE id=NEW.journal_line_id;SELECT * INTO entry FROM accounting.journal_entries WHERE id=l.entry_id;
  IF l.account_id IS DISTINCT FROM (SELECT account_id FROM accounting.bank_accounts WHERE id=r.bank_account_id) OR entry.status IS DISTINCT FROM 'posted' OR entry.entry_date>r.statement_end OR sign(l.amount_cents)<>sign(NEW.amount_cents) OR abs(NEW.amount_cents)>abs(l.amount_cents) THEN RAISE EXCEPTION 'ACCT_RECONCILIATION_ALLOCATION';END IF;
 END IF;
 UPDATE accounting.settings SET financial_revision=financial_revision+1 WHERE id=1;
 RETURN NEW;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.contact_top_categories()
 RETURNS TABLE(party_id uuid, account_id uuid, account_name text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Each contact's dominant category: the account its live entries (drafts and posted) moved the most money through, by absolute amount.
 -- Money accounts, clearing accounts and the uncategorized catch-alls say nothing about what a contact is, so they never count.
 SELECT DISTINCT ON (t.payee_id) t.payee_id,t.account_id,t.name
 FROM (SELECT e.payee_id,l.account_id,a.name,sum(abs(l.amount_cents)) total
  FROM accounting.journal_entries e
  JOIN accounting.journal_lines l ON l.entry_id=e.id
  JOIN accounting.accounts a ON a.id=l.account_id
  WHERE e.payee_id IS NOT NULL AND e.status<>'discarded'
   AND a.subtype NOT IN ('bank','card','cash','transit','undeposited','uncategorized')
   AND coalesce(a.system_purpose,'') NOT IN ('uncategorized_income','uncategorized_expense','transfers_in_transit')
  GROUP BY e.payee_id,l.account_id,a.name) t
 ORDER BY t.payee_id,t.total DESC,t.name,t.account_id;
$function$
;

CREATE OR REPLACE FUNCTION accounting.context(view text, params jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE actor uuid:=accounting.require_owner();result jsonb;key uuid;selected_record jsonb;items jsonb;candidates jsonb;
BEGIN
 IF view='session' THEN RETURN jsonb_build_object('owner_id',actor); END IF;
 IF view='manage' THEN
  RETURN jsonb_build_object('profiles',(SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',id,'version',version,'purpose',system_purpose,'cash_kind',CASE WHEN subtype IN ('bank','cash','card') THEN subtype ELSE 'none' END,'parent_account_id',parent_id,'subtype',subtype,'type',type,'external_names',external_names,'closed_on',closed_on,
    'last_activity_on',CASE WHEN subtype IN ('bank','card','cash') THEN (SELECT max(pe.entry_date) FROM accounting.journal_lines pl JOIN accounting.journal_entries pe ON pe.id=pl.entry_id WHERE pl.account_id=accounts.id AND pe.status<>'discarded') END) ORDER BY code,name),'[]') FROM accounting.accounts),
   'parties',(SELECT coalesce(jsonb_agg(to_jsonb(p)||jsonb_build_object('tax_classification',CASE WHEN contractor_classification='unknown' THEN 'unreviewed' ELSE contractor_classification END,'documentation',documentation_status,'suggested_by_name',(SELECT m.name FROM public.team_members m WHERE m.id=p.suggested_by),'top_category',CASE WHEN t.account_id IS NULL THEN NULL ELSE jsonb_build_object('id',t.account_id,'name',t.account_name) END) ORDER BY p.name),'[]') FROM accounting.parties p LEFT JOIN accounting.contact_top_categories() t ON t.party_id=p.id),
   'periods',(SELECT coalesce(jsonb_agg(to_jsonb(p)||jsonb_build_object('month_start',month,'is_locked',status='locked')),'[]') FROM accounting.periods p),
   'rule_suggestions',(SELECT count(*) FROM accounting.rules WHERE review_status='suggested'),
   'preferences',(SELECT to_jsonb(s)-ARRAY['owner_user_id','financial_revision']||jsonb_build_object('history_start',p.earliest_history_date,'legal_name',p.legal_name,'business_profile',to_jsonb(p)) FROM accounting.settings s CROSS JOIN public.business_profile p));
 ELSIF view='feeds' THEN
  RETURN jsonb_build_object('owner_id',actor,
   'connections',(SELECT coalesce(jsonb_agg(to_jsonb(c)-ARRAY['access_url_encrypted','key_version','checkpoint','lease_run_id'] ORDER BY created_at,id),'[]') FROM accounting.bank_connections c),
   'accounts',(SELECT coalesce(jsonb_agg(to_jsonb(b)||jsonb_build_object('history_start',extract(epoch FROM (b.coverage_from::timestamp AT TIME ZONE p.books_timezone))::bigint::text,'checkpoint',c.checkpoint->>b.provider_account_id,'posting_timezone',p.books_timezone,'balance_sign',coalesce(c.checkpoint->'balance_signs'->b.id::text,'1'),'can_edit_settings',NOT EXISTS(SELECT 1 FROM accounting.bank_transactions o WHERE o.bank_account_id=b.id),'last_movement_on',(SELECT max(o.posted_date) FROM accounting.bank_transactions o WHERE o.bank_account_id=b.id))),'[]') FROM accounting.bank_accounts b JOIN accounting.bank_connections c ON c.id=b.connection_id CROSS JOIN public.business_profile p),
   'identities',(SELECT coalesce(jsonb_agg(d.value||jsonb_build_object('connection_id',c.id,'provider_account_id',d.value->>'raw_provider_account_id','version',coalesce(b.version,0),'feed_account_id',b.id,'last_seen_at',c.updated_at,
    'account',CASE WHEN b.id IS NULL THEN NULL ELSE to_jsonb(b)||jsonb_build_object('history_start',extract(epoch FROM (b.coverage_from::timestamp AT TIME ZONE p.books_timezone))::bigint::text,'checkpoint',c.checkpoint->>b.provider_account_id,'posting_timezone',p.books_timezone,'balance_sign',coalesce(c.checkpoint->'balance_signs'->b.id::text,'1'),'can_edit_settings',NOT EXISTS(SELECT 1 FROM accounting.bank_transactions o WHERE o.bank_account_id=b.id),'last_movement_on',(SELECT max(o.posted_date) FROM accounting.bank_transactions o WHERE o.bank_account_id=b.id)) END,
    'balance',jsonb_build_object('balance_cents',d.value->'balance_cents','available_cents',d.value->'available_cents','balance_at',d.value->'balance_at','issues','[]'::jsonb,'created_at',c.updated_at)) ORDER BY c.created_at,d.key),'[]') FROM accounting.bank_connections c CROSS JOIN public.business_profile p CROSS JOIN LATERAL jsonb_each(coalesce(c.checkpoint->'discovery','{}')) d LEFT JOIN accounting.bank_accounts b ON b.id=d.key::uuid),
   'runs',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.operation_id,'connection_id',a.row_id,'actor_kind',a.actor_kind,'status',CASE WHEN (a.after->>'errors')::int>0 THEN 'incomplete' ELSE 'saved' END,'started_at',a.at,'finished_at',a.at,'error','') ORDER BY a.at DESC),'[]') FROM (SELECT * FROM accounting.audit_log WHERE table_name='bank_connections' AND action='sync' AND after ? 'accounts' ORDER BY at DESC LIMIT 100) a),
   'queue',(SELECT coalesce(jsonb_agg(jsonb_build_object('feed_account_id',b.id,'ready',(SELECT count(*) FROM accounting.bank_transactions o WHERE o.bank_account_id=b.id AND o.review='unmatched' AND state='posted'),'pending',(SELECT count(*) FROM accounting.bank_transactions o WHERE o.bank_account_id=b.id AND state='pending'))),'[]') FROM accounting.bank_accounts b),
   'worker',(SELECT jsonb_build_object('last_tick_at',w.last_tick_at,'last_tick_due',w.last_tick_due,'source',w.source) FROM accounting.feed_worker w WHERE w.id=1));
 ELSIF view='rules' THEN
  RETURN jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'rules',(SELECT coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('description_mode',coalesce(r.conditions->>'description_mode',(SELECT d.key FROM jsonb_each(coalesce(r.conditions->'descriptor_key','{}')) d LIMIT 1)),'description',coalesce(r.conditions->>'description',(SELECT value#>>'{}' FROM jsonb_each(coalesce(r.conditions->'descriptor_key','{}')) LIMIT 1)),'bank_account_id',r.conditions->'bank_account_id','direction',r.conditions->'direction','min_cents',coalesce(r.conditions->>'amount_min','0'),'max_cents',coalesce(r.conditions->>'amount_max','9223372036854775807'),'match_payee_id',r.conditions->'payee_id','category_account_id',r.actions->'account_id','assign_payee_id',r.actions->'payee_id','reason','',
   'suggested_by_name',(SELECT m.name FROM public.team_members m WHERE m.id=r.suggested_by),
   -- Why a rule is off: the change that switched it off (an edit or the owner's pause), or never switched on yet.
   'paused',CASE WHEN r.enabled THEN NULL ELSE coalesce((SELECT jsonb_build_object('cause',CASE a.action WHEN 'rule.save' THEN 'edited' WHEN 'rule.activate' THEN 'paused' ELSE 'other' END,'at',a.at) FROM accounting.audit_log a
    WHERE a.table_name='rules' AND a.row_id=r.id AND coalesce((a.before->>'enabled')::boolean,false) AND NOT coalesce((a.after->>'enabled')::boolean,false) ORDER BY a.id DESC LIMIT 1),jsonb_build_object('cause','never_on','at',r.created_at)) END,
   'suggestion',CASE WHEN r.review_status='suggested' THEN accounting.rule_evidence(r.id) END) ORDER BY priority,id),'[]') FROM accounting.rules r),'aliases',(SELECT coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('party_name',p.name,'match_mode',a.match_kind,'description',a.pattern) ORDER BY a.pattern),'[]') FROM accounting.payee_aliases a JOIN accounting.parties p ON p.id=a.party_id));
 ELSIF view='close-history' THEN
  RETURN jsonb_build_object('periods',(SELECT coalesce(jsonb_agg(to_jsonb(p)||jsonb_build_object('month_start',month,'is_locked',status='locked') ORDER BY month DESC),'[]') FROM accounting.periods p),'reconciliations',(SELECT coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('account_id',b.account_id,'from_date',statement_start,'to_date',statement_end,'opening_cents',opening_balance_cents::text,'ending_cents',ending_balance_cents::text,'difference_cents',difference_cents::text) ORDER BY statement_end DESC),'[]') FROM accounting.reconciliations r JOIN accounting.bank_accounts b ON b.id=r.bank_account_id));
 ELSIF view='tax' THEN
  SELECT id INTO key FROM public.tax_estimates WHERE tax_year=(context.params->>'year')::integer AND deleted_at IS NULL ORDER BY updated_at DESC,id LIMIT 1;
  RETURN accounting.tax_link(key)||jsonb_build_object('_safe_harbor_context',jsonb_build_object('as_of',(SELECT (now() AT TIME ZONE books_timezone)::date FROM public.business_profile),'financial_revision',(SELECT financial_revision::text FROM accounting.settings),'available_documents',(SELECT coalesce(jsonb_agg(d.id),'[]') FROM accounting.documents d WHERE d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path))));
 ELSIF view='evidence' THEN
  key:=(context.params->>'id')::uuid;PERFORM accounting.entry_detail(key);
  RETURN jsonb_build_object('sources',coalesce((SELECT jsonb_agg(jsonb_build_object('id',o.id,'source_system',o.source,'external_id',o.external_id,'observed_at',o.observed_at,'raw_payload',o.raw_payload)) FROM accounting.bank_transactions o WHERE EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE m.bank_transaction_id=o.id AND l.entry_id=key)),'[]'),
   'notes',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.after->>'note_id','note',a.after->>'note','created_at',a.at) ORDER BY a.at),'[]') FROM accounting.audit_log a WHERE a.row_id=key AND a.action='entry.annotate' AND a.after ? 'note_id'),
   'documents',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',d.id,'original_name',d.name,'size_bytes',d.size_bytes::text,'mime_type',d.mime)),'[]') FROM accounting.documents d JOIN accounting.document_links l ON l.document_id=d.id WHERE l.entry_id=key),
   'rules',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.id::text,'rule_id',a.before->>'rule_id','rule_version',(a.before->>'rule_version')::integer,'rule_name',a.before->'winner'->>'name','created_at',a.at,'before_value',a.before,'after_value',a.after) ORDER BY a.id),'[]') FROM accounting.audit_log a WHERE a.row_id=key AND a.action='rule.applied'),
   'audit',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.id::text,'table_name',a.table_name,'action',a.action,'recorded_at',a.at,'before_value',a.before,'after_value',a.after) ORDER BY a.at DESC),'[]') FROM accounting.audit_log a WHERE a.row_id=key));
 ELSIF view='tax-snapshot' THEN RETURN accounting.tax_link((context.params->>'id')::uuid)->'snapshot';
 ELSIF view='period-impact' THEN
  RETURN jsonb_build_object('month',(context.params->>'month')::date,'revision',(SELECT financial_revision::text FROM accounting.settings),'periods',(SELECT coalesce(jsonb_agg(to_jsonb(p)||jsonb_build_object('month_start',p.month,'is_locked',p.status='locked') ORDER BY p.month),'[]') FROM accounting.periods p WHERE p.month>=(context.params->>'month')::date),'snapshots',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'kind',kind,'from_date',from_date,'to_date',to_date,'revision',financial_revision::text) ORDER BY created_at DESC),'[]') FROM accounting.report_snapshots WHERE to_date>=(context.params->>'month')::date));
 ELSIF view='cash-review' THEN
  SELECT jsonb_build_object('line_id',l.id,'entry_id',e.id,'entry_date',e.entry_date,'memo',e.memo,'account_name',a.name,'amount_cents',l.amount_cents::text,'version',e.version,'status',e.status,
   'allocations',(SELECT coalesce(jsonb_agg(jsonb_build_object('classification',c.classification,'amount_cents',c.amount_cents::text,'note',CASE WHEN l.cash_class IS NULL THEN 'Derived from counter-account' ELSE e.reason END)),'[]') FROM accounting.cash_lines(jsonb_build_object('from',e.entry_date,'to',e.entry_date,'mode','working')) c WHERE c.id=l.id)) INTO result
   FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id JOIN accounting.accounts a ON a.id=l.account_id WHERE l.id=(context.params->>'line')::uuid;
  IF result IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;RETURN result;
 ELSIF view='reconciliation' THEN
  key:=(context.params->>'id')::uuid;
  WITH records AS (SELECT r.*,b.account_id FROM accounting.reconciliations r JOIN accounting.bank_accounts b ON b.id=r.bank_account_id WHERE (context.params->>'account' IS NULL OR b.account_id=(context.params->>'account')::uuid))
  SELECT jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'statements',coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('from_date',statement_start,'to_date',statement_end,'opening_cents',opening_balance_cents::text,'ending_cents',ending_balance_cents::text,'difference_cents',difference_cents::text) ORDER BY statement_end DESC),'[]')) INTO result FROM records r;
  SELECT to_jsonb(r)||jsonb_build_object('account_id',b.account_id,'from_date',statement_start,'to_date',statement_end,'opening_cents',opening_balance_cents::text,'ending_cents',ending_balance_cents::text,'difference_cents',difference_cents::text) INTO selected_record FROM accounting.reconciliations r JOIN accounting.bank_accounts b ON b.id=r.bank_account_id WHERE r.id=key;
  IF key IS NOT NULL AND selected_record IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',i.id,'journal_line_id',i.journal_line_id,'entry_date',e.entry_date,'description',e.memo,'amount_cents',i.amount_cents::text) ORDER BY e.entry_date,i.id),'[]') INTO items FROM accounting.reconciliation_items i JOIN accounting.journal_lines l ON l.id=i.journal_line_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE i.reconciliation_id=key;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',l.id,'entry_id',e.id,'entry_date',e.entry_date,'memo',e.memo,'amount_cents',l.amount_cents::text,'remaining_cents',(l.amount_cents-coalesce((SELECT sum(amount_cents) FROM accounting.reconciliation_items WHERE journal_line_id=l.id),0))::text) ORDER BY e.entry_date,l.id),'[]') INTO candidates FROM (SELECT l.* FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE l.account_id=coalesce(selected_record->>'account_id',context.params->>'account')::uuid AND e.status='posted' AND (selected_record IS NULL OR e.entry_date<=(selected_record->>'statement_end')::date) ORDER BY e.entry_date,l.id LIMIT 100 OFFSET coalesce((context.params->>'offset')::int,0)) l JOIN accounting.journal_entries e ON e.id=l.entry_id;
  RETURN result||jsonb_build_object('statement',selected_record,'proof',CASE WHEN selected_record IS NULL THEN NULL ELSE jsonb_build_object('ready',(selected_record->>'difference_cents')::numeric=0,'statement_difference_cents',selected_record->>'difference_cents','item_count',jsonb_array_length(items)) END,'items',items,'item_count',jsonb_array_length(items),'lines',candidates,'line_count',(SELECT count(*) FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE l.account_id=coalesce(selected_record->>'account_id',context.params->>'account')::uuid AND e.status='posted' AND (selected_record IS NULL OR e.entry_date<=(selected_record->>'statement_end')::date)));
 ELSIF view='transfers' THEN
  WITH movements AS (SELECT e.transfer_group_id,e.id,e.entry_date,e.memo,e.version,l.amount_cents,a.name,
    EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id) reversed
    FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id JOIN accounting.accounts a ON a.id=l.account_id WHERE e.status='posted' AND e.reverses_entry_id IS NULL AND e.transfer_group_id IS NOT NULL AND a.subtype IN ('bank','cash','card')),
  grouped AS (SELECT transfer_group_id id,max(version) version,CASE WHEN bool_or(reversed) THEN 'corrected' ELSE 'posted' END status,
   (array_agg(id ORDER BY entry_date,id) FILTER(WHERE amount_cents<0))[1] outgoing_entry_id,(array_agg(id ORDER BY entry_date,id) FILTER(WHERE amount_cents>0))[1] incoming_entry_id,
   min(entry_date) FILTER(WHERE amount_cents<0) outgoing_date,max(entry_date) FILTER(WHERE amount_cents>0) incoming_date,max(abs(amount_cents))::text amount_cents,min(memo) memo,
   max(name) FILTER(WHERE amount_cents<0) from_name,max(name) FILTER(WHERE amount_cents>0) to_name,
   min(entry_date) FILTER(WHERE amount_cents<0)<=(context.params->>'to')::date AND max(entry_date) FILTER(WHERE amount_cents>0)>(context.params->>'to')::date in_transit FROM movements GROUP BY transfer_group_id),
  scoped AS(SELECT * FROM grouped WHERE CASE WHEN context.params->>'id' IS NOT NULL THEN id=(context.params->>'id')::uuid ELSE outgoing_date<=(context.params->>'to')::date AND incoming_date>=(context.params->>'from')::date END),
  paged AS(SELECT * FROM scoped ORDER BY outgoing_date DESC,id LIMIT least(greatest(coalesce((context.params->>'limit')::int,100),1),200) OFFSET coalesce((context.params->>'offset')::int,0))
  SELECT jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'total',(SELECT count(*) FROM scoped),'groups',(SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY outgoing_date DESC,id),'[]') FROM paged p)) INTO result;RETURN result;
 ELSIF view='tax-history' THEN
  WITH scoped AS (SELECT a.id,a.at,a.reason,a.after FROM accounting.audit_log a
   WHERE a.table_name=CASE context.params->>'kind' WHEN 'mapping' THEN 'tax_mappings' WHEN 'adjustment' THEN 'tax_adjustments' WHEN 'basis' THEN 'tax_links' ELSE 'tax_mappings' END
    AND a.after IS NOT NULL
    AND (context.params->>'year' IS NULL OR (a.after->>'tax_year')::integer=(context.params->>'year')::integer)
    AND (context.params->>'key' IS NULL OR a.row_id=(context.params->>'key')::uuid OR a.after->>'account_id'=context.params->>'key' OR a.after->>'id'=context.params->>'key'))
  SELECT jsonb_build_object('count',(SELECT count(*) FROM scoped),'rows',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',s.id,'version',coalesce((s.after->>'version')::integer,1),'created_at',s.at,
    'reason',coalesce(nullif(s.reason,''),s.after->>'reason',s.after->>'notes',''),'concept',s.after->>'concept','amount_cents',s.after->>'amount_cents','effective_date',s.after->>'effective_date',
    'deductible_bps',(s.after->>'deductible_bps')::integer,'through_date',s.after->>'cutoff_date','document_id',s.after->>'document_id') ORDER BY s.at DESC),'[]')
   FROM (SELECT * FROM scoped ORDER BY at DESC LIMIT 50 OFFSET coalesce((context.params->>'offset')::integer,0)) s)) INTO result;RETURN result;
 END IF;
 RAISE EXCEPTION 'ACCT_INVALID_VIEW';
END $function$
;

CREATE OR REPLACE FUNCTION accounting.contractor_report(year integer, cutoff date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE threshold bigint;result jsonb;through_date date:=coalesce(cutoff,make_date(year,12,31));
BEGIN
 PERFORM accounting.require_owner();
 IF extract(year FROM through_date)<>year THEN RAISE EXCEPTION 'ACCT_TAX_RANGE';END IF;
 IF year BETWEEN 2022 AND 2025 THEN threshold:=60000;ELSIF year=2026 THEN threshold:=200000;ELSE RAISE EXCEPTION 'ACCT_CONTRACTOR_YEAR_RULE_REQUIRED';END IF;
 SELECT jsonb_build_object('year',year,'through',through_date,'revision',(SELECT financial_revision::text FROM accounting.settings),'threshold_cents',threshold::text,
  'rows',coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'contractor_classification',contractor_classification,'documentation_status',documentation_status,'paid_cents',paid::text,'card_cents',card::text,'meets_threshold',paid>=threshold) ORDER BY name,id),'[]')) INTO result FROM (
 SELECT p.id,p.name,p.contractor_classification,p.documentation_status,
 -coalesce(sum(l.amount_cents) FILTER(WHERE a.subtype IN ('bank','cash')),0) paid,-coalesce(sum(l.amount_cents) FILTER(WHERE a.subtype='card'),0) card
 FROM accounting.parties p LEFT JOIN accounting.journal_entries e ON e.payee_id=p.id AND e.status='posted' AND e.entry_date BETWEEN make_date(year,1,1) AND through_date
 LEFT JOIN accounting.journal_lines l ON l.entry_id=e.id LEFT JOIN accounting.accounts a ON a.id=l.account_id WHERE 'contractor'=ANY(p.roles) GROUP BY p.id) rows;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.descriptor_key(value text)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v text := upper(value);
BEGIN
 IF v IS NULL THEN RETURN NULL; END IF;
 v:=regexp_replace(v,'\*[[:space:]]*[0-9].*$','','g');
 v:=regexp_replace(v,'\m[0-9]{1,4}[-/.][0-9]{1,2}[-/.][0-9]{1,4}\M',' ','g');
 v:=regexp_replace(v,'\m(JAN(UARY)?|FEB(RUARY)?|MAR(CH)?|APR(IL)?|MAY|JUN(E)?|JUL(Y)?|AUG(UST)?|SEP(TEMBER)?|OCT(OBER)?|NOV(EMBER)?|DEC(EMBER)?)[[:space:]]+[0-9]{1,2}(,?[[:space:]]+[0-9]{4})?\M',' ','g');
 v:=regexp_replace(v,'\m[0-9]{1,2}[[:space:]]+(JAN(UARY)?|FEB(RUARY)?|MAR(CH)?|APR(IL)?|MAY|JUN(E)?|JUL(Y)?|AUG(UST)?|SEP(TEMBER)?|OCT(OBER)?|NOV(EMBER)?|DEC(EMBER)?)([[:space:]]+[0-9]{4})?\M',' ','g');
 v:=regexp_replace(v,'#[[:space:]]*[0-9]+|[0-9]{4,}',' ','g');
 v:=regexp_replace(v,'\m(POS|DEBIT|CREDIT|PURCHASE|PAYMENT|CARD|ACH|RECURRING)\M',' ','g');
 RETURN btrim(regexp_replace(v,'[[:space:]]+',' ','g'));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.document_access(path text, uploading boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 SELECT EXISTS(SELECT 1 FROM accounting.settings WHERE id=1 AND (owner_user_id=auth.uid() OR public.has_permission('accounting.manage'))) AND EXISTS(SELECT 1 FROM accounting.documents WHERE storage_path=path AND status<>'archived') AND (NOT uploading OR NOT EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='accounting-private' AND name=path))
$function$
;

CREATE OR REPLACE FUNCTION accounting.documents(filter jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb;
BEGIN
 PERFORM accounting.require_owner();
 SELECT jsonb_build_object('documents',coalesce(jsonb_agg(to_jsonb(d)||jsonb_build_object('original_name',d.name,'mime_type',d.mime,'content_hash',d.sha256,'size_bytes',d.size_bytes::text,'created_at',d.uploaded_at,'storage_key',d.storage_path,'state',CASE WHEN d.status='archived' THEN 'archived' WHEN EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path) THEN 'available' ELSE 'uploading' END,
  'links',(SELECT coalesce(jsonb_agg(to_jsonb(l)),'[]') FROM accounting.document_links l WHERE document_id=d.id),
  'entries',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.id,'memo',e.memo,'entry_date',e.entry_date) ORDER BY e.entry_date DESC,e.id),'[]') FROM accounting.document_links l JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE l.document_id=d.id)) ORDER BY uploaded_at DESC),'[]')) INTO result
 FROM accounting.documents d WHERE (filter->>'id' IS NULL OR d.id=(filter->>'id')::uuid) AND (filter->>'status' IS NULL OR d.status=filter->>'status');
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.entry_detail(entry uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb; extra jsonb; bank_account uuid;
BEGIN
 PERFORM accounting.require_reader();
 SELECT to_jsonb(e)||jsonb_build_object('primary_origin',e.origin,
  'reversed_by_entry_id',(SELECT id FROM accounting.journal_entries WHERE reverses_entry_id=e.id),
  'restored_by_entry_id',(SELECT id FROM accounting.journal_entries WHERE restores_entry_id=e.id),
  'replacement_entry_id',(SELECT id FROM accounting.journal_entries WHERE replaces_entry_id=e.id LIMIT 1),
  'payroll_run_id',(SELECT id FROM accounting.payroll_runs WHERE entry_id=e.id AND status='posted' ORDER BY pay_date,id LIMIT 1),
  'payroll_run_ids',(SELECT coalesce(jsonb_agg(id ORDER BY pay_date,id),'[]'::jsonb) FROM accounting.payroll_runs WHERE entry_id=e.id AND status='posted'),
  'restore_workflow',CASE WHEN e.transfer_group_id IS NOT NULL THEN 'transfer' WHEN e.register_id IS NOT NULL THEN 'register' WHEN EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.entry_id=e.id OR (coalesce(p.ytd->'patriot_import',p.ytd->'gusto_import')->>'original_entry_id'=e.id::text AND coalesce(p.ytd->'patriot_import',p.ytd->'gusto_import')->>'journal_mode'='created')) THEN 'payroll' ELSE NULL END,
  -- The own account on the other side of a linked transfer, so either leg can name where the money went or came from.
  'transfer_account_id',CASE WHEN e.transfer_group_id IS NOT NULL THEN (SELECT l.account_id FROM accounting.journal_entries g JOIN accounting.journal_lines l ON l.entry_id=g.id JOIN accounting.accounts a ON a.id=l.account_id
   WHERE g.transfer_group_id=e.transfer_group_id AND g.id<>e.id AND g.reverses_entry_id IS NULL AND a.subtype IN ('bank','card','cash') ORDER BY g.entry_date,l.sort_order LIMIT 1) END,
  'payee_name',(SELECT p.name FROM accounting.parties p WHERE p.id=e.payee_id),
  -- Who or what chose the category, kept through review: a person, an API key's member, a rule, the books' own fill, a matched transfer or an import.
  'categorized_by',CASE WHEN e.category_source IS NOT NULL THEN jsonb_strip_nulls(jsonb_build_object('source',e.category_source,
   'self',CASE WHEN e.category_actor IS NOT NULL THEN e.category_actor=auth.uid() END,
   'actor_name',(SELECT m.name FROM public.team_members m WHERE m.auth_user_id=e.category_actor),
   'actor_role',(SELECT m.role FROM public.team_members m WHERE m.auth_user_id=e.category_actor),
   'rule_name',CASE WHEN e.category_source='rule' THEN (SELECT r.name FROM accounting.rules r WHERE r.id=e.applied_rule_id) END)) END,
  'context',jsonb_build_object('kind',e.kind,'payee_id',e.payee_id),'prior_treatment',NULL,
  'lines',coalesce((SELECT jsonb_agg(to_jsonb(l)||jsonb_build_object('amount_cents',l.amount_cents::text) ORDER BY l.sort_order) FROM accounting.journal_lines l WHERE l.entry_id=e.id),'[]')) INTO result
 FROM accounting.journal_entries e WHERE e.id=entry;
 IF result IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
 -- The table name lets the lookup use audit_row's index; without it every entry read scanned the whole log.
 SELECT coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('id',a.id::text) ORDER BY a.id),'[]') INTO extra FROM accounting.audit_log a WHERE a.table_name='journal_entries' AND a.row_id=entry;
 result:=result||jsonb_build_object('audit',extra,'matches','[]'::jsonb,'documents','[]'::jsonb);
 IF to_regclass('accounting.bank_matches') IS NOT NULL THEN
  SELECT l.account_id INTO bank_account FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=entry AND a.subtype IN ('bank','card','cash') ORDER BY l.sort_order LIMIT 1;
  IF bank_account IS NOT NULL AND result->>'descriptor_key' IS NOT NULL THEN
   EXECUTE 'SELECT accounting.prior_summary($1,$2,10)' INTO extra USING result->>'descriptor_key',bank_account;
   result:=result||jsonb_build_object('prior_treatment',extra-ARRAY['entries','memo','last_date']);
  END IF;
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(m)||jsonb_build_object(''amount_cents'',m.amount_cents::text)),''[]''::jsonb) FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=$1' INTO extra USING entry;
  result:=result||jsonb_build_object('matches',extra);
  IF result->>'status'='draft' THEN
   -- What the books did to this draft on their own, and the transfer they would suggest when nothing was sure enough to pair.
   IF result->>'fill_source' IS NOT NULL THEN
    result:=result||jsonb_build_object('fill',jsonb_strip_nulls(jsonb_build_object('source',result->>'fill_source',
     'rule_name',CASE WHEN result->>'fill_source'='rule' THEN (SELECT name FROM accounting.rules WHERE id=(result->>'applied_rule_id')::uuid) END,
     'pair_entry_date',(SELECT p.entry_date FROM accounting.journal_entries p WHERE p.id=(result->>'pair_entry_id')::uuid),
     'pair_account_id',(SELECT l.account_id FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=(result->>'pair_entry_id')::uuid AND a.subtype IN ('bank','card','cash') ORDER BY l.sort_order LIMIT 1))));
   END IF;
   EXECUTE 'SELECT accounting.transfer_candidate($1)' INTO extra USING entry;
   IF extra IS NOT NULL THEN result:=result||jsonb_build_object('transfer_suggestion',extra); END IF;
  END IF;
 END IF;
 IF to_regclass('accounting.document_links') IS NOT NULL THEN
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(d)),''[]''::jsonb) FROM accounting.documents d JOIN accounting.document_links l ON l.document_id=d.id WHERE l.entry_id=$1' INTO extra USING entry;
  result:=result||jsonb_build_object('documents',extra);
 END IF;
 -- The invoices this deposit pays, and the open invoices it looks like it pays while some of it is still unapplied.
 result:=result||jsonb_build_object('invoice_links',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id,'version',p.version,'invoice_id',i.id,'number',i.number,'project_name',i.project_name,'amount_cents',p.amount_cents::text,'matched_by',p.matched_by,'sync_state',p.sync_state,'last_error',p.last_error,'live',accounting.invoice_payment_live(p.id)) ORDER BY i.issue_date,i.number,p.id),'[]') FROM accounting.invoice_payments p JOIN accounting.invoices i ON i.id=p.invoice_id WHERE p.entry_id=entry AND p.removed_at IS NULL));
 extra:=accounting.invoice_candidates(entry);
 IF extra IS NOT NULL THEN result:=result||jsonb_build_object('invoice_suggestion',extra); END IF;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.entry_history(entry uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE root_id uuid; ids uuid[]; result jsonb;
BEGIN
 PERFORM accounting.require_owner();
 WITH RECURSIVE ancestors AS (
  SELECT id,coalesce(reverses_entry_id,replaces_entry_id,restores_entry_id) parent FROM accounting.journal_entries WHERE id=entry
  UNION
  SELECT e.id,coalesce(e.reverses_entry_id,e.replaces_entry_id,e.restores_entry_id) FROM accounting.journal_entries e JOIN ancestors a ON a.parent=e.id
 ) SELECT id INTO root_id FROM ancestors WHERE parent IS NULL;
 IF root_id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
 WITH RECURSIVE family AS (
  SELECT id FROM accounting.journal_entries WHERE id=root_id
  UNION
  SELECT e.id FROM accounting.journal_entries e JOIN family f ON coalesce(e.reverses_entry_id,e.replaces_entry_id,e.restores_entry_id)=f.id
 ) SELECT array_agg(id) INTO ids FROM family;
 SELECT jsonb_build_object('reference',root_id,'entries',coalesce(jsonb_agg(jsonb_build_object(
  'id',e.id,'entry_date',e.entry_date,'created_at',e.created_at,'memo',e.memo,'reason',e.reason,'status',e.status,
  'action',CASE WHEN e.id=root_id THEN 'Original' WHEN e.reverses_entry_id IS NOT NULL THEN 'Reversal' WHEN e.restores_entry_id IS NOT NULL THEN 'Restoration' ELSE 'Replacement' END,
  'actor',CASE WHEN e.created_by=auth.uid() THEN 'You' WHEN e.created_by IS NULL THEN 'System' ELSE 'Another user' END,
  'payroll_run_id',(SELECT id FROM accounting.payroll_runs p WHERE p.entry_id=e.id ORDER BY p.created_at DESC LIMIT 1)
 ) ORDER BY e.created_at,CASE WHEN e.id=root_id THEN 0 WHEN e.reverses_entry_id IS NOT NULL THEN 1 ELSE 2 END,e.id),'[]')) INTO result
 FROM accounting.journal_entries e WHERE e.id=ANY(ids);
 RETURN result||jsonb_build_object('documents',(SELECT coalesce(jsonb_agg(to_jsonb(d)||jsonb_build_object('original_name',d.name,'size_bytes',d.size_bytes::text)),'[]') FROM accounting.documents d WHERE d.status<>'archived' AND EXISTS(SELECT 1 FROM accounting.document_links dl WHERE dl.document_id=d.id AND (dl.entry_id=ANY(ids) OR dl.payroll_run_id IN (SELECT p.id FROM accounting.payroll_runs p WHERE p.entry_id=ANY(ids))))));
END $fn$;
REVOKE ALL ON FUNCTION accounting.accrual_accounts() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.accrual_accounts() TO "postgres";

REVOKE ALL ON FUNCTION accounting.entry_history(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION accounting.entry_history(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION accounting.entry_lines(entry uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',l.account_id,'amount_cents',l.amount_cents::text)),'[]'::jsonb) FROM accounting.journal_lines l WHERE l.entry_id=entry
$function$
;

CREATE OR REPLACE FUNCTION accounting.guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE e accounting.journal_entries; a accounting.accounts; parent accounting.accounts; d date; inherits boolean:=false;
BEGIN
 IF TG_LEVEL='STATEMENT' THEN PERFORM accounting.write_lock(); RETURN NULL; END IF;
 IF TG_TABLE_NAME IN ('audit_log','command_receipts') THEN
  IF TG_TABLE_NAME='command_receipts' THEN
   IF TG_OP='DELETE' AND OLD.created_at<now()-interval '90 days' THEN RETURN OLD; END IF;
  END IF;
  RAISE EXCEPTION 'ACCT_APPEND_ONLY';
 END IF;
 IF TG_TABLE_NAME='settings' THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_SETTINGS_REQUIRED'; END IF;
  IF TG_OP='UPDATE' AND NEW.owner_user_id IS DISTINCT FROM OLD.owner_user_id THEN RAISE EXCEPTION 'ACCT_OWNER_IMMUTABLE'; END IF;
 ELSIF TG_TABLE_NAME='journal_entries' THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_NO_HARD_DELETE'; END IF;
  IF TG_OP='INSERT' THEN
   NEW.descriptor_key:=accounting.descriptor_key(NEW.source_description);
   PERFORM accounting.require_open(NEW.entry_date);
   INSERT INTO accounting.periods(month) VALUES(date_trunc('month',NEW.entry_date)::date) ON CONFLICT DO NOTHING;
  ELSE
   -- Provenance never changes, except once by the backfill below: a correction made before
   -- corrections kept their bank description takes its original's.
   inherits:=current_setting('accounting.action',true)='entry.provenance.backfill' AND OLD.source_description IS NULL AND OLD.replaces_entry_id IS NOT NULL
    AND NEW.source_description IS NOT NULL AND NEW.source_description=(SELECT o.source_description FROM accounting.journal_entries o WHERE o.id=OLD.replaces_entry_id)
    AND NEW.descriptor_key IS NOT DISTINCT FROM accounting.descriptor_key(NEW.source_description);
   IF NEW.id IS DISTINCT FROM OLD.id OR (NOT inherits AND (NEW.source_description IS DISTINCT FROM OLD.source_description OR NEW.descriptor_key IS DISTINCT FROM OLD.descriptor_key)) OR NEW.origin IS DISTINCT FROM OLD.origin OR NEW.created_at IS DISTINCT FROM OLD.created_at OR NEW.created_by IS DISTINCT FROM OLD.created_by THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_PROVENANCE'; END IF;
   IF OLD.transfer_group_id IS NOT NULL AND NEW.transfer_group_id IS DISTINCT FROM OLD.transfer_group_id THEN RAISE EXCEPTION 'ACCT_TRANSFER_GROUP_IMMUTABLE'; END IF;
   IF OLD.status='discarded' THEN RAISE EXCEPTION 'ACCT_DISCARDED'; END IF;
   -- A proposed transfer leg leaves draft only through transfer.confirm or after an unpair; how a draft was filled is a draft-only marker.
   IF NEW.status<>'draft' AND NEW.pair_entry_id IS NOT NULL THEN RAISE EXCEPTION 'ACCT_TRANSFER_PAIR_CONFIRM'; END IF;
   IF NEW.status<>'draft' THEN NEW.fill_source:=NULL; END IF;
   -- Who or what categorized a posted entry is fixed with it; only the one-time history backfill may fill a source the books never recorded.
   IF OLD.status='posted' AND (to_jsonb(NEW)-ARRAY['memo','payee_id','reason','register_id','transfer_group_id','review_pending','version','updated_at']-CASE WHEN OLD.category_source IS NULL AND current_setting('accounting.action',true)='entry.source.backfill' THEN ARRAY['category_source','category_actor'] ELSE ARRAY[]::text[] END-CASE WHEN inherits THEN ARRAY['source_description','descriptor_key'] ELSE ARRAY[]::text[] END) IS DISTINCT FROM (to_jsonb(OLD)-ARRAY['memo','payee_id','reason','register_id','transfer_group_id','review_pending','version','updated_at']-CASE WHEN OLD.category_source IS NULL AND current_setting('accounting.action',true)='entry.source.backfill' THEN ARRAY['category_source','category_actor'] ELSE ARRAY[]::text[] END-CASE WHEN inherits THEN ARRAY['source_description','descriptor_key'] ELSE ARRAY[]::text[] END) THEN RAISE EXCEPTION 'ACCT_POSTED_IMMUTABLE'; END IF;
   IF OLD.status<>'posted' THEN PERFORM accounting.require_open(OLD.entry_date); PERFORM accounting.require_open(NEW.entry_date); END IF;
   -- A closed bank or card account takes nothing dated after its closing day; history up to it stays editable.
   IF NEW.entry_date>OLD.entry_date AND NEW.status<>'discarded' AND EXISTS(SELECT 1 FROM accounting.journal_lines cl JOIN accounting.accounts ca ON ca.id=cl.account_id WHERE cl.entry_id=NEW.id AND ca.closed_on<NEW.entry_date) THEN RAISE EXCEPTION 'ACCT_ACCOUNT_CLOSED'; END IF;
   NEW.version:=OLD.version+1; NEW.updated_at:=now();
  END IF;
  IF NEW.reverses_entry_id IS NOT NULL THEN
   SELECT * INTO e FROM accounting.journal_entries WHERE id=NEW.reverses_entry_id;
   IF e.status<>'posted' OR NEW.entry_date<e.entry_date OR btrim(NEW.reason)='' THEN RAISE EXCEPTION 'ACCT_INVALID_REVERSAL_DATE_OR_REASON'; END IF;
  END IF;
  IF NEW.replaces_entry_id IS NOT NULL THEN
   SELECT * INTO e FROM accounting.journal_entries WHERE id=NEW.replaces_entry_id;
   IF NEW.entry_date<(SELECT earliest_history_date FROM public.business_profile WHERE id=1) OR btrim(NEW.reason)='' THEN RAISE EXCEPTION 'ACCT_INVALID_CORRECTION_DATE_OR_REASON'; END IF;
  END IF;
 ELSIF TG_TABLE_NAME='journal_lines' THEN
  IF TG_OP='UPDATE' AND (NEW.id<>OLD.id OR NEW.entry_id<>OLD.entry_id) THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_IDENTITY'; END IF;
  SELECT * INTO e FROM accounting.journal_entries WHERE id=CASE WHEN TG_OP='DELETE' THEN OLD.entry_id ELSE NEW.entry_id END;
  IF e.status<>'draft' THEN RAISE EXCEPTION 'ACCT_IMMUTABLE'; END IF;
  PERFORM accounting.require_open(e.entry_date);
  IF TG_OP<>'DELETE' THEN
   SELECT * INTO a FROM accounting.accounts WHERE id=NEW.account_id;
   IF a.is_archived THEN RAISE EXCEPTION 'ACCT_ACCOUNT_ARCHIVED'; END IF;
   IF a.closed_on<e.entry_date THEN RAISE EXCEPTION 'ACCT_ACCOUNT_CLOSED'; END IF;
   -- The accrual view's receivable, unbilled and billed-in-advance lines are computed, never posted.
   IF a.system_purpose IN ('accounts_receivable','unbilled_revenue','deferred_revenue') THEN RAISE EXCEPTION 'ACCT_ACCRUAL_ACCOUNT'; END IF;
  END IF;
 ELSIF TG_TABLE_NAME='accounts' THEN
  IF TG_OP<>'DELETE' AND (
   (NEW.subtype IN ('bank','cash','undeposited','transit','fixed_asset','accumulated_depreciation','receivable') AND NEW.type<>'asset') OR
   (NEW.subtype IN ('card','loan','payroll_liability') AND NEW.type<>'liability') OR
   (NEW.subtype IN ('owner_equity','retained_earnings','opening_balance') AND NEW.type<>'equity') OR
   (NEW.subtype='revenue' AND NEW.type<>'income') OR
   (NEW.subtype IN ('operating_expense','payroll_expense') AND NEW.type<>'expense') OR
   (NEW.subtype IN ('bank','cash','card') AND NEW.is_contra) OR
   (NEW.subtype='accumulated_depreciation' AND NOT NEW.is_contra)
  ) THEN RAISE EXCEPTION 'ACCT_ACCOUNT_KIND';END IF;
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_NO_HARD_DELETE'; END IF;
  IF TG_OP='UPDATE' THEN
   IF NEW.id<>OLD.id THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_ID'; END IF;
   IF (NEW.type,NEW.subtype,NEW.is_contra) IS DISTINCT FROM (OLD.type,OLD.subtype,OLD.is_contra) AND EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.journal_entries posted_entry ON posted_entry.id=l.entry_id WHERE l.account_id=OLD.id AND posted_entry.status='posted') THEN RAISE EXCEPTION 'ACCT_ACCOUNT_IN_USE'; END IF;
   IF NEW.system_purpose IS DISTINCT FROM OLD.system_purpose AND OLD.system_purpose IS NOT NULL THEN RAISE EXCEPTION 'ACCT_SYSTEM_ACCOUNT'; END IF;
   NEW.version:=OLD.version+1; NEW.updated_at:=now();
  END IF;
  IF NEW.parent_id IS NOT NULL THEN
   SELECT * INTO parent FROM accounting.accounts WHERE id=NEW.parent_id;
   IF parent.parent_id IS NOT NULL OR parent.type<>NEW.type OR EXISTS(SELECT 1 FROM accounting.accounts WHERE parent_id=NEW.id) THEN RAISE EXCEPTION 'ACCT_INVALID_ACCOUNT_PARENT'; END IF;
  END IF;
  IF NEW.is_archived AND (NEW.system_purpose IS NOT NULL OR coalesce((SELECT sum(l.amount_cents) FROM accounting.journal_lines l JOIN accounting.journal_entries posted_entry ON posted_entry.id=l.entry_id WHERE l.account_id=NEW.id AND posted_entry.status='posted'),0)<>0) THEN RAISE EXCEPTION 'ACCT_ACCOUNT_IN_USE'; END IF;
 ELSIF TG_TABLE_NAME='periods' THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_NO_HARD_DELETE'; END IF;
  IF TG_OP='UPDATE' THEN
   IF NEW.month<>OLD.month THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_ID'; END IF;
   IF OLD.status='locked' AND NEW.status='open' AND btrim(NEW.reopen_reason)='' THEN RAISE EXCEPTION 'ACCT_REASON_REQUIRED'; END IF;
   NEW.version:=OLD.version+1; NEW.updated_at:=now();
  END IF;
  IF NEW.status='locked' AND EXISTS(SELECT 1 FROM accounting.journal_entries WHERE status='draft' AND entry_date>=NEW.month AND entry_date<(NEW.month+interval '1 month')::date) THEN RAISE EXCEPTION 'ACCT_DRAFTS_REMAIN'; END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF;
 RETURN NEW;
END $function$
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

CREATE OR REPLACE FUNCTION accounting.invoice_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE syncing boolean:=coalesce(current_setting('accounting.action',true),'')='invoice_source.sync'; counts boolean;
BEGIN
 IF TG_LEVEL='STATEMENT' THEN PERFORM accounting.write_lock(); RETURN NULL; END IF;
 -- The mirror and earned work are the source's word: only a sync writes them, and earned work is replaced whole each time.
 IF TG_TABLE_NAME IN ('invoices','earned_work') AND NOT syncing THEN RAISE EXCEPTION 'ACCT_SOURCE_ONLY'; END IF;
 IF TG_OP='DELETE' THEN
  IF TG_TABLE_NAME='earned_work' THEN RETURN OLD; END IF;
  RAISE EXCEPTION 'ACCT_NO_HARD_DELETE';
 END IF;
 IF TG_OP='UPDATE' THEN
  IF NEW.id<>OLD.id THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_IDENTITY'; END IF;
  -- Each branch names only its own table's columns: a record field is resolved when the expression runs.
  IF TG_TABLE_NAME='invoices' THEN
   IF (NEW.source_id,NEW.external_id) IS DISTINCT FROM (OLD.source_id,OLD.external_id) THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_IDENTITY'; END IF;
  ELSIF TG_TABLE_NAME='earned_work' THEN
   IF (NEW.source_id,NEW.kind,NEW.external_ref) IS DISTINCT FROM (OLD.source_id,OLD.kind,OLD.external_ref) THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_IDENTITY'; END IF;
  ELSIF TG_TABLE_NAME='invoice_payments' THEN
   -- A link is fixed once made: it can only end, and an ended link never comes back.
   IF (NEW.invoice_id,NEW.entry_id,NEW.amount_cents,NEW.matched_by,NEW.created_by,NEW.created_at) IS DISTINCT FROM (OLD.invoice_id,OLD.entry_id,OLD.amount_cents,OLD.matched_by,OLD.created_by,OLD.created_at) THEN RAISE EXCEPTION 'ACCT_LINK_IMMUTABLE'; END IF;
   IF OLD.removed_at IS NOT NULL AND (NEW.removed_at IS DISTINCT FROM OLD.removed_at OR NEW.removed_reason IS DISTINCT FROM OLD.removed_reason) THEN RAISE EXCEPTION 'ACCT_LINK_IMMUTABLE'; END IF;
  END IF;
 END IF;
 -- What the accrual view reads moved, so the books revision moves with it. Push bookkeeping and sync times do not count.
 -- The mirror and earned work move it once per pull, from the sync itself: an upsert's proposed rows reach this trigger even when nothing changes.
 IF TG_TABLE_NAME IN ('invoices','earned_work') THEN counts:=false;
 ELSIF TG_OP='INSERT' THEN counts:=true;
 ELSIF TG_TABLE_NAME='invoice_payments' THEN counts:=NEW.removed_at IS DISTINCT FROM OLD.removed_at;
 ELSE counts:=(NEW.account_map,NEW.party_map,NEW.status) IS DISTINCT FROM (OLD.account_map,OLD.party_map,OLD.status);
 END IF;
 IF counts THEN UPDATE accounting.settings SET financial_revision=financial_revision+1 WHERE id=1; END IF;
 IF TG_OP='UPDATE' AND TG_TABLE_NAME<>'earned_work' THEN NEW.version:=OLD.version+1; NEW.updated_at:=now(); END IF;
 RETURN NEW;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.invoice_payment_live(link uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 SELECT EXISTS(SELECT 1 FROM accounting.live_invoice_payments() p WHERE p.id=link)
$function$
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

CREATE OR REPLACE FUNCTION accounting.invoice_sync_server(command jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE s accounting.invoice_sources; run uuid:=coalesce((command->>'run_id')::uuid,gen_random_uuid()); x jsonb; link accounting.invoice_payments;
 seen text[]:='{}'; earned_keys text[]:='{}'; changed integer:=0; removed integer:=0; retired integer:=0; earned integer:=0; n integer; outcome text; linked jsonb;
BEGIN
 IF current_setting('role',true)<>'service_role' THEN RAISE EXCEPTION 'ACCT_WORKER_REQUIRED'; END IF;
 PERFORM accounting.write_lock();
 PERFORM set_config('accounting.operation_id',run::text,true);PERFORM set_config('accounting.actor_kind','worker',true);PERFORM set_config('accounting.action','invoice_source.sync',true);
 IF command->>'action'='due' THEN
  -- Due: an hour since the last pull, or links waiting to reach the source. Never a source another run holds.
  RETURN coalesce((SELECT jsonb_agg(d.id ORDER BY d.last_synced_at NULLS FIRST,d.id) FROM accounting.invoice_sources d
   WHERE d.status='active' AND (d.lease_until IS NULL OR d.lease_until<=now())
    AND (coalesce((command->>'force')::boolean,false) OR d.last_synced_at IS NULL OR d.last_synced_at<=now()-interval '50 minutes'
     OR EXISTS(SELECT 1 FROM accounting.invoice_payments p JOIN accounting.invoices i ON i.id=p.invoice_id
      WHERE i.source_id=d.id AND p.sync_state IN ('pending','removing') AND (p.next_attempt_at IS NULL OR p.next_attempt_at<=now())))),'[]');
 END IF;
 SELECT * INTO s FROM accounting.invoice_sources WHERE id=(command->>'id')::uuid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
 IF command->>'action'='lease' THEN
  IF s.status<>'active' OR (s.lease_until>now() AND s.lease_run_id IS DISTINCT FROM run) THEN RETURN jsonb_build_object('id',s.id,'acquired',false); END IF;
  UPDATE accounting.invoice_sources SET lease_run_id=run,lease_until=now()+interval '5 minutes' WHERE id=s.id;
 ELSIF s.lease_run_id IS DISTINCT FROM run OR s.lease_until<=now() THEN RAISE EXCEPTION 'ACCT_STALE_LEASE';
 END IF;
 IF command->>'action'='lease' THEN retired:=accounting.invoice_retire_dead(s.id); END IF;
 IF command->>'action'='lease' THEN
  RETURN jsonb_build_object('id',s.id,'acquired',true,'run_id',run,'base_url',s.base_url,'api_key_encrypted',s.api_key_encrypted,'key_version',s.key_version,
   'history_start',(SELECT p.earliest_history_date FROM public.business_profile p WHERE p.id=1),
   'today',(SELECT (now() AT TIME ZONE p.books_timezone)::date FROM public.business_profile p WHERE p.id=1),
   'retired',retired,'pushes',accounting.invoice_push_plan(s.id));
 ELSIF command->>'action'='fail' THEN
  UPDATE accounting.invoice_sources SET last_error=left(coalesce(nullif(command->>'error',''),'Invoice sync failed'),1000),
   status=CASE WHEN coalesce((command->>'auth_failed')::boolean,false) THEN 'auth_failed' ELSE status END,lease_run_id=NULL,lease_until=NULL WHERE id=s.id;
  RETURN jsonb_build_object('id',s.id,'status','error');
 ELSIF command->>'action'='release' THEN
  UPDATE accounting.invoice_sources SET lease_run_id=NULL,lease_until=NULL WHERE id=s.id;
  RETURN jsonb_build_object('id',s.id,'status','released');
 ELSIF command->>'action'='push' THEN
  IF jsonb_typeof(command->'results') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  n:=0;
  FOR x IN SELECT value FROM jsonb_array_elements(command->'results') LOOP
   SELECT p.* INTO link FROM accounting.invoice_payments p JOIN accounting.invoices i ON i.id=p.invoice_id
   WHERE p.id::text=x->>'link_id' AND i.source_id=s.id AND p.sync_state IN ('pending','removing');
   IF link.id IS NULL THEN CONTINUE; END IF;
   outcome:=x->>'outcome';
   IF outcome='recorded' THEN
    -- Unlinked while the request was in flight: the payment it just recorded has to go again.
    UPDATE accounting.invoice_payments SET external_payment_id=coalesce(nullif(x->>'external_payment_id',''),external_payment_id),attempts=attempts+1,next_attempt_at=NULL,last_error='',
     sync_state=CASE WHEN removed_at IS NULL THEN 'synced' WHEN coalesce(nullif(x->>'external_payment_id',''),external_payment_id) IS NULL THEN 'removed' ELSE 'removing' END
    WHERE id=link.id;
   ELSIF outcome='removed' AND link.removed_at IS NOT NULL THEN
    UPDATE accounting.invoice_payments SET sync_state='removed',attempts=attempts+1,next_attempt_at=NULL,last_error='' WHERE id=link.id;
   ELSIF outcome='retry' THEN
    -- Backs off from five minutes to a day; the eighth failure stops and waits for the owner.
    UPDATE accounting.invoice_payments SET attempts=attempts+1,last_error=left(coalesce(x->>'error',''),1000),
     sync_state=CASE WHEN attempts+1>=8 THEN 'failed' ELSE sync_state END,
     next_attempt_at=CASE WHEN attempts+1>=8 THEN NULL ELSE now()+least(interval '24 hours',interval '5 minutes'*power(2,attempts)) END
    WHERE id=link.id;
   ELSIF outcome='failed' THEN
    UPDATE accounting.invoice_payments SET sync_state='failed',attempts=attempts+1,next_attempt_at=NULL,last_error=left(coalesce(nullif(x->>'error',''),'The source refused the payment.'),1000) WHERE id=link.id;
   ELSE RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
   n:=n+1;
  END LOOP;
  UPDATE accounting.invoice_sources SET lease_until=now()+interval '5 minutes' WHERE id=s.id;
  RETURN jsonb_build_object('id',s.id,'updated',n,'pushes',accounting.invoice_push_plan(s.id));
 ELSIF command->>'action'='complete' THEN
  IF jsonb_typeof(command->'invoices') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(command->'invoices') LOOP
   -- The source's word, checked before it is kept: known statuses and line types, whole cents, and lines that add up to the total
   -- (a negative line is the source's own correction, such as a discount).
   IF jsonb_typeof(x) IS DISTINCT FROM 'object' OR length(coalesce(x->>'external_id','')) NOT BETWEEN 1 AND 200 OR length(coalesce(x->>'project_ref','')) NOT BETWEEN 1 AND 200
    OR coalesce(x->>'status','') NOT IN ('draft','issued','paid','void') OR coalesce(x->>'total_cents','') !~ '^[0-9]{1,15}$' OR coalesce(x->>'issue_date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
    OR jsonb_typeof(x->'lines') IS DISTINCT FROM 'array' OR jsonb_typeof(x->'payments') IS DISTINCT FROM 'array'
    OR EXISTS(SELECT 1 FROM jsonb_array_elements(x->'lines') l WHERE jsonb_typeof(l) IS DISTINCT FROM 'object' OR coalesce(l->>'type','') NOT IN ('hourly','fixed','recurring','reimbursement','tax')
     OR coalesce(l->>'amount_cents','') !~ '^-?[0-9]{1,15}$' OR ((l->>'service_from') IS NULL)<>((l->>'service_to') IS NULL)
     OR coalesce(l->>'service_from','2000-01-01') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(l->>'service_to','2000-01-01') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')
    OR EXISTS(SELECT 1 FROM jsonb_array_elements(x->'payments') pay WHERE jsonb_typeof(pay) IS DISTINCT FROM 'object' OR coalesce(pay->>'amount_cents','') !~ '^[0-9]{1,15}$'
     OR coalesce(pay->>'paid_date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')
   THEN RAISE EXCEPTION 'ACCT_SOURCE_INVALID: %',left(coalesce(x->>'external_id','?'),80); END IF;
   IF (SELECT coalesce(sum((l->>'amount_cents')::bigint),0) FROM jsonb_array_elements(x->'lines') l)<>(x->>'total_cents')::bigint
    OR EXISTS(SELECT 1 FROM jsonb_array_elements(x->'lines') l WHERE (l->>'service_to')::date<(l->>'service_from')::date) THEN RAISE EXCEPTION 'ACCT_SOURCE_INVALID: %',left(x->>'external_id',80); END IF;
   INSERT INTO accounting.invoices(source_id,external_id,number,project_ref,project_name,customer_name,issue_date,due_date,status,total_cents,lines,payments,source_updated_at,synced_at)
   VALUES(s.id,x->>'external_id',left(coalesce(x->>'number',''),100),x->>'project_ref',left(coalesce(x->>'project_name',''),200),left(coalesce(x->>'customer_name',''),200),
    (x->>'issue_date')::date,(x->>'due_date')::date,x->>'status',(x->>'total_cents')::bigint,x->'lines',x->'payments',(x->>'source_updated_at')::timestamptz,now())
   ON CONFLICT (source_id,external_id) DO UPDATE SET number=excluded.number,project_ref=excluded.project_ref,project_name=excluded.project_name,customer_name=excluded.customer_name,
    issue_date=excluded.issue_date,due_date=excluded.due_date,status=excluded.status,total_cents=excluded.total_cents,lines=excluded.lines,payments=excluded.payments,
    source_updated_at=excluded.source_updated_at,synced_at=excluded.synced_at,removed_at=NULL
   -- Unchanged invoices stay untouched, so a quiet hour never moves the books revision.
   WHERE (accounting.invoices.number,accounting.invoices.project_ref,accounting.invoices.project_name,accounting.invoices.customer_name,accounting.invoices.issue_date,accounting.invoices.due_date,
     accounting.invoices.status,accounting.invoices.total_cents,accounting.invoices.lines,accounting.invoices.payments,accounting.invoices.removed_at)
    IS DISTINCT FROM (excluded.number,excluded.project_ref,excluded.project_name,excluded.customer_name,excluded.issue_date,excluded.due_date,
     excluded.status,excluded.total_cents,excluded.lines,excluded.payments,NULL::timestamptz);
   GET DIAGNOSTICS n=ROW_COUNT; changed:=changed+n;
   seen:=seen||(x->>'external_id');
  END LOOP;
  -- Only a complete listing can say an invoice is gone; it is marked, never deleted, and comes back if it reappears.
  IF coalesce((command->>'complete')::boolean,false) THEN
   UPDATE accounting.invoices SET removed_at=now(),synced_at=now() WHERE source_id=s.id AND removed_at IS NULL AND NOT (external_id=ANY(seen));
   GET DIAGNOSTICS removed=ROW_COUNT;
  END IF;
  IF jsonb_typeof(command->'earned')='array' THEN
   FOR x IN SELECT value FROM jsonb_array_elements(command->'earned') LOOP
    IF jsonb_typeof(x) IS DISTINCT FROM 'object' OR coalesce(x->>'kind','') NOT IN ('time','scheduled') OR length(coalesce(x->>'external_ref','')) NOT BETWEEN 1 AND 200
     OR length(coalesce(x->>'project_ref','')) NOT BETWEEN 1 AND 200 OR coalesce(x->>'amount_cents','') !~ '^[1-9][0-9]{0,15}$'
     OR coalesce(x->>'earned_from','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(x->>'earned_to','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
    THEN RAISE EXCEPTION 'ACCT_SOURCE_INVALID: %',left(coalesce(x->>'external_ref','?'),80); END IF;
    IF (x->>'earned_to')::date<(x->>'earned_from')::date THEN RAISE EXCEPTION 'ACCT_SOURCE_INVALID: %',left(x->>'external_ref',80); END IF;
    INSERT INTO accounting.earned_work(source_id,kind,external_ref,project_ref,earned_from,earned_to,amount_cents,synced_at)
    VALUES(s.id,x->>'kind',x->>'external_ref',x->>'project_ref',(x->>'earned_from')::date,(x->>'earned_to')::date,(x->>'amount_cents')::bigint,now())
    ON CONFLICT (source_id,kind,external_ref) DO UPDATE SET project_ref=excluded.project_ref,earned_from=excluded.earned_from,earned_to=excluded.earned_to,amount_cents=excluded.amount_cents,synced_at=excluded.synced_at
    WHERE (accounting.earned_work.project_ref,accounting.earned_work.earned_from,accounting.earned_work.earned_to,accounting.earned_work.amount_cents)
     IS DISTINCT FROM (excluded.project_ref,excluded.earned_from,excluded.earned_to,excluded.amount_cents);
    GET DIAGNOSTICS n=ROW_COUNT; earned:=earned+n;
    earned_keys:=earned_keys||(x->>'kind'||':'||(x->>'external_ref'));
   END LOOP;
   -- Earned work is the source's current list in full: anything it no longer reports goes.
   DELETE FROM accounting.earned_work w WHERE w.source_id=s.id AND NOT ((w.kind||':'||w.external_ref)=ANY(earned_keys));
   GET DIAGNOSTICS n=ROW_COUNT; earned:=earned+n;
  END IF;
  -- One revision step for everything the pull changed; an upsert's untouched rows never count.
  IF changed+removed+earned>0 THEN UPDATE accounting.settings SET financial_revision=financial_revision+1 WHERE id=1; END IF;
  retired:=accounting.invoice_retire_dead(s.id);
  -- New money links on its own; deposits from before the source was connected wait for the owner's batch review.
  linked:=accounting.invoice_command(jsonb_build_object('type','invoice.auto_link','id',gen_random_uuid(),'from',greatest(
   (SELECT st.accrual_start FROM accounting.settings st WHERE st.id=1),(SELECT (s.created_at AT TIME ZONE p.books_timezone)::date FROM public.business_profile p WHERE p.id=1))));
  UPDATE accounting.invoice_sources SET last_synced_at=now(),last_error='',lease_until=now()+interval '5 minutes' WHERE id=s.id;
  RETURN jsonb_build_object('id',s.id,'changed',changed,'removed',removed,'retired',retired,'linked',coalesce((linked->>'count')::integer,0),'pushes',accounting.invoice_push_plan(s.id));
 END IF;
 RAISE EXCEPTION 'ACCT_INVALID_COMMAND';
END $function$
;

CREATE OR REPLACE FUNCTION accounting.ledger(account uuid, from_date date, to_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM accounting.require_reader();RETURN accounting.report_lines('general_ledger',jsonb_build_object('from',from_date,'to',to_date),account);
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

CREATE OR REPLACE FUNCTION accounting.lines_key(lines jsonb)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- The same accounts and amounts give the same key, whatever the order or the line ids.
 SELECT string_agg(k,',' ORDER BY k) FROM (SELECT lower(l->>'account_id')||':'||CASE WHEN (l->>'amount_cents') ~ '^-?[0-9]+$' THEN ((l->>'amount_cents')::numeric)::text ELSE coalesce(l->>'amount_cents','') END k
  FROM jsonb_array_elements(CASE WHEN jsonb_typeof(lines)='array' THEN lines ELSE '[]'::jsonb END) l) x
$function$
;

CREATE OR REPLACE FUNCTION accounting.live_invoice_payments()
 RETURNS TABLE(id uuid, invoice_id uuid, entry_id uuid, amount_cents bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- A link counts while it is not removed, its deposit is neither discarded nor reversed, and its invoice is neither voided nor gone from the source.
 SELECT p.id,p.invoice_id,p.entry_id,p.amount_cents
 FROM accounting.invoice_payments p
 JOIN accounting.journal_entries e ON e.id=p.entry_id
 JOIN accounting.invoices i ON i.id=p.invoice_id
 WHERE p.removed_at IS NULL AND e.status<>'discarded' AND i.removed_at IS NULL AND i.status<>'void'
  AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=e.id)
$function$
;

CREATE OR REPLACE FUNCTION accounting.match_review()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE key uuid; total numeric; zero_evidence boolean; observation accounting.bank_transactions;
BEGIN
 IF TG_OP='DELETE' THEN key:=OLD.bank_transaction_id; ELSE key:=NEW.bank_transaction_id; END IF;
 SELECT * INTO observation FROM accounting.bank_transactions WHERE id=key;
 SELECT coalesce(sum(amount_cents),0),coalesce(bool_or(amount_cents=0),false) INTO total,zero_evidence FROM accounting.bank_matches WHERE bank_transaction_id=key;
 UPDATE accounting.bank_transactions SET review=CASE WHEN total=abs(observation.amount_cents::numeric) OR zero_evidence THEN 'matched' ELSE 'unmatched' END WHERE id=key;
 RETURN NULL;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.open_invoices()
 RETURNS TABLE(invoice_id uuid, source_id uuid, party_id uuid, number text, project_name text, issue_date date, outstanding_cents bigint, auto_link boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Issued invoices the books still see money owed on: the total less every link that counts. The client is the contact the source project maps to.
 SELECT i.id,i.source_id,
  CASE WHEN s.party_map->>i.project_ref ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN (s.party_map->>i.project_ref)::uuid END,
  i.number,i.project_name,i.issue_date,i.total_cents-coalesce(l.linked,0),s.auto_link AND s.status='active'
 FROM accounting.invoices i
 JOIN accounting.invoice_sources s ON s.id=i.source_id
 LEFT JOIN (SELECT p.invoice_id,sum(p.amount_cents)::bigint linked FROM accounting.live_invoice_payments() p GROUP BY p.invoice_id) l ON l.invoice_id=i.id
 WHERE i.removed_at IS NULL AND i.status IN ('issued','paid') AND s.status<>'disconnected' AND i.total_cents-coalesce(l.linked,0)>0
$function$
;

CREATE OR REPLACE FUNCTION accounting.payroll_import_mode(run accounting.payroll_runs)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $fn$
 SELECT CASE WHEN meta IS NULL THEN NULL
 WHEN meta->>'journal_mode' IN ('created','linked') THEN meta->>'journal_mode'
 WHEN EXISTS(SELECT 1 FROM accounting.journal_entries e WHERE e.id=run.entry_id AND e.created_at=run.created_at AND e.memo='Payroll for '||run.pay_date::text AND e.kind='payroll') THEN 'created' ELSE 'linked' END
 FROM (SELECT coalesce(run.ytd->'patriot_import',run.ytd->'gusto_import') meta) imported
$fn$;

CREATE OR REPLACE FUNCTION accounting.lifecycle_command(c jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE e accounting.journal_entries; re accounting.journal_entries; run accounting.payroll_runs; sibling accounting.payroll_runs;
 result jsonb; item jsonb; new_id uuid; v integer; restore_date date:=(coalesce(c->>'entry_date',c->>'effective_date'))::date; mode text; meta_key text; own_version integer; undone jsonb:='[]';
BEGIN
 PERFORM accounting.require_owner();PERFORM accounting.write_lock();
 IF btrim(coalesce(c->>'reason',''))='' OR restore_date IS NULL THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND';END IF;
 PERFORM accounting.require_open(restore_date);
 IF c->>'type'='payroll.import.undo' THEN
  SELECT * INTO run FROM accounting.payroll_runs WHERE id=(c->>'id')::uuid;
  IF run.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  IF run.version IS DISTINCT FROM (c->>'expected_version')::integer THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  meta_key:=CASE WHEN run.ytd?'patriot_import' THEN 'patriot_import' WHEN run.ytd?'gusto_import' THEN 'gusto_import' END;
  IF run.status<>'posted' OR meta_key IS NULL THEN RAISE EXCEPTION 'ACCT_IMPORT_UNDO_UNAVAILABLE';END IF;
  mode:=accounting.payroll_import_mode(run);
  SELECT * INTO e FROM accounting.journal_entries WHERE id=run.entry_id;
  IF mode='created' THEN
   IF EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id WHERE l.entry_id=e.id)
   OR EXISTS(SELECT 1 FROM accounting.reconciliation_items i JOIN accounting.journal_lines l ON l.id=i.journal_line_id WHERE l.entry_id=e.id) THEN RAISE EXCEPTION 'ACCT_IMPORT_UNDO_LINKED';END IF;
   PERFORM set_config('accounting.action','payroll.void',true);
   result:=accounting.ledger_command(jsonb_build_object('type','entry.reverse','id',e.id,'expected_version',e.version,'entry_date',restore_date,'reason',c->>'reason'));
  ELSE PERFORM accounting.require_open(run.pay_date);
  END IF;
  PERFORM set_config('accounting.action','payroll.import.undo',true);
  -- Runs linked together to one entry are unlinked together; the entry itself stays as it is.
  FOR sibling IN SELECT * FROM accounting.payroll_runs p WHERE p.id=run.id
   OR (mode='linked' AND run.entry_shared AND p.entry_shared AND p.entry_id=run.entry_id AND p.status='posted') ORDER BY p.pay_date,p.id LOOP
   IF mode='linked' THEN PERFORM accounting.require_open(sibling.pay_date);END IF;
   UPDATE accounting.payroll_runs SET status='void',entry_id=CASE WHEN mode='created' THEN sibling.entry_id ELSE NULL END,
    provider_run_id='Undone '||CASE sibling.provider WHEN 'gusto' THEN 'Gusto' ELSE 'Patriot' END||' '||id::text,
    ytd=jsonb_set(ytd,ARRAY[meta_key],(ytd->meta_key)||jsonb_build_object('undone',true,'journal_mode',mode,'original_entry_id',sibling.entry_id,'original_provider_run_id',sibling.provider_run_id,'undone_on',restore_date,'reversal_entry_id',result->'id'))
    WHERE id=sibling.id RETURNING version INTO v;
   IF sibling.id=run.id THEN own_version:=v;END IF;
   undone:=undone||to_jsonb(sibling.id);
  END LOOP;
  RETURN jsonb_build_object('id',run.id,'version',own_version,'journal_mode',mode,'run_ids',undone);
 ELSIF c->>'type'='entry.restore' THEN
  SELECT * INTO e FROM accounting.journal_entries WHERE id=(c->>'id')::uuid;
  IF e.id IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  IF e.version IS DISTINCT FROM (c->>'expected_version')::integer THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  SELECT * INTO re FROM accounting.journal_entries WHERE reverses_entry_id=e.id;
  IF re.id IS NULL OR e.reverses_entry_id IS NOT NULL OR EXISTS(SELECT 1 FROM accounting.journal_entries WHERE restores_entry_id=e.id OR replaces_entry_id=e.id) THEN RAISE EXCEPTION 'ACCT_RESTORE_UNAVAILABLE';END IF;
  IF restore_date<re.entry_date THEN RAISE EXCEPTION 'ACCT_RESTORE_DATE';END IF;
  IF e.register_id IS NOT NULL OR e.transfer_group_id IS NOT NULL OR EXISTS(SELECT 1 FROM accounting.payroll_runs WHERE entry_id=e.id OR (coalesce(ytd->'patriot_import',ytd->'gusto_import')->>'original_entry_id'=e.id::text AND coalesce(ytd->'patriot_import',ytd->'gusto_import')->>'journal_mode'='created')) THEN RAISE EXCEPTION 'ACCT_RESTORE_WORKFLOW';END IF;
  -- The restored lines are the original's, so is whoever or whatever chose them.
  INSERT INTO accounting.journal_entries(entry_date,memo,origin,kind,payee_id,reason,restores_entry_id,created_by,category_source,category_actor,applied_rule_id)
   VALUES(restore_date,e.memo,'internal',e.kind,e.payee_id,c->>'reason',e.id,auth.uid(),e.category_source,e.category_actor,CASE WHEN e.category_source='rule' THEN e.applied_rule_id END) RETURNING id,version INTO new_id,v;
  INSERT INTO accounting.journal_lines(entry_id,account_id,amount_cents,memo,sort_order,cash_class)
   SELECT new_id,account_id,amount_cents,memo,sort_order,cash_class FROM accounting.journal_lines WHERE entry_id=e.id;
  result:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',new_id,'expected_version',v));
  FOR item IN SELECT value FROM jsonb_array_elements(re.bank_restore_matches) LOOP
   UPDATE accounting.bank_transactions SET review='unmatched',excluded_reason='' WHERE id=(item->>'bank_transaction_id')::uuid AND review='excluded' AND excluded_reason='Transaction reversed: '||e.id::text;
   INSERT INTO accounting.bank_matches(bank_transaction_id,journal_line_id,amount_cents,created_by)
    SELECT (item->>'bank_transaction_id')::uuid,id,(item->>'amount_cents')::bigint,auth.uid() FROM accounting.journal_lines WHERE entry_id=new_id AND sort_order=(item->>'sort_order')::integer;
  END LOOP;
  INSERT INTO accounting.document_links(document_id,entry_id,created_by) SELECT document_id,new_id,auth.uid() FROM accounting.document_links WHERE entry_id=e.id ON CONFLICT DO NOTHING;
  RETURN result;
 ELSE RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND';END IF;
END $fn$;
REVOKE ALL ON FUNCTION accounting.invoice_candidates(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_candidates(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_command(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_command(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_payment_live(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_payment_live(uuid) TO "postgres";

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

REVOKE ALL ON FUNCTION accounting.lifecycle_command(jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION accounting.live_invoice_payments() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.live_invoice_payments() TO "postgres";

REVOKE ALL ON FUNCTION accounting.open_invoices() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.open_invoices() TO "postgres";

REVOKE ALL ON FUNCTION accounting.payroll_import_mode(accounting.payroll_runs) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION accounting.patriot_import(request jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
<<patriot_import>>
DECLARE actor uuid:=accounting.require_owner(); committing boolean:=request->>'mode'='commit';
 item jsonb; body jsonb; part jsonb; lines jsonb; signature jsonb; candidates jsonb; result jsonb:='[]';
 prior accounting.payroll_runs; saved jsonb; posted jsonb; defaults jsonb; state text; message text;
 run_id uuid; entry_id uuid; pay_date date; employer bigint; identity text; choice text; candidate jsonb; existing accounting.journal_entries; correction boolean;
BEGIN
 -- Entries this import writes or corrects record it as their category source.
 IF committing THEN PERFORM accounting.write_lock(); PERFORM set_config('accounting.category_source','patriot_import',true); END IF;
 SELECT ytd->'patriot_import' INTO defaults FROM accounting.payroll_runs
 WHERE ytd?'patriot_import' ORDER BY updated_at DESC,id DESC LIMIT 1;
 IF request->>'mode'='defaults' THEN RETURN coalesce(defaults,'{}'); END IF;
 IF request->>'mode' NOT IN ('preview','commit') OR jsonb_typeof(request->'items') IS DISTINCT FROM 'array'
 OR jsonb_array_length(request->'items') NOT BETWEEN 1 AND 500 OR octet_length(request::text)>2000000
 OR coalesce(request->>'company_id','')='' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 IF committing AND NOT EXISTS(SELECT 1 FROM accounting.documents d JOIN storage.objects o
 ON o.name=d.storage_path AND o.bucket_id='accounting-private' WHERE d.id=(request->>'document_id')::uuid
 AND d.status<>'archived' AND d.sha256=request->>'content_hash') THEN RAISE EXCEPTION 'ACCT_DOCUMENT_UNAVAILABLE'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(request->'items') GROUP BY value->>'key' HAVING count(*)>1) THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 FOR item IN SELECT value FROM jsonb_array_elements(request->'items') LOOP
  body:=item->'body'; identity:=item->>'key'; pay_date:=(body->>'pay_date')::date; entry_id:=NULL; run_id:=NULL;
  state:='new'; message:='Ready to create'; candidates:='[]'; choice:=item->>'choice';
  IF coalesce(identity,'')!~'^Patriot [0-9-]{10} [a-f0-9]{64}$' OR coalesce(item->>'fingerprint','')!~'^[a-f0-9]{64}$'
  OR jsonb_typeof(body->'components') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(body->'components') p WHERE
   p->>'kind' NOT IN ('officer_wages','other_wages','net_pay','employee_tax','employer_tax') OR
   coalesce(p->>'amount_cents','')!~'^[0-9]{1,18}$' OR (p->>'amount_cents')::bigint<=0)
  THEN RAISE EXCEPTION 'ACCT_PAYROLL_TOTALS'; END IF;
  SELECT coalesce(sum((value->>'amount_cents')::bigint),0) INTO employer FROM jsonb_array_elements(body->'components') WHERE value->>'kind'='employer_tax';
  SELECT jsonb_agg(jsonb_build_object('account_id',account,'amount_cents',amount::text) ORDER BY account),
         jsonb_agg(jsonb_build_array(account,amount::text) ORDER BY account) INTO lines,signature FROM (
   SELECT account,sum(amount)::bigint amount FROM (
    SELECT (p->>'account_id')::uuid account, (p->>'amount_cents')::bigint * CASE WHEN p->>'kind' IN ('net_pay','employee_tax') THEN -1 ELSE 1 END amount FROM jsonb_array_elements(body->'components') p
    UNION ALL SELECT (p->>'offset_account_id')::uuid,-(p->>'amount_cents')::bigint FROM jsonb_array_elements(body->'components') p WHERE p->>'kind'='employer_tax'
   ) raw GROUP BY account HAVING sum(amount)<>0) grouped;
  IF jsonb_array_length(lines)<2 OR (SELECT sum((value->>'amount_cents')::numeric) FROM jsonb_array_elements(lines))<>0 THEN RAISE EXCEPTION 'ACCT_UNBALANCED'; END IF;
  SELECT * INTO prior FROM accounting.payroll_runs WHERE provider_run_id=identity;
  IF FOUND THEN
   run_id:=prior.id; entry_id:=prior.entry_id;
   IF prior.status='posted' AND prior.ytd->'patriot_import'->>'fingerprint'=item->>'fingerprint'
   AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=prior.entry_id) THEN state:='duplicate';message:='Already imported';
   ELSE state:='conflict';message:='This payroll was changed, voided, or is unfinished. Review the existing record.'; END IF;
  ELSIF EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.period_start=(body->>'period_from')::date AND p.period_end=(body->>'period_to')::date AND NOT coalesce((p.ytd->'patriot_import'->>'undone')::boolean,false)) THEN
   state:='conflict';message:='A payroll already covers this period. Check its pay date and employee scope before importing.';
  ELSE
   SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.id,'memo',e.memo) ORDER BY e.id),'[]') INTO candidates
   FROM accounting.journal_entries e WHERE e.entry_date=pay_date AND e.status='posted'
   AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=e.id)
   AND NOT EXISTS(SELECT 1 FROM accounting.payroll_runs WHERE accounting.payroll_runs.entry_id=e.id)
   AND signature=(SELECT jsonb_agg(jsonb_build_array(account_id,amount::text) ORDER BY account_id)
    FROM (SELECT account_id,sum(amount_cents)::bigint amount FROM accounting.journal_lines WHERE accounting.journal_lines.entry_id=e.id GROUP BY account_id HAVING sum(amount_cents)<>0) g);
   IF jsonb_array_length(candidates)>0 THEN state:='match';message:='Matching journal found. Link it to avoid recording payroll twice.';
   ELSE
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.id,'memo',e.memo,'entry_date',e.entry_date,'version',e.version,'lines',accounting.entry_detail(e.id)->'lines',
     'amounts_match',e.status='posted' AND signature=(SELECT jsonb_agg(jsonb_build_array(account_id,amount::text) ORDER BY account_id) FROM (SELECT account_id,sum(amount_cents)::bigint amount FROM accounting.journal_lines WHERE accounting.journal_lines.entry_id=e.id GROUP BY account_id HAVING sum(amount_cents)<>0) g),
     'can_correct_date',e.register_id IS NULL AND e.transfer_group_id IS NULL
       AND NOT EXISTS(SELECT 1 FROM accounting.periods WHERE status='locked' AND month>=date_trunc('month',least(e.entry_date,pay_date))::date)
       AND NOT EXISTS(SELECT 1 FROM accounting.journal_lines l WHERE l.entry_id=e.id AND (EXISTS(SELECT 1 FROM accounting.bank_matches m WHERE m.journal_line_id=l.id) OR EXISTS(SELECT 1 FROM accounting.reconciliation_items ri WHERE ri.journal_line_id=l.id))))),'[]') INTO candidates FROM accounting.journal_entries e WHERE abs(e.entry_date-pay_date)<=7 AND e.status<>'discarded'
    AND (e.kind='payroll' OR e.memo ILIKE '%payroll%') AND e.reverses_entry_id IS NULL
    AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=e.id)
    AND NOT EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.entry_id=e.id)
    AND EXISTS(SELECT 1 FROM accounting.journal_lines l WHERE l.entry_id=e.id AND l.amount_cents=(body->>'declared_gross_cents')::bigint);
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(candidates) c WHERE (c->>'amounts_match')::boolean) THEN
     state:='date_match';message:='All amounts match. Choose whether to keep the journal date or match Patriot.';
    ELSIF jsonb_array_length(candidates)>0 THEN state:='conflict';message:='A similar journal exists. Compare its date and amounts before importing.'; END IF;
   END IF;
  END IF;
  IF state<>'duplicate' THEN
   BEGIN PERFORM accounting.require_open(pay_date);
   EXCEPTION WHEN OTHERS THEN state:='conflict';message:='This accounting period is locked or unavailable.'; END;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(lines) l LEFT JOIN accounting.accounts a ON a.id=(l->>'account_id')::uuid
     WHERE a.id IS NULL OR a.is_archived OR a.type<>CASE WHEN (l->>'amount_cents')::bigint>0 THEN 'expense' ELSE 'liability' END)
   THEN state:='conflict';message:='Choose active expense and liability accounts in Payroll accounts.'; END IF;
  END IF;
  IF defaults->>'company_id' IS NOT NULL AND defaults->>'company_id'<>request->>'company_id' THEN
   state:='conflict';message:='This report belongs to a different Patriot company.'; END IF;
  IF committing AND choice IS NOT NULL AND state<>'duplicate' THEN
   candidate:=NULL; correction:=false;
   IF state='date_match' AND split_part(choice,':',1) IN ('link-date','correct-date') THEN
    SELECT c INTO candidate FROM jsonb_array_elements(candidates) c WHERE c->>'id'=split_part(choice,':',2)
     AND (c->>'amounts_match')::boolean AND c->>'version'=split_part(choice,':',3) AND c->>'entry_date'=split_part(choice,':',4);
    correction:=split_part(choice,':',1)='correct-date';
    IF correction AND NOT coalesce((candidate->>'can_correct_date')::boolean,false) THEN RAISE EXCEPTION 'ACCT_PATRIOT_CHANGED'; END IF;
   END IF;
   IF NOT ((state='new' AND choice='new') OR (state='match' AND EXISTS(SELECT 1 FROM jsonb_array_elements(candidates) c WHERE c->>'id'=choice)) OR (state='date_match' AND candidate IS NOT NULL))
   THEN RAISE EXCEPTION 'ACCT_PATRIOT_CHANGED'; END IF;
   saved:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
    'type','payroll.save','id',gen_random_uuid(),'expected_version',0,'provider_run_id',identity,'body',body,
    'document_id',request->'document_id','reason','Imported Patriot Payroll Details')));
   run_id:=(saved->>'id')::uuid;
   PERFORM accounting.payroll_plan(jsonb_build_object('id',run_id,'template','accrual','verified',true));
   IF choice='new' THEN
    posted:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
     'type','draft.save','id',gen_random_uuid(),'expected_version',0,'entry_date',pay_date,
     'memo','Payroll for '||pay_date::text,'kind','payroll','lines',lines)));
    posted:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
     'type','entry.post','id',posted->'id','expected_version',posted->'version')));
    entry_id:=(posted->>'id')::uuid;
   ELSIF correction THEN
    SELECT * INTO existing FROM accounting.journal_entries WHERE id=(candidate->>'id')::uuid;
    PERFORM accounting.require_open(existing.entry_date);
    posted:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
      'type','entry.correct','id',existing.id,'expected_version',existing.version,
      'reversal_date',existing.entry_date,'entry_date',pay_date,'memo',existing.memo,
      'lines',accounting.entry_detail(existing.id)->'lines','reason','Correct journal date to match Patriot payday')));
    entry_id:=(posted->>'id')::uuid;
    IF existing.review_pending THEN
     PERFORM accounting.ledger_command(jsonb_build_object('type','entry.review','id',entry_id,'expected_version',posted->'version','reviewed',false));
    END IF;
    INSERT INTO accounting.document_links(document_id,entry_id,created_by)
     SELECT document_id,patriot_import.entry_id,actor FROM accounting.document_links WHERE accounting.document_links.entry_id=existing.id ON CONFLICT DO NOTHING;
   ELSE entry_id:=coalesce(candidate->>'id',choice)::uuid; END IF;
   PERFORM set_config('accounting.action','payroll.import',true);
   PERFORM set_config('accounting.reason','Imported Patriot Payroll Details',true);
   UPDATE accounting.payroll_runs SET status='posted',entry_id=patriot_import.entry_id,
    ytd=ytd||jsonb_build_object('patriot_import',jsonb_build_object('company_id',request->'company_id',
     'company_name',request->'company_name','mapping',request->'mapping','fingerprint',item->'fingerprint','journal_mode',CASE WHEN choice='new' THEN 'created' ELSE 'linked' END,'date_resolution',CASE WHEN correction THEN 'corrected' WHEN state='date_match' THEN 'kept_existing' ELSE NULL END,'previous_entry_id',CASE WHEN correction THEN candidate->>'id' ELSE NULL END))
   WHERE id=run_id;
   INSERT INTO accounting.document_links(document_id,payroll_run_id,created_by) VALUES((request->>'document_id')::uuid,run_id,actor) ON CONFLICT DO NOTHING;
  END IF;
  result:=result||jsonb_build_array(jsonb_build_object('key',identity,'pay_date',pay_date,'period_from',body->'period_from',
   'period_to',body->'period_to','gross',body->'declared_gross_cents','net',body->'declared_net_cents','employer_tax',employer::text,
   'employee_count',jsonb_array_length(body->'employees'),'state',state,'message',message,'candidates',candidates,'run_id',run_id,'entry_id',entry_id));
 END LOOP;
 PERFORM set_config('accounting.category_source','',true);
 RETURN result;
END $fn$;
REVOKE ALL ON FUNCTION accounting.patriot_import(jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION accounting.patriot_import(jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION accounting.payroll_import_totals(lines jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SECURITY DEFINER SET search_path='' AS $fn$
 SELECT coalesce(jsonb_object_agg(account,amount),'{}'::jsonb) FROM (
  SELECT value->>'account_id' account,sum((value->>'amount_cents')::bigint) amount FROM jsonb_array_elements(coalesce(lines,'[]'::jsonb))
  GROUP BY value->>'account_id' HAVING sum((value->>'amount_cents')::bigint)<>0) per_account
$fn$;
REVOKE ALL ON FUNCTION accounting.payroll_import_totals(jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION accounting.gusto_difference(books jsonb, provider jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SECURITY DEFINER SET search_path='' AS $fn$
 SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',k,'books_cents',b::text,'gusto_cents',p::text,'difference_cents',(b-p)::text) ORDER BY k),'[]'::jsonb)
 FROM (SELECT k,coalesce((books->>k)::bigint,0) b,coalesce((provider->>k)::bigint,0) p FROM (SELECT jsonb_object_keys(books) k UNION SELECT jsonb_object_keys(provider)) account_keys) amounts WHERE b<>p
$fn$;
REVOKE ALL ON FUNCTION accounting.gusto_difference(jsonb, jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION accounting.gusto_import(request jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
<<gusto_import>>
DECLARE actor uuid:=accounting.require_owner(); committing boolean:=request->>'mode'='commit'; mapping jsonb:=request->'mapping';
 item jsonb; body jsonb; lines jsonb; runs jsonb:='[]'; r jsonb; plan jsonb:='{}'; outcome jsonb:='{}'; pool jsonb; claimed jsonb:='{}'; candidate jsonb; result jsonb:='[]';
 prior accounting.payroll_runs; existing accounting.journal_entries; defaults jsonb; st text; msg text; identity text; day date; employer bigint; employee bigint;
 run_month text; members jsonb; n integer; window_runs jsonb; window_keys jsonb; total jsonb; first_date date; last_date date; pairs jsonb:='[]'; pair jsonb; k text;
 unit jsonb; choice text; link_entry uuid; new_run uuid; saved jsonb; posted jsonb; done jsonb:='{}'; resolution text; group_key text; fee_rows jsonb; pick jsonb;
BEGIN
 -- Entries this import writes or corrects record it as their category source.
 IF committing THEN PERFORM accounting.write_lock(); PERFORM set_config('accounting.category_source','gusto_import',true); END IF;
 SELECT ytd->'gusto_import' INTO defaults FROM accounting.payroll_runs
 WHERE ytd?'gusto_import' ORDER BY updated_at DESC,id DESC LIMIT 1;
 -- A first Gusto import starts from the payroll accounts the Patriot importer last used.
 IF request->>'mode'='defaults' THEN RETURN coalesce(defaults,(SELECT jsonb_build_object('mapping',ytd->'patriot_import'->'mapping') FROM accounting.payroll_runs
  WHERE ytd?'patriot_import' ORDER BY updated_at DESC,id DESC LIMIT 1),'{}')
  ||jsonb_build_object('fee_account',(SELECT id FROM accounting.accounts WHERE system_purpose='payroll_fees' AND NOT is_archived),
   'first_year',(SELECT extract(year FROM earliest_history_date+1)::integer FROM public.business_profile WHERE id=1)); END IF;
 IF request->>'mode' NOT IN ('preview','commit') OR jsonb_typeof(request->'items') IS DISTINCT FROM 'array'
 OR jsonb_array_length(request->'items') NOT BETWEEN 0 AND 500 OR octet_length(request::text)>3000000
 OR jsonb_typeof(mapping) IS DISTINCT FROM 'object' OR coalesce(mapping->>'wages','')!~'^[0-9a-f-]{36}$' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 IF committing AND NOT EXISTS(SELECT 1 FROM accounting.documents d JOIN storage.objects o
 ON o.name=d.storage_path AND o.bucket_id='accounting-private' WHERE d.id=(request->>'document_id')::uuid
 AND d.status<>'archived' AND d.sha256=request->>'content_hash') THEN RAISE EXCEPTION 'ACCT_DOCUMENT_UNAVAILABLE'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(request->'items') GROUP BY value->>'key' HAVING count(*)>1) THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 IF request?'fees' AND (jsonb_typeof(request->'fees') IS DISTINCT FROM 'object' OR jsonb_typeof(coalesce(request->'fees'->'selected','[]'::jsonb)) IS DISTINCT FROM 'array'
  OR jsonb_array_length(coalesce(request->'fees'->'selected','[]'::jsonb))>500
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(request->'fees'->'selected','[]'::jsonb)) s WHERE coalesce(s->>'id','')!~'^[0-9a-f-]{36}$' OR coalesce(s->>'version','')!~'^[1-9][0-9]{0,9}$'))
 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;

 -- 1. Each run's account totals, and whether it was imported before.
 FOR item IN SELECT value FROM jsonb_array_elements(request->'items') ORDER BY value->'body'->>'pay_date',value->>'key' LOOP
  body:=item->'body'; identity:=item->>'key'; st:=NULL; msg:=NULL; day:=(body->>'pay_date')::date;
  IF coalesce(identity,'')!~'^Gusto [0-9]{4}-[0-9]{2}-[0-9]{2} [a-f0-9]{64}$' OR substr(identity,7,10)<>body->>'pay_date'
  OR coalesce(item->>'fingerprint','')!~'^[a-f0-9]{64}$' OR jsonb_typeof(body->'components') IS DISTINCT FROM 'array'
  OR jsonb_typeof(item->'payroll_ids') IS DISTINCT FROM 'array' OR jsonb_array_length(item->'payroll_ids') NOT BETWEEN 1 AND 50
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(item->'payroll_ids') x WHERE jsonb_typeof(x) IS DISTINCT FROM 'string' OR x#>>'{}'!~'^[A-Za-z0-9_-]{1,64}$')
  THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(body->'components') p WHERE
   p->>'kind' NOT IN ('officer_wages','other_wages','net_pay','employee_tax','employer_tax') OR
   coalesce(p->>'amount_cents','')!~'^[0-9]{1,18}$' OR (p->>'amount_cents')::bigint<=0 OR coalesce(p->>'account_id','')!~'^[0-9a-f-]{36}$'
   OR (p->>'kind'='employer_tax' AND coalesce(p->>'offset_account_id','')!~'^[0-9a-f-]{36}$'))
  THEN RAISE EXCEPTION 'ACCT_PAYROLL_TOTALS'; END IF;
  SELECT coalesce(sum((value->>'amount_cents')::bigint) FILTER(WHERE value->>'kind'='employer_tax'),0),coalesce(sum((value->>'amount_cents')::bigint) FILTER(WHERE value->>'kind'='employee_tax'),0)
   INTO employer,employee FROM jsonb_array_elements(body->'components');
  SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',account,'amount_cents',amount::text) ORDER BY account),'[]') INTO lines FROM (
   SELECT account,sum(amount)::bigint amount FROM (
    SELECT (p->>'account_id')::uuid account,(p->>'amount_cents')::bigint*CASE WHEN p->>'kind' IN ('net_pay','employee_tax') THEN -1 ELSE 1 END amount FROM jsonb_array_elements(body->'components') p
    UNION ALL SELECT (p->>'offset_account_id')::uuid,-(p->>'amount_cents')::bigint FROM jsonb_array_elements(body->'components') p WHERE p->>'kind'='employer_tax'
   ) raw GROUP BY account HAVING sum(amount)<>0) grouped;
  IF jsonb_array_length(lines)<2 OR (SELECT sum((value->>'amount_cents')::numeric) FROM jsonb_array_elements(lines))<>0 THEN RAISE EXCEPTION 'ACCT_UNBALANCED'; END IF;
  SELECT * INTO prior FROM accounting.payroll_runs WHERE provider_run_id=identity;
  IF FOUND THEN
   IF prior.status='posted' AND prior.ytd->'gusto_import'->>'fingerprint'=item->>'fingerprint'
   AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=prior.entry_id) THEN st:='duplicate';msg:='Already imported.';
   ELSE st:='conflict';msg:='This payroll was imported before with different figures, or it was voided. Open it in Payroll to review it.'; END IF;
  ELSIF EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.pay_date=gusto_import.day AND p.period_start=(body->>'period_from')::date
   AND p.period_end=(body->>'period_to')::date AND p.status<>'void') THEN
   st:='conflict';msg:='Another payroll with this pay date and pay period is already in your books.';
  END IF;
  runs:=runs||jsonb_build_array(jsonb_build_object('key',identity,'item',item,'pay_date',day,'month',to_char(day,'YYYY-MM'),'lines',lines,
   'totals',accounting.payroll_import_totals(lines),'state',st,'message',msg,'employer',employer::text,'employee',employee::text,'run_id',prior.id,'entry_id',prior.entry_id));
 END LOOP;

 -- 2. Posted entries the runs could already be in: not reversed, not linked to a payroll, with a line on the wage account.
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.id,'version',e.version,'entry_date',e.entry_date,'memo',e.memo,'payroll',e.kind='payroll' OR e.memo ILIKE '%payroll%',
   'totals',accounting.payroll_import_totals((SELECT jsonb_agg(jsonb_build_object('account_id',l.account_id,'amount_cents',l.amount_cents)) FROM accounting.journal_lines l WHERE l.entry_id=e.id)),
   'can_correct',e.register_id IS NULL AND e.transfer_group_id IS NULL
    AND NOT EXISTS(SELECT 1 FROM accounting.periods pe WHERE pe.status='locked' AND pe.month>=date_trunc('month',e.entry_date)::date)
    AND NOT EXISTS(SELECT 1 FROM accounting.journal_lines l WHERE l.entry_id=e.id AND (EXISTS(SELECT 1 FROM accounting.bank_matches m WHERE m.journal_line_id=l.id)
     OR EXISTS(SELECT 1 FROM accounting.reconciliation_items ri WHERE ri.journal_line_id=l.id)))) ORDER BY e.entry_date,e.id),'[]') INTO pool
 FROM accounting.journal_entries e WHERE e.status='posted' AND e.reverses_entry_id IS NULL
  AND e.entry_date BETWEEN date_trunc('month',(SELECT min((value->>'pay_date')::date) FROM jsonb_array_elements(runs)))::date-7
   AND (date_trunc('month',(SELECT max((value->>'pay_date')::date) FROM jsonb_array_elements(runs)))+interval '1 month')::date+7
  AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries x WHERE x.reverses_entry_id=e.id)
  AND NOT EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.entry_id=e.id)
  AND EXISTS(SELECT 1 FROM accounting.journal_lines l WHERE l.entry_id=e.id AND l.account_id=(mapping->>'wages')::uuid);

 -- 3. One run, one entry, same amounts: on the pay date (match) or within a week (date_match).
 FOR r IN SELECT value FROM jsonb_array_elements(runs) LOOP
  CONTINUE WHEN r->>'state' IS NOT NULL;
  day:=(r->>'pay_date')::date; st:='match';
  SELECT c INTO candidate FROM jsonb_array_elements(pool) c WHERE NOT claimed?(c->>'id') AND c->'totals'=r->'totals' AND (c->>'entry_date')::date=day ORDER BY c->>'id' LIMIT 1;
  IF candidate IS NULL THEN
   st:='date_match';
   SELECT c INTO candidate FROM jsonb_array_elements(pool) c WHERE NOT claimed?(c->>'id') AND (c->>'payroll')::boolean AND c->'totals'=r->'totals'
    AND abs((c->>'entry_date')::date-day)<=7 ORDER BY abs((c->>'entry_date')::date-day),c->>'entry_date',c->>'id' LIMIT 1;
  END IF;
  IF candidate IS NOT NULL THEN
   claimed:=claimed||jsonb_build_object(candidate->>'id',true);
   plan:=plan||jsonb_build_object(r->>'key',jsonb_build_object('state',st,'group',jsonb_build_array(r->>'key'),'entry',candidate,'totals',r->'totals'));
  END IF;
 END LOOP;

 -- 4. Consecutive runs in one month whose sums equal one entry (a monthly journal for semimonthly pay).
 FOR run_month IN SELECT DISTINCT value->>'month' FROM jsonb_array_elements(runs) WHERE value->>'state' IS NULL ORDER BY 1 LOOP
  SELECT coalesce(jsonb_agg(value ORDER BY value->>'pay_date',value->>'key'),'[]') INTO members FROM jsonb_array_elements(runs)
   WHERE value->>'month'=run_month AND value->>'state' IS NULL AND NOT plan?(value->>'key');
  n:=jsonb_array_length(members);
  FOR width IN REVERSE n..2 LOOP
   FOR pos IN 0..n-width LOOP
    SELECT jsonb_agg(value ORDER BY ord),jsonb_agg(value->>'key' ORDER BY ord) INTO window_runs,window_keys FROM jsonb_array_elements(members) WITH ORDINALITY w(value,ord) WHERE ord-1 BETWEEN pos AND pos+width-1;
    CONTINUE WHEN EXISTS(SELECT 1 FROM jsonb_array_elements_text(window_keys) x WHERE plan?x);
    total:=accounting.payroll_import_totals((SELECT jsonb_agg(l) FROM jsonb_array_elements(window_runs) w CROSS JOIN LATERAL jsonb_array_elements(w->'lines') l));
    first_date:=(window_runs->0->>'pay_date')::date; last_date:=(window_runs->(width-1)->>'pay_date')::date;
    SELECT c INTO candidate FROM jsonb_array_elements(pool) c WHERE NOT claimed?(c->>'id') AND (c->>'payroll')::boolean AND c->'totals'=total
     AND (c->>'entry_date')::date BETWEEN first_date-7 AND last_date+7 ORDER BY abs((c->>'entry_date')::date-last_date),c->>'id' LIMIT 1;
    IF candidate IS NOT NULL THEN
     claimed:=claimed||jsonb_build_object(candidate->>'id',true);
     FOR k IN SELECT value FROM jsonb_array_elements_text(window_keys) LOOP
      plan:=plan||jsonb_build_object(k,jsonb_build_object('state','group_match','group',window_keys,'entry',candidate,'totals',total));
     END LOOP;
    END IF;
   END LOOP;
  END LOOP;
 END LOOP;

 -- 5. What is left pairs with the closest payroll entry nearby, alone or with its month's other runs, and shows the difference.
 FOR run_month IN SELECT DISTINCT value->>'month' FROM jsonb_array_elements(runs) WHERE value->>'state' IS NULL AND NOT plan?(value->>'key') ORDER BY 1 LOOP
  SELECT coalesce(jsonb_agg(value ORDER BY value->>'pay_date',value->>'key'),'[]') INTO members FROM jsonb_array_elements(runs)
   WHERE value->>'month'=run_month AND value->>'state' IS NULL AND NOT plan?(value->>'key');
  n:=jsonb_array_length(members);
  FOR width IN 1..n LOOP
   FOR pos IN 0..n-width LOOP
    SELECT jsonb_agg(value ORDER BY ord),jsonb_agg(value->>'key' ORDER BY ord) INTO window_runs,window_keys FROM jsonb_array_elements(members) WITH ORDINALITY w(value,ord) WHERE ord-1 BETWEEN pos AND pos+width-1;
    total:=accounting.payroll_import_totals((SELECT jsonb_agg(l) FROM jsonb_array_elements(window_runs) w CROSS JOIN LATERAL jsonb_array_elements(w->'lines') l));
    first_date:=(window_runs->0->>'pay_date')::date; last_date:=(window_runs->(width-1)->>'pay_date')::date;
    pairs:=pairs||coalesce((SELECT jsonb_agg(jsonb_build_object('keys',window_keys,'entry',c,'width',width,'totals',total,'distance',abs((c->>'entry_date')::date-last_date),
      'difference',accounting.gusto_difference(c->'totals',total),
      'score',(SELECT coalesce(sum(abs((d->>'difference_cents')::bigint)),0) FROM jsonb_array_elements(accounting.gusto_difference(c->'totals',total)) d)))
     FROM jsonb_array_elements(pool) c WHERE NOT claimed?(c->>'id') AND (c->>'payroll')::boolean
      AND coalesce((c->'totals'->>(mapping->>'wages'))::bigint,0)>0 AND (c->>'entry_date')::date BETWEEN first_date-7 AND last_date+7),'[]');
   END LOOP;
  END LOOP;
 END LOOP;
 FOR pair IN SELECT value FROM jsonb_array_elements(pairs) ORDER BY (value->>'score')::bigint,(value->>'width')::integer DESC,(value->>'distance')::integer,value->'entry'->>'id',value->'keys'->>0 LOOP
  CONTINUE WHEN claimed?(pair->'entry'->>'id') OR EXISTS(SELECT 1 FROM jsonb_array_elements_text(pair->'keys') x WHERE plan?x);
  claimed:=claimed||jsonb_build_object(pair->'entry'->>'id',true);
  FOR k IN SELECT value FROM jsonb_array_elements_text(pair->'keys') LOOP
   plan:=plan||jsonb_build_object(k,jsonb_build_object('state','difference','group',pair->'keys','entry',pair->'entry','totals',pair->'totals','difference',pair->'difference'));
  END LOOP;
 END LOOP;

 -- 6. Final state per run. A run with nothing to link to is new, unless its month already holds a payroll entry this file does not explain.
 FOR r IN SELECT value FROM jsonb_array_elements(runs) LOOP
  day:=(r->>'pay_date')::date; unit:=plan->(r->>'key');
  st:=coalesce(r->>'state',unit->>'state','new');
  msg:=coalesce(r->>'message',CASE st
   WHEN 'match' THEN 'Already in your books on this date with the same amounts. Link it so this payroll is not recorded twice.'
   WHEN 'date_match' THEN 'Already in your books on '||to_char((unit->'entry'->>'entry_date')::date,'FMMonth FMDD, YYYY')||' with the same amounts. Keep that date or move it to the Gusto pay date.'
   WHEN 'group_match' THEN 'Your books record this payroll together with '||(jsonb_array_length(unit->'group')-1)::text||CASE WHEN jsonb_array_length(unit->'group')=2 THEN ' other' ELSE ' others' END||' in one entry, with the same amounts. Link them together.'
   WHEN 'difference' THEN 'Your books have this payroll with different amounts. Keep your books as they are, or correct them to match Gusto.'
   ELSE 'Not in your books yet. Importing records it.' END);
  IF st='new' THEN
   SELECT c INTO candidate FROM jsonb_array_elements(pool) c WHERE NOT claimed?(c->>'id') AND (c->>'payroll')::boolean
    AND coalesce((c->'totals'->>(mapping->>'wages'))::bigint,0)>0 AND to_char((c->>'entry_date')::date,'YYYY-MM')=r->>'month' ORDER BY c->>'entry_date',c->>'id' LIMIT 1;
   IF candidate IS NOT NULL THEN
    st:='conflict';msg:='Your books already have a payroll entry this month that does not line up with this file. Include the whole month in the Gusto export, or review that entry.';
    unit:=jsonb_build_object('group',jsonb_build_array(r->>'key'),'entry',candidate);
   END IF;
  END IF;
  IF st NOT IN ('duplicate','conflict') THEN
   BEGIN PERFORM accounting.require_open(day);
   EXCEPTION WHEN OTHERS THEN st:='conflict';msg:='This month is locked. Reopen it to import this payroll.'; END;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(r->'lines') l LEFT JOIN accounting.accounts a ON a.id=(l->>'account_id')::uuid
     WHERE a.id IS NULL OR a.is_archived OR a.type<>CASE WHEN (l->>'amount_cents')::bigint>0 THEN 'expense' ELSE 'liability' END)
   THEN st:='conflict';msg:='Choose active expense and liability accounts for payroll.'; END IF;
  END IF;
  outcome:=outcome||jsonb_build_object(r->>'key',jsonb_build_object('state',st,'message',msg,'unit',coalesce(unit,jsonb_build_object('group',jsonb_build_array(r->>'key')))));
 END LOOP;
 -- Runs linked together stand or fall together.
 FOR r IN SELECT value FROM jsonb_array_elements(runs) LOOP
  unit:=outcome->(r->>'key')->'unit';
  IF outcome->(r->>'key')->>'state'<>'conflict' AND jsonb_array_length(unit->'group')>1 AND EXISTS(SELECT 1 FROM jsonb_array_elements_text(unit->'group') g WHERE outcome->g->>'state'='conflict') THEN
   outcome:=outcome||jsonb_build_object(r->>'key',(outcome->(r->>'key'))||jsonb_build_object('state','conflict','message','Another payroll that shares this entry cannot be imported, so this one waits too.'));
  END IF;
 END LOOP;

 -- 7. Results, and on commit the chosen runs, all or nothing.
 FOR r IN SELECT value FROM jsonb_array_elements(runs) LOOP
  item:=r->'item'; body:=item->'body'; day:=(r->>'pay_date')::date; st:=outcome->(r->>'key')->>'state'; msg:=outcome->(r->>'key')->>'message';
  unit:=outcome->(r->>'key')->'unit'; choice:=item->>'choice'; new_run:=(r->>'run_id')::uuid; link_entry:=(r->>'entry_id')::uuid;
  IF committing AND choice IS NOT NULL AND st<>'duplicate' THEN
   IF EXISTS(SELECT 1 FROM jsonb_array_elements_text(unit->'group') g WHERE (SELECT x->'item'->>'choice' FROM jsonb_array_elements(runs) x WHERE x->>'key'=g) IS DISTINCT FROM choice)
   THEN RAISE EXCEPTION 'ACCT_GUSTO_GROUP_CHOICE'; END IF;
   IF NOT coalesce((st='new' AND choice='new')
    OR (st IN ('match','date_match','group_match','difference') AND choice='link:'||(unit->'entry'->>'id')||':'||(unit->'entry'->>'version'))
    OR (st IN ('date_match','difference') AND choice='correct:'||(unit->'entry'->>'id')||':'||(unit->'entry'->>'version') AND (unit->'entry'->>'can_correct')::boolean),false)
   THEN RAISE EXCEPTION 'ACCT_GUSTO_CHANGED'; END IF;
   group_key:=unit->'group'->>0;
   resolution:=CASE WHEN choice LIKE 'correct:%' THEN 'corrected' WHEN st IN ('date_match','difference') THEN 'kept_books' END;
   IF done?group_key THEN link_entry:=(done->>group_key)::uuid;
   ELSIF choice='new' THEN
    posted:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
     'type','draft.save','id',gen_random_uuid(),'expected_version',0,'entry_date',day,
     'memo','Payroll for '||day::text,'kind','payroll','lines',r->'lines')));
    posted:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
     'type','entry.post','id',posted->'id','expected_version',posted->'version')));
    link_entry:=(posted->>'id')::uuid;
   ELSIF choice LIKE 'correct:%' THEN
    SELECT * INTO existing FROM accounting.journal_entries WHERE id=(unit->'entry'->>'id')::uuid;
    PERFORM accounting.require_open(existing.entry_date);
    posted:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
      'type','entry.correct','id',existing.id,'expected_version',existing.version,'reversal_date',existing.entry_date,
      'entry_date',CASE WHEN st='date_match' THEN day ELSE existing.entry_date END,'memo',existing.memo,
      'lines',CASE WHEN st='date_match' THEN accounting.entry_detail(existing.id)->'lines'
       ELSE (SELECT jsonb_agg(jsonb_build_object('account_id',t.key,'amount_cents',t.value#>>'{}') ORDER BY t.key) FROM jsonb_each(unit->'totals') t) END,
      'reason',CASE WHEN st='date_match' THEN 'Correct the payroll date to match Gusto' ELSE 'Correct payroll amounts to match Gusto' END)));
    link_entry:=(posted->>'id')::uuid;
    IF existing.review_pending THEN
     PERFORM accounting.ledger_command(jsonb_build_object('type','entry.review','id',link_entry,'expected_version',posted->'version','reviewed',false));
    END IF;
   ELSE link_entry:=(unit->'entry'->>'id')::uuid; END IF;
   done:=done||jsonb_build_object(group_key,link_entry);
   saved:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
    'type','payroll.save','id',gen_random_uuid(),'expected_version',0,'provider_run_id',r->>'key','body',body,
    'document_id',request->'document_id','reason','Imported Gusto payroll data')));
   new_run:=(saved->>'id')::uuid;
   PERFORM accounting.payroll_plan(jsonb_build_object('id',new_run,'template','accrual','verified',true));
   PERFORM set_config('accounting.action','payroll.import',true);
   PERFORM set_config('accounting.reason','Imported Gusto payroll data',true);
   UPDATE accounting.payroll_runs SET status='posted',provider='gusto',entry_id=link_entry,entry_shared=jsonb_array_length(unit->'group')>1,
    ytd=ytd||jsonb_build_object('gusto_import',jsonb_strip_nulls(jsonb_build_object('mapping',mapping,'fingerprint',item->'fingerprint',
     'payroll_ids',item->'payroll_ids','document_id',request->'document_id','journal_mode',CASE WHEN choice='new' THEN 'created' ELSE 'linked' END,
     'link_state',st,'resolution',resolution,'previous_entry_id',CASE WHEN resolution='corrected' THEN unit->'entry'->>'id' END,
     'group',CASE WHEN jsonb_array_length(unit->'group')>1 THEN unit->'group' END,
     'difference',CASE WHEN st='difference' THEN unit->'difference' END)))
   WHERE id=new_run;
   INSERT INTO accounting.document_links(document_id,payroll_run_id,created_by) VALUES((request->>'document_id')::uuid,new_run,actor) ON CONFLICT DO NOTHING;
  END IF;
  result:=result||jsonb_build_array(jsonb_build_object('key',r->>'key','pay_date',day,'period_from',body->'period_from','period_to',body->'period_to',
   'gross',body->'declared_gross_cents','net',body->'declared_net_cents','employee_tax',r->'employee','employer_tax',r->'employer',
   'employee_count',jsonb_array_length(body->'employees'),'state',st,'message',msg,
   'group',CASE WHEN jsonb_array_length(unit->'group')>1 THEN unit->'group' ELSE '[]'::jsonb END,
   'entry',CASE WHEN unit?'entry' AND st<>'duplicate' THEN jsonb_build_object('id',unit->'entry'->'id','version',unit->'entry'->'version','entry_date',unit->'entry'->'entry_date',
     'memo',unit->'entry'->'memo','can_correct',unit->'entry'->'can_correct',
     'lines',(SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',t.key,'amount_cents',t.value#>>'{}') ORDER BY t.key),'[]') FROM jsonb_each(unit->'entry'->'totals') t)) END,
   'difference',CASE WHEN st='difference' THEN unit->'difference' ELSE '[]'::jsonb END,'run_id',new_run,'entry_id',link_entry));
 END LOOP;

 -- 8. Gusto fees and refunds the owner chose to recategorize: the same entry, date and bank line, only the category moves.
 IF committing AND jsonb_array_length(coalesce(request->'fees'->'selected','[]'::jsonb))>0 THEN
  fee_rows:=accounting.gusto_fees((request->'fees')-'selected'||jsonb_build_object('mapping',mapping));
  FOR pick IN SELECT value FROM jsonb_array_elements(request->'fees'->'selected') LOOP
   SELECT c INTO candidate FROM jsonb_array_elements(fee_rows) c WHERE c->>'id'=pick->>'id' AND c->>'version'=pick->>'version' AND c->>'blocked' IS NULL AND c->>'to_account_id' IS NOT NULL;
   IF candidate IS NULL THEN RAISE EXCEPTION 'ACCT_GUSTO_CHANGED'; END IF;
   SELECT * INTO existing FROM accounting.journal_entries WHERE id=(candidate->>'id')::uuid;
   PERFORM accounting.require_open(existing.entry_date);
   posted:=accounting.operate(jsonb_build_object('key',gen_random_uuid(),'command',jsonb_build_object(
     'type','entry.correct','id',existing.id,'expected_version',existing.version,'reversal_date',existing.entry_date,
     'entry_date',existing.entry_date,'memo',existing.memo,
     'lines',(SELECT jsonb_agg(CASE WHEN l->>'id'=candidate->>'line_id' THEN l||jsonb_build_object('account_id',candidate->'to_account_id') ELSE l END ORDER BY (l->>'sort_order')::integer)
      FROM jsonb_array_elements(accounting.entry_detail(existing.id)->'lines') l),
     'reason',CASE candidate->>'kind' WHEN 'tax_refund' THEN 'Gusto tax refund moved to employer payroll taxes' ELSE 'Gusto fee moved to payroll fees' END)));
   IF existing.review_pending THEN
    PERFORM accounting.ledger_command(jsonb_build_object('type','entry.review','id',posted->'id','expected_version',posted->'version','reviewed',false));
   END IF;
  END LOOP;
 END IF;
 PERFORM set_config('accounting.category_source','',true);
 RETURN result;
END $fn$;
REVOKE ALL ON FUNCTION accounting.gusto_import(jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION accounting.gusto_import(jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION accounting.gusto_fees(request jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE fee_account uuid; employer uuid; years integer[]; result jsonb;
BEGIN
 PERFORM accounting.require_owner();
 IF jsonb_typeof(request->'years') IS DISTINCT FROM 'array' OR jsonb_array_length(request->'years') NOT BETWEEN 1 AND 20
 OR EXISTS(SELECT 1 FROM jsonb_array_elements(request->'years') y WHERE coalesce(y#>>'{}','')!~'^(19|20|21)[0-9]{2}$')
 OR jsonb_typeof(request->'mapping') IS DISTINCT FROM 'object' OR coalesce(request->'mapping'->>'employer_tax','')!~'^[0-9a-f-]{36}$'
 OR coalesce(request->>'fee_account','00000000-0000-0000-0000-000000000000')!~'^[0-9a-f-]{36}$'
 OR jsonb_typeof(coalesce(request->'credits','[]'::jsonb)) IS DISTINCT FROM 'array' OR jsonb_array_length(coalesce(request->'credits','[]'::jsonb))>200
 OR EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(request->'credits','[]'::jsonb)) c WHERE coalesce(c->>'check_date','')!~'^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(c->>'amount','')!~'^-[0-9]{1,15}$')
 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 SELECT id INTO fee_account FROM accounting.accounts WHERE id=(request->>'fee_account')::uuid AND type='expense' AND NOT is_archived;
 employer:=(request->'mapping'->>'employer_tax')::uuid;
 years:=ARRAY(SELECT (y#>>'{}')::integer FROM jsonb_array_elements(request->'years') y);
 -- Gusto's fee withdrawals and refund deposits: one bank or card line and one category line that is not a payroll account.
 -- The payroll withdrawals clear the payables, so they never qualify.
 WITH payroll_accounts AS (
  SELECT a.id FROM accounting.accounts a WHERE coalesce(a.subtype,'') IN ('payroll_expense','payroll_liability')
   OR coalesce(a.system_purpose,'') IN ('officer_wages','employer_payroll_taxes','payroll_fees')
  UNION SELECT (m.value)::uuid FROM jsonb_each_text(request->'mapping') m WHERE m.value~'^[0-9a-f-]{36}$'
  UNION SELECT fee_account WHERE fee_account IS NOT NULL
 ), gusto_rows AS (
  SELECT e.id,e.version,e.entry_date,e.memo,e.source_description,e.register_id,e.transfer_group_id,b.amount_cents bank_cents,o.id line_id,o.account_id from_account,
   CASE WHEN b.amount_cents<0 THEN 'fee'
    WHEN EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(request->'credits','[]'::jsonb)) c WHERE -(c->>'amount')::bigint=b.amount_cents
     AND e.entry_date BETWEEN (c->>'check_date')::date AND (c->>'check_date')::date+45) THEN 'tax_refund'
    ELSE 'fee_refund' END kind
  FROM accounting.journal_entries e
  JOIN LATERAL (SELECT l.* FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND coalesce(a.subtype,'') IN ('bank','card','cash')) b ON true
  JOIN LATERAL (SELECT l.* FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND coalesce(a.subtype,'') NOT IN ('bank','card','cash') AND a.type IN ('expense','income')) o ON true
  WHERE e.status='posted' AND e.reverses_entry_id IS NULL AND extract(year FROM e.entry_date)::integer=ANY(years)
   AND (e.memo ILIKE '%gusto%' OR coalesce(e.source_description,'') ILIKE '%gusto%')
   AND (SELECT count(*) FROM accounting.journal_lines l WHERE l.entry_id=e.id)=2
   AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries x WHERE x.reverses_entry_id=e.id)
   AND NOT EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.entry_id=e.id)
   AND o.account_id NOT IN (SELECT id FROM payroll_accounts)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'version',r.version,'entry_date',r.entry_date,'memo',coalesce(nullif(r.memo,''),r.source_description,''),
   'amount_cents',r.bank_cents::text,'kind',r.kind,'line_id',r.line_id,'from_account_id',r.from_account,
   'to_account_id',CASE WHEN r.kind='tax_refund' THEN employer ELSE fee_account END,
   'blocked',CASE WHEN EXISTS(SELECT 1 FROM accounting.periods pe WHERE pe.status='locked' AND pe.month>=date_trunc('month',r.entry_date)::date) THEN 'This month is locked.'
    WHEN EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.reconciliation_items ri ON ri.journal_line_id=l.id WHERE l.entry_id=r.id) THEN 'Part of a bank reconciliation.'
    WHEN r.register_id IS NOT NULL OR r.transfer_group_id IS NOT NULL THEN 'Linked to a transfer or register.'
    WHEN r.kind<>'tax_refund' AND fee_account IS NULL THEN 'Choose a payroll fees account first.' END)
  ORDER BY r.entry_date,r.id),'[]'::jsonb) INTO result FROM gusto_rows r;
 RETURN result;
END $fn$;
REVOKE ALL ON FUNCTION accounting.gusto_fees(jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION accounting.gusto_fees(jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION accounting.operate(command jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE c jsonb:=command->'command'; key uuid:=(command->>'key')::uuid; actor uuid; receipt accounting.command_receipts; hash text; result jsonb; t text; current_version integer; initialized boolean:=false;
BEGIN
 IF key IS NULL OR jsonb_typeof(c) IS DISTINCT FROM 'object' OR octet_length(c::text)>1000000 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 PERFORM accounting.write_lock();
 t:=c->>'type'; actor:=auth.uid();
 PERFORM set_config('accounting.operation_id',key::text,true); PERFORM set_config('accounting.actor_kind',CASE WHEN current_setting('accounting.actor_kind',true)='api' THEN 'api' ELSE 'owner' END,true);
 PERFORM set_config('accounting.action',t,true); PERFORM set_config('accounting.reason',coalesce(c->>'reason',''),true);
 IF t='settings.save' AND NOT EXISTS(SELECT 1 FROM accounting.settings) THEN
  IF actor IS NULL OR (EXISTS(SELECT 1 FROM public.team_members) AND coalesce(public.current_team_member_role(),'')<>'owner') THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
  INSERT INTO accounting.settings(owner_user_id) VALUES(actor); initialized:=true;
 END IF;
 actor:=accounting.require_owner(); hash:=encode(sha256(convert_to(c::text,'UTF8')),'hex');
 SELECT * INTO receipt FROM accounting.command_receipts WHERE idempotency_key=key;
 IF FOUND THEN
  IF receipt.actor_user_id<>actor OR receipt.payload_hash<>hash THEN RAISE EXCEPTION 'ACCT_IDEMPOTENCY_CONFLICT'; END IF;
  RETURN receipt.result;
 END IF;
 IF c?'expected_revision' AND (c->>'expected_revision')::bigint IS DISTINCT FROM (SELECT financial_revision FROM accounting.settings WHERE id=1) THEN RAISE EXCEPTION 'ACCT_STALE_REVISION'; END IF;
 PERFORM set_config('accounting.operation_id',key::text,true); PERFORM set_config('accounting.actor_kind',CASE WHEN current_setting('accounting.actor_kind',true)='api' THEN 'api' ELSE 'owner' END,true);
 PERFORM set_config('accounting.action',t,true); PERFORM set_config('accounting.reason',coalesce(c->>'reason',''),true);
 IF t IN ('settings.save','preferences.save') THEN
  SELECT version INTO current_version FROM accounting.settings WHERE id=1;
  IF (c->>'expected_version')::integer IS DISTINCT FROM current_version AND NOT (initialized AND coalesce((c->>'expected_version')::integer,0)=0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF c ? 'accrual_start' AND c->>'accrual_start' IS NOT NULL AND extract(day FROM (c->>'accrual_start')::date)<>1 THEN RAISE EXCEPTION 'ACCT_INVALID_ACCRUAL_START'; END IF;
  UPDATE accounting.settings SET primary_system=coalesce(c->>'primary_system',CASE c->>'authority_mode' WHEN 'admin_primary' THEN 'admin' WHEN 'wave_primary' THEN 'wave' WHEN 'parallel_pilot' THEN 'wave' END,primary_system),
   primary_system_since=CASE WHEN c?'primary_system_since' THEN (c->>'primary_system_since')::date ELSE primary_system_since END,
   transfer_window_days=coalesce((c->>'transfer_window_days')::smallint,transfer_window_days),accrual_start=CASE WHEN c ? 'accrual_start' THEN (c->>'accrual_start')::date ELSE accrual_start END,financial_revision=financial_revision+CASE WHEN c ? 'accrual_start' AND (c->>'accrual_start')::date IS DISTINCT FROM accrual_start THEN 1 ELSE 0 END,version=version+1,updated_at=now() WHERE id=1 RETURNING version INTO current_version;
  IF c?'business_profile' THEN
   IF (c->>'profile_version')::integer IS DISTINCT FROM (SELECT version FROM public.business_profile WHERE id=1) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_object_keys(c->'business_profile') k WHERE k NOT IN ('legal_name','dba','entity_type','ein','formation_date','state_of_formation','address','phone','email','tax_classification','tax_classification_since','home_state','is_sstb','fiscal_year_start_month','books_timezone','earliest_history_date','owner_name','owner_title','accountant_name','accountant_email','default_email_account_id')) THEN RAISE EXCEPTION 'ACCT_INVALID_PROFILE'; END IF;
   UPDATE public.business_profile p SET (legal_name,dba,entity_type,ein,formation_date,state_of_formation,address,phone,email,tax_classification,tax_classification_since,home_state,is_sstb,fiscal_year_start_month,books_timezone,earliest_history_date,owner_name,owner_title,accountant_name,accountant_email,default_email_account_id)=
    (SELECT v.legal_name,v.dba,v.entity_type,v.ein,v.formation_date,v.state_of_formation,v.address,v.phone,v.email,v.tax_classification,v.tax_classification_since,v.home_state,v.is_sstb,v.fiscal_year_start_month,v.books_timezone,v.earliest_history_date,v.owner_name,v.owner_title,v.accountant_name,v.accountant_email,v.default_email_account_id FROM jsonb_populate_record(p,c->'business_profile') v) WHERE p.id=1;
  ELSIF c?'legal_name' OR c->>'history_start' IS NOT NULL THEN
   UPDATE public.business_profile SET legal_name=coalesce(c->>'legal_name',legal_name),earliest_history_date=coalesce((c->>'history_start')::date,earliest_history_date) WHERE id=1;
  END IF;
  result:=jsonb_build_object('id',coalesce(c->>'id','1'),'version',current_version);
 ELSIF t='setup.acknowledge' THEN
  IF coalesce(c->>'key','') !~ '^[a-z][a-z0-9-]*(:[a-z0-9]{1,16})?$' OR jsonb_typeof(c->'acknowledged') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
  UPDATE accounting.settings SET setup=CASE WHEN (c->>'acknowledged')::boolean THEN setup||jsonb_build_object(c->>'key',jsonb_build_object('at',now(),'by',actor)) ELSE setup-(c->>'key') END,updated_at=now() WHERE id=1 RETURNING version INTO current_version;
  result:=jsonb_build_object('id',coalesce(c->>'id',c->>'key'),'version',current_version);
 ELSIF t IN ('entry.restore','payroll.import.undo') THEN result:=accounting.lifecycle_command(c);
 ELSIF t LIKE 'account.%' OR t='chart.seed' OR t LIKE 'entry.%' OR t LIKE 'draft.%' OR t LIKE 'transaction.%' OR t='cash.allocate' THEN result:=accounting.ledger_command(c);
 ELSIF t='transfer.convert' THEN result:=accounting.transfer_convert(c);
 ELSIF t LIKE 'bank.%' OR t LIKE 'feed.%' OR t LIKE 'transfer.%' OR t LIKE 'party.%' OR t LIKE 'alias.%' OR t LIKE 'rule.%' OR t LIKE 'document.%' THEN result:=accounting.banking_command(c);
 ELSIF t LIKE 'period.%' OR t LIKE 'reconciliation.%' THEN result:=accounting.close_command(c);
 ELSIF t LIKE 'payroll.%' OR t LIKE 'register.%' THEN result:=accounting.register_command(c);
 ELSIF t LIKE 'tax.%' THEN result:=accounting.tax_command(c);
 ELSIF t LIKE 'report.%' OR t LIKE 'package.%' THEN result:=accounting.report_command(c);
 ELSIF t LIKE 'invoice.%' OR t LIKE 'invoice_source.%' THEN result:=accounting.invoice_command(c);
 ELSE RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND: %',t;
 END IF;
 INSERT INTO accounting.command_receipts(idempotency_key,payload_hash,actor_user_id,result) VALUES(key,hash,actor,result);
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.payroll(view jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb;employees jsonb;coverage jsonb;cutoff date:=coalesce((view->>'through')::date,(view->>'to')::date,(view->>'as_of')::date,(SELECT (now() AT TIME ZONE books_timezone)::date FROM public.business_profile));y integer:=coalesce((view->>'year')::integer,extract(year FROM cutoff)::integer);latest accounting.payroll_runs;run accounting.payroll_runs;body jsonb;preview jsonb;record jsonb;posting jsonb;
BEGIN
 PERFORM accounting.require_owner();
 IF view->>'view'='detail' THEN
  SELECT * INTO run FROM accounting.payroll_runs WHERE id=(view->>'id')::uuid;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  body:=jsonb_build_object('pay_date',run.pay_date,'period_from',run.period_start,'period_to',run.period_end,'declared_gross_cents',run.gross_cents::text,'declared_net_cents',run.net_cents::text,'components',run.components,'employees',coalesce(run.ytd->'run_employees','[]'),'ytd',run.ytd);
  posting:=CASE WHEN run.entry_id IS NULL THEN NULL ELSE jsonb_build_object('id',run.entry_id,'entry_id',run.entry_id,'mode','new','void',(SELECT jsonb_build_object('effective_date',entry_date,'reason',reason,'reversal_entry_id',id) FROM accounting.journal_entries WHERE reverses_entry_id=run.entry_id)) END;
  record:=jsonb_build_object('run_id',run.id,'revision',run.version,'body',body,'body_text',body::text,'body_hash',encode(sha256(convert_to(body::text,'UTF8')),'hex'),'document_id',run.document_id,'reason','','created_at',run.updated_at,'posting',posting);
  IF run.status='draft' THEN
   BEGIN preview:=accounting.payroll_plan(view);EXCEPTION WHEN raise_exception THEN preview:=jsonb_build_object('ready',false,'issues',jsonb_build_array(SQLERRM),'lines','[]'::jsonb,'totals',jsonb_build_object('gross_cents',run.gross_cents::text,'net_cents',run.net_cents::text,'employer_cents',run.employer_tax_cents::text,'deductions_cents',run.employee_withholding_cents::text,'officer_cents','0','other_wages_cents','0','reimbursements_cents','0'));END;
  ELSE preview:=jsonb_build_object('ready',false,'issues','[]'::jsonb,'lines',CASE WHEN run.entry_id IS NULL THEN '[]'::jsonb ELSE accounting.entry_detail(run.entry_id)->'lines' END,'totals',jsonb_build_object('gross_cents',run.gross_cents::text,'net_cents',run.net_cents::text,'employer_cents',run.employer_tax_cents::text,'deductions_cents',run.employee_withholding_cents::text));END IF;
  RETURN jsonb_build_object('id',run.id,'version',run.version,'provider',run.provider,'entry_shared',run.entry_shared,'provider_run_id',run.provider_run_id,'head_revision',run.version,'status',CASE run.status WHEN 'void' THEN 'voided' ELSE run.status END,'import_mode',accounting.payroll_import_mode(run),'import_undone',coalesce((coalesce(run.ytd->'patriot_import',run.ytd->'gusto_import')->>'undone')::boolean,false),'register',record,'preview',preview,'posting',posting,
   'history',(SELECT coalesce(jsonb_agg(jsonb_build_object('run_id',run.id,'revision',a.after->'version','body',a.after,'document_id',a.after->'document_id','reason',a.reason,'created_at',a.at) ORDER BY a.at DESC),'[]') FROM accounting.audit_log a WHERE a.table_name='payroll_runs' AND a.row_id=run.id),'history_count',(SELECT count(*) FROM accounting.audit_log WHERE table_name='payroll_runs' AND row_id=run.id),'history_offset',0);
 END IF;

 IF view?'year' AND NOT (view?'through' OR view?'to' OR view?'as_of') THEN cutoff:=make_date(y,12,31);END IF;
 WITH filtered AS (
  SELECT * FROM accounting.payroll_runs r WHERE (view->>'id' IS NULL OR r.id=(view->>'id')::uuid) AND (view->>'year' IS NULL OR extract(year FROM pay_date)=y) AND pay_date<=cutoff
   AND (view->>'from' IS NULL OR pay_date>=(view->>'from')::date) AND (view->>'status' IS NULL OR r.status=CASE view->>'status' WHEN 'voided' THEN 'void' ELSE view->>'status' END)
   AND (coalesce(view->>'query','')='' OR r.provider_run_id ILIKE '%'||(view->>'query')||'%')
 ), paged AS (SELECT * FROM filtered ORDER BY pay_date DESC,id LIMIT 100 OFFSET greatest(coalesce((view->>'offset')::integer,0),0))
 SELECT jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'rows',(SELECT coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('import_mode',accounting.payroll_import_mode(r),'import_undone',coalesce((coalesce(r.ytd->'patriot_import',r.ytd->'gusto_import')->>'undone')::boolean,false),'gross_cents',gross_cents::text,'net_cents',net_cents::text,'employee_withholding_cents',employee_withholding_cents::text,'employer_tax_cents',employer_tax_cents::text) ORDER BY pay_date DESC,id),'[]') FROM paged r),
 'count',count(*),'totals',jsonb_build_object('gross_cents',coalesce(sum(gross_cents) FILTER(WHERE status<>'void'),0)::text,'net_cents',coalesce(sum(net_cents) FILTER(WHERE status<>'void'),0)::text,'drafts',count(*) FILTER(WHERE status='draft'))) INTO result FROM filtered;

 WITH active_runs AS (
  SELECT * FROM accounting.payroll_runs p WHERE p.entry_id IS NOT NULL AND p.pay_date BETWEEN make_date(y,1,1) AND cutoff AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=p.entry_id AND re.status='posted' AND re.entry_date<=cutoff)
 ), per_employee AS (
  SELECT x.value FROM active_runs r CROSS JOIN LATERAL jsonb_array_elements(coalesce(r.ytd->'run_employees','[]')) x
 ), employee_totals AS (
  SELECT value->>'key' key,max(value->>'name') name,bool_or((value->>'is_officer')::boolean) is_officer,sum((value->>'gross_cash_cents')::numeric) gross,
   CASE WHEN bool_and(value->>'federal_taxable_cents' IS NOT NULL) THEN sum((value->>'federal_taxable_cents')::numeric)::text END federal_taxable,
   CASE WHEN bool_and(value->>'federal_withheld_cents' IS NOT NULL) THEN sum((value->>'federal_withheld_cents')::numeric)::text END federal_withheld,
   CASE WHEN bool_and(value->>'state_taxable_cents' IS NOT NULL) THEN sum((value->>'state_taxable_cents')::numeric)::text END state_taxable,
   CASE WHEN bool_and(value->>'state_withheld_cents' IS NOT NULL) THEN sum((value->>'state_withheld_cents')::numeric)::text END state_withheld,
   CASE WHEN bool_and(value->>'social_security_wages_cents' IS NOT NULL) THEN sum((value->>'social_security_wages_cents')::numeric)::text END social_security,
   CASE WHEN bool_and(value->>'medicare_wages_cents' IS NOT NULL) THEN sum((value->>'medicare_wages_cents')::numeric)::text END medicare
  FROM per_employee GROUP BY value->>'key')
 SELECT coalesce(jsonb_agg(jsonb_build_object('key',key,'name',name,'is_officer',is_officer,'gross_cash_cents',gross::text,'federal_taxable_cents',federal_taxable,'federal_withheld_cents',federal_withheld,'state_taxable_cents',state_taxable,'state_withheld_cents',state_withheld,'social_security_wages_cents',social_security,'medicare_wages_cents',medicare) ORDER BY name,key),'[]') INTO employees FROM employee_totals;
 SELECT p.* INTO latest FROM accounting.payroll_runs p WHERE p.entry_id IS NOT NULL AND p.pay_date BETWEEN make_date(y,1,1) AND cutoff AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=p.entry_id AND re.status='posted' AND re.entry_date<=cutoff) ORDER BY p.pay_date DESC,p.created_at DESC,p.id LIMIT 1;
 IF latest.ytd->>'verified'='true' THEN coverage:=jsonb_build_object('id',latest.id,'tax_year',y,'version',latest.version,'through_date',cutoff,'source_through_date',latest.pay_date,'current',EXISTS(SELECT 1 FROM accounting.documents d WHERE d.id=latest.document_id AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path)),'employees',coalesce(latest.ytd->'employees','[]'),'document_id',latest.document_id,'reason','Verified YTD from the latest recorded payroll run.','created_at',latest.created_at);END IF;
 result:=result||jsonb_build_object('year',y,'through',cutoff,'employees',employees,'coverage',coverage,
  'run_count',(SELECT count(*) FROM accounting.payroll_runs p WHERE p.entry_id IS NOT NULL AND p.pay_date BETWEEN make_date(y,1,1) AND cutoff AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=p.entry_id AND re.status='posted' AND re.entry_date<=cutoff)),
  'drafts',(SELECT count(*) FROM accounting.payroll_runs p WHERE p.status='draft' AND p.pay_date BETWEEN make_date(y,1,1) AND cutoff));
 result:=result||jsonb_build_object('as_of',cutoff,'offset',coalesce((view->>'offset')::integer,0),'runs',(SELECT coalesce(jsonb_agg(value||jsonb_build_object('head_revision',value->'version','status',CASE value->>'status' WHEN 'void' THEN 'voided' ELSE value->>'status' END)),'[]') FROM jsonb_array_elements(result->'rows')));
 RETURN result||jsonb_build_object('fingerprint',encode(sha256(convert_to(result::text,'UTF8')),'hex'));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.payroll_plan(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE run accounting.payroll_runs;mode text:=coalesce(c->>'template','cash');bank uuid;wages uuid;taxes uuid;lines jsonb:='[]';x jsonb;amount bigint;action_kind text;
BEGIN
 PERFORM accounting.require_owner();SELECT * INTO run FROM accounting.payroll_runs WHERE id=(c->>'id')::uuid;
 IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
   IF run.status<>'draft' THEN RAISE EXCEPTION 'ACCT_PAYROLL_ALREADY_POSTED';END IF;
   IF c->>'verified'='false' THEN RAISE EXCEPTION 'ACCT_PAYROLL_EVIDENCE';END IF;
   IF jsonb_array_length(coalesce(run.ytd->'run_employees','[]'))>0 THEN
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(run.ytd->'run_employees') WHERE coalesce(value->>'gross_cash_cents','')!~'^[0-9]+$') OR
     (SELECT sum((value->>'gross_cash_cents')::numeric) FROM jsonb_array_elements(run.ytd->'run_employees'))<>run.gross_cents OR
     EXISTS(SELECT 1 FROM jsonb_array_elements(run.ytd->'run_employees') GROUP BY value->>'key' HAVING count(*)>1) THEN RAISE EXCEPTION 'ACCT_PAYROLL_EMPLOYEE_TOTALS';END IF;
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(run.components) WHERE value->>'kind' IN ('officer_wages','other_wages')) AND
     (SELECT coalesce(sum((value->>'gross_cash_cents')::numeric),0) FROM jsonb_array_elements(run.ytd->'run_employees') WHERE value->>'is_officer'='true')<>
     (SELECT coalesce(sum((value->>'amount_cents')::numeric),0) FROM jsonb_array_elements(run.components) WHERE value->>'kind'='officer_wages') THEN RAISE EXCEPTION 'ACCT_PAYROLL_EMPLOYEE_TOTALS';END IF;
   END IF;
   IF NOT EXISTS(SELECT 1 FROM accounting.documents d JOIN storage.objects o ON o.name=d.storage_path AND o.bucket_id='accounting-private' WHERE d.id=run.document_id AND d.status<>'archived') THEN RAISE EXCEPTION 'ACCT_DOCUMENT_UNAVAILABLE';END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(run.components) component(value) WHERE component.value->>'kind'='employee_tax') AND (SELECT sum((component.value->>'amount_cents')::bigint) FROM jsonb_array_elements(run.components) component(value) WHERE component.value->>'kind'='employee_tax')<>run.employee_withholding_cents THEN RAISE EXCEPTION 'ACCT_PAYROLL_TOTALS';END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(run.components) component(value) WHERE component.value->>'kind'='employer_tax') AND (SELECT sum((component.value->>'amount_cents')::bigint) FROM jsonb_array_elements(run.components) component(value) WHERE component.value->>'kind'='employer_tax')<>run.employer_tax_cents THEN RAISE EXCEPTION 'ACCT_PAYROLL_TOTALS';END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(run.components) WHERE value->>'kind'='net_pay') AND (SELECT sum((value->>'amount_cents')::bigint) FROM jsonb_array_elements(run.components) WHERE value->>'kind'='net_pay')<>run.net_cents THEN RAISE EXCEPTION 'ACCT_PAYROLL_TOTALS';END IF;
   IF mode='cash' THEN
    IF run.gross_cents<>run.net_cents+run.employee_withholding_cents OR EXISTS(SELECT 1 FROM jsonb_array_elements(run.components) WHERE value->>'kind' NOT IN ('officer_wages','other_wages','net_pay','employee_tax','employer_tax')) THEN RAISE EXCEPTION 'ACCT_CASH_PAYROLL_COMPONENTS_REQUIRE_EXPLICIT_TEMPLATE';END IF;
    bank:=(c->>'bank_account_id')::uuid;
    IF NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=bank AND subtype IN ('bank','cash')) THEN RAISE EXCEPTION 'ACCT_BANK_ACCOUNT_REQUIRED';END IF;
    SELECT id INTO wages FROM accounting.accounts WHERE system_purpose='officer_wages';SELECT id INTO taxes FROM accounting.accounts WHERE system_purpose='employer_payroll_taxes';
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(run.components) component(value) WHERE component.value->>'kind' IN ('officer_wages','other_wages')) THEN
     IF (SELECT sum((component.value->>'amount_cents')::bigint) FROM jsonb_array_elements(run.components) component(value) WHERE component.value->>'kind' IN ('officer_wages','other_wages'))<>run.gross_cents THEN RAISE EXCEPTION 'ACCT_PAYROLL_TOTALS';END IF;
     FOR x IN SELECT value FROM jsonb_array_elements(run.components) WHERE value->>'kind' IN ('officer_wages','other_wages') LOOP
      IF x->>'kind'='other_wages' AND x->>'account_id' IS NULL THEN RAISE EXCEPTION 'ACCT_PAYROLL_WAGE_ACCOUNT_REQUIRED';END IF;
      IF NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=coalesce((x->>'account_id')::uuid,wages) AND type='expense') THEN RAISE EXCEPTION 'ACCT_PAYROLL_WAGE_ACCOUNT_REQUIRED';END IF;
      lines:=lines||jsonb_build_array(jsonb_build_object('account_id',coalesce((x->>'account_id')::uuid,wages),'amount_cents',x->>'amount_cents'));
     END LOOP;
    ELSE lines:=jsonb_build_array(jsonb_build_object('account_id',wages,'amount_cents',run.gross_cents::text));END IF;
    lines:=lines||jsonb_build_array(jsonb_build_object('account_id',taxes,'amount_cents',run.employer_tax_cents::text),jsonb_build_object('account_id',bank,'amount_cents',(-run.net_cents)::text),jsonb_build_object('account_id',bank,'amount_cents',(-run.employee_withholding_cents-run.employer_tax_cents)::text));
   ELSIF mode='accrual' THEN
    FOR x IN SELECT value FROM jsonb_array_elements(run.components) LOOP
     amount:=(x->>'amount_cents')::bigint;action_kind:=x->>'kind';
     IF action_kind IN ('officer_wages','other_wages','reimbursement','employer_tax','employer_retirement','employer_benefit','provider_fee','noncash_reclass') AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(x->>'account_id')::uuid AND type='expense') THEN RAISE EXCEPTION 'ACCT_PAYROLL_EXPENSE_ACCOUNT';END IF;
     IF action_kind IN ('net_pay','employee_tax','retirement_deferral','other_deduction') AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(x->>'account_id')::uuid AND type='liability') THEN RAISE EXCEPTION 'ACCT_PAYROLL_LIABILITY_ACCOUNT';END IF;
     IF action_kind IN ('employer_tax','employer_retirement','employer_benefit','provider_fee') AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(x->>'offset_account_id')::uuid AND type='liability') THEN RAISE EXCEPTION 'ACCT_PAYROLL_LIABILITY_ACCOUNT';END IF;
     IF action_kind IN ('officer_wages','other_wages','reimbursement') THEN lines:=lines||jsonb_build_array(jsonb_build_object('account_id',x->'account_id','amount_cents',amount::text));
     ELSIF action_kind IN ('net_pay','employee_tax','retirement_deferral','other_deduction') THEN lines:=lines||jsonb_build_array(jsonb_build_object('account_id',x->'account_id','amount_cents',(-amount)::text));
     ELSIF action_kind='noncash_reclass' THEN
      IF NOT EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE l.id=(x->>'source_line_id')::uuid AND l.account_id=(x->>'offset_account_id')::uuid AND l.amount_cents>0 AND e.status='posted' AND e.entry_date<=run.pay_date AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=e.id)) THEN RAISE EXCEPTION 'ACCT_NONCASH_SOURCE_REQUIRED';END IF;
      IF (SELECT sum((part.value->>'amount_cents')::numeric) FROM jsonb_array_elements(run.components) part(value) WHERE part.value->>'kind'='noncash_reclass' AND part.value->>'source_line_id'=x->>'source_line_id')+coalesce((SELECT sum((component.value->>'amount_cents')::bigint) FROM accounting.payroll_runs p CROSS JOIN LATERAL jsonb_array_elements(p.components) component(value) WHERE p.status='posted' AND component.value->>'kind'='noncash_reclass' AND component.value->>'source_line_id'=x->>'source_line_id'),0)>(SELECT amount_cents FROM accounting.journal_lines WHERE id=(x->>'source_line_id')::uuid) THEN RAISE EXCEPTION 'ACCT_NONCASH_CAPACITY';END IF;
      lines:=lines||jsonb_build_array(jsonb_build_object('account_id',x->'account_id','amount_cents',amount::text),jsonb_build_object('account_id',x->'offset_account_id','amount_cents',(-amount)::text));
     ELSIF action_kind IN ('employer_tax','employer_retirement','employer_benefit','provider_fee') THEN lines:=lines||jsonb_build_array(jsonb_build_object('account_id',x->'account_id','amount_cents',amount::text),jsonb_build_object('account_id',x->'offset_account_id','amount_cents',(-amount)::text));
     ELSE RAISE EXCEPTION 'ACCT_PAYROLL_UNSUPPORTED_COMPONENT';END IF;
    END LOOP;
    IF (SELECT coalesce(sum((value->>'amount_cents')::bigint),0) FROM jsonb_array_elements(run.components) WHERE value->>'kind' IN ('officer_wages','other_wages'))<>run.gross_cents OR (SELECT coalesce(sum((value->>'amount_cents')::bigint),0) FROM jsonb_array_elements(run.components) WHERE value->>'kind'='net_pay')<>run.net_cents THEN RAISE EXCEPTION 'ACCT_PAYROLL_TOTALS';END IF;
   ELSE RAISE EXCEPTION 'ACCT_PAYROLL_TEMPLATE';END IF;
   SELECT coalesce(jsonb_agg(value),'[]') INTO lines FROM jsonb_array_elements(lines) WHERE (value->>'amount_cents')::bigint<>0;
 IF jsonb_array_length(lines)<2 OR (SELECT sum((value->>'amount_cents')::numeric) FROM jsonb_array_elements(lines))<>0 THEN RAISE EXCEPTION 'ACCT_UNBALANCED';END IF;
 RETURN jsonb_build_object('ready',true,'issues','[]'::jsonb,'lines',lines,'totals',jsonb_build_object('gross_cents',run.gross_cents::text,'net_cents',run.net_cents::text,'employer_cents',run.employer_tax_cents::text,'deductions_cents',run.employee_withholding_cents::text,
 'officer_cents',(SELECT coalesce(sum((value->>'amount_cents')::numeric),0)::text FROM jsonb_array_elements(run.components) WHERE value->>'kind'='officer_wages'),'other_wages_cents',(SELECT coalesce(sum((value->>'amount_cents')::numeric),0)::text FROM jsonb_array_elements(run.components) WHERE value->>'kind'='other_wages'),'reimbursements_cents',(SELECT coalesce(sum((value->>'amount_cents')::numeric),0)::text FROM jsonb_array_elements(run.components) WHERE value->>'kind'='reimbursement')));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.prior_choice(previous jsonb, amount_cents bigint)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Which earlier treatment a new feed draft reuses, from prior_summary's recent entries (newest
 -- first). Only single-category ones count (a split's proportions may not fit a new purchase), and
 -- only when the latest is one. When they all agree, the latest is the answer. When they disagree,
 -- one description carries more than one kind of payment (Patriot sends net pay and payroll taxes
 -- under one description; the latest alone booked a tax debit as net pay, Oct 2026), so only the
 -- latest entry of the same amount counts, and only if its category is one of the two the
 -- description went to most recently: a vendor moved from one category to another is never pulled
 -- back by an old charge of the same amount. Otherwise none, and the draft waits for a person.
 WITH entries AS (
  SELECT t.ord, t.x->>'payee_id' AS payee_id, t.x->>'memo' AS memo, coalesce(t.x->'lines','[]'::jsonb) AS lines
  FROM jsonb_array_elements(coalesce($1->'entries','[]'::jsonb)) WITH ORDINALITY AS t(x, ord)
 ), singles AS (
  SELECT ord, payee_id, memo, lines->0->>'account_id' AS account_id, abs((lines->0->>'amount_cents')::bigint) AS cents
  FROM entries WHERE jsonb_array_length(lines)=1
 ), in_use AS (
  SELECT account_id FROM singles ORDER BY ord LIMIT 2
 )
 SELECT jsonb_build_object('account_id',s.account_id,'payee_id',s.payee_id,'memo',s.memo)
 FROM singles s
 WHERE EXISTS(SELECT 1 FROM singles WHERE ord=1)
  AND ((SELECT count(DISTINCT account_id) FROM singles)=1
   OR (s.cents=$2 AND s.account_id IN (SELECT account_id FROM in_use)))
 ORDER BY s.ord
 LIMIT 1
$function$
;

CREATE OR REPLACE FUNCTION accounting.prior_summary(key text, bank_account uuid, max_rows integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb;
BEGIN
 WITH matched AS (
  SELECT e.* FROM accounting.journal_entries e WHERE e.status='posted' AND e.descriptor_key=key AND e.transfer_group_id IS NULL
   AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries reversal WHERE reversal.reverses_entry_id=e.id)
   AND e.reverses_entry_id IS NULL AND EXISTS(SELECT 1 FROM accounting.journal_lines l WHERE l.entry_id=e.id AND l.account_id=bank_account)
 ), recent AS (SELECT * FROM matched ORDER BY entry_date DESC,created_at DESC,id LIMIT greatest(1,least(max_rows,100)))
 SELECT jsonb_build_object('count',(SELECT count(*) FROM matched),'last_date',(SELECT max(entry_date) FROM matched),
  'last_category',(SELECT l.account_id FROM recent e JOIN accounting.journal_lines l ON l.entry_id=e.id WHERE l.account_id<>bank_account ORDER BY e.entry_date DESC,e.created_at DESC,l.sort_order LIMIT 1),
  'payee_id',(SELECT payee_id FROM recent ORDER BY entry_date DESC,created_at DESC,id LIMIT 1),
  'memo',(SELECT memo FROM recent ORDER BY entry_date DESC,created_at DESC,id LIMIT 1),
  'entries',coalesce((SELECT jsonb_agg(jsonb_build_object('id',e.id,'memo',e.memo,'payee_id',e.payee_id,'entry_date',e.entry_date,
   'lines',(SELECT jsonb_agg(jsonb_build_object('account_id',l.account_id,'amount_cents',l.amount_cents::text,'memo',l.memo) ORDER BY l.sort_order) FROM accounting.journal_lines l WHERE l.entry_id=e.id AND l.account_id<>bank_account)) ORDER BY e.entry_date DESC,e.created_at DESC,e.id) FROM recent e),'[]')) INTO result;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.prior_treatment(descriptor_key text, bank_account_id uuid, max_rows integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN PERFORM accounting.require_owner(); RETURN accounting.prior_summary(descriptor_key,bank_account_id,max_rows); END $function$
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

CREATE OR REPLACE FUNCTION accounting.reconciliation_status(params jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE zone text; today date; selected uuid; result jsonb;
BEGIN
 PERFORM accounting.require_reader();
 IF jsonb_typeof(params) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER'; END IF;
 selected:=(params->>'account')::uuid;
 IF selected IS NOT NULL AND NOT EXISTS(SELECT 1 FROM accounting.accounts a WHERE a.id=selected AND a.subtype IN ('bank','card','cash')) THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
 zone:=coalesce((SELECT books_timezone FROM public.business_profile WHERE id=1),'America/Phoenix');
 today:=(now() AT TIME ZONE zone)::date;
 -- Ledger amounts are debit positive. Shown on each account's normal side: cash held positive, card debt owed positive.
 -- observed_balance_cents already carries the connection's balance sign (sync_server applies it), as the Accounts screen reads it.
 WITH money AS (
  SELECT a.id,a.name,a.code,a.subtype,b.id AS bank_id,b.institution,b.mask,b.observed_balance_cents AS observed,b.observed_at,
   (b.observed_at AT TIME ZONE zone)::date AS observed_day,b.connection_id,CASE WHEN a.subtype='card' THEN -1 ELSE 1 END AS sign,a.closed_on
  FROM accounting.accounts a LEFT JOIN accounting.bank_accounts b ON b.account_id=a.id AND NOT b.is_closed
  WHERE a.subtype IN ('bank','card','cash') AND (selected IS NULL OR a.id=selected) AND (NOT a.is_archived OR a.id=selected)
 ), live AS (
  SELECT l.account_id,e.entry_date,e.status,l.amount_cents FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id
  WHERE l.account_id IN (SELECT m.id FROM money m) AND (e.status='posted' OR (e.status='draft' AND (SELECT count(*)>=2 AND coalesce(sum(bl.amount_cents),0)=0 FROM accounting.journal_lines bl WHERE bl.entry_id=e.id)))
 ), measured AS (
  SELECT m.*,
   coalesce((SELECT sum(v.amount_cents) FROM live v WHERE v.account_id=m.id AND v.entry_date<=today),0) AS book,
   coalesce((SELECT sum(v.amount_cents) FROM live v WHERE v.account_id=m.id AND v.entry_date<=today AND v.status='posted'),0) AS book_posted,
   -- The gap compares the books on the day the bank reported, so an entry dated later never reads as a difference.
   coalesce((SELECT sum(v.amount_cents) FROM live v WHERE v.account_id=m.id AND v.entry_date<=m.observed_day),0) AS book_observed,
   c.name AS connection_name,c.status AS connection_status,c.last_success_at,c.last_error,
   c.id IS NOT NULL AND (c.status<>'active' OR coalesce(c.last_success_at,c.created_at)<now()-interval '24 hours') AS stale
  FROM money m LEFT JOIN accounting.bank_connections c ON c.id=m.connection_id
 )
 SELECT jsonb_build_object('as_of',today,'checked_at',now(),'revision',(SELECT financial_revision::text FROM accounting.settings WHERE id=1),
  'accounts',coalesce(jsonb_agg(jsonb_build_object(
   'account',jsonb_build_object('id',r.id,'name',r.name,'code',nullif(r.code,''),'kind',r.subtype,'institution',nullif(r.institution,''),'mask',nullif(r.mask,''),'closed_on',r.closed_on),
   'book_cents',(r.book*r.sign)::text,'book_posted_cents',(r.book_posted*r.sign)::text,
   'bank_cents',(r.observed*r.sign)::text,'bank_observed_at',r.observed_at,
   'gap_cents',((r.book_observed-r.observed)*r.sign)::text,
   'off_since',CASE WHEN r.observed IS NOT NULL AND r.book_observed<>r.observed THEN coalesce(accounting.balance_off_since(r.bank_id),r.observed_at) END,
   'pending_count',(SELECT count(*) FROM accounting.bank_transactions t WHERE t.bank_account_id=r.bank_id AND t.state='pending'),
   'unmatched',(SELECT jsonb_build_object('count',count(*),'amount_cents',coalesce(sum(t.amount_cents),0)::text,'oldest',min(t.posted_date)) FROM accounting.bank_transactions t WHERE t.bank_account_id=r.bank_id AND t.state='posted' AND t.review='unmatched'),
   'last_reconciled_through',(SELECT max(x.statement_end) FROM accounting.reconciliations x WHERE x.bank_account_id=r.bank_id AND x.status='completed'),
   'feed',CASE WHEN r.connection_id IS NULL THEN NULL ELSE jsonb_build_object('connection_id',r.connection_id,'connection',r.connection_name,'status',r.connection_status,'last_success_at',r.last_success_at,'last_error',nullif(r.last_error,''),'stale',r.stale) END,
   'status',CASE WHEN r.closed_on IS NOT NULL THEN 'closed' WHEN r.connection_id IS NULL THEN 'no_feed' WHEN r.stale THEN 'stale_feed' WHEN r.observed IS NOT NULL AND r.book_observed<>r.observed THEN 'gap' ELSE 'ok' END)
  ORDER BY r.subtype,r.code,r.name,r.id),'[]'::jsonb)) INTO result FROM measured r;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.record_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; a jsonb; payload jsonb; actor uuid:=auth.uid(); op uuid; kind text; identity text; action_name text; money_key text;
BEGIN
 b:=CASE WHEN TG_OP='INSERT' THEN NULL ELSE to_jsonb(OLD) END; a:=CASE WHEN TG_OP='DELETE' THEN NULL ELSE to_jsonb(NEW) END;
 IF TG_TABLE_NAME='settings' AND TG_OP='UPDATE' AND (b-'financial_revision')=(a-'financial_revision') THEN RETURN NULL; END IF;
 FOR money_key IN SELECT unnest(ARRAY['amount_cents','financial_revision','size_bytes','observed_balance_cents','gross_cents','net_cents','employee_withholding_cents','employer_tax_cents','difference_cents','opening_balance_cents','ending_balance_cents','total_cents']) LOOP
  IF b?money_key AND b->money_key<>'null'::jsonb THEN b:=jsonb_set(b,ARRAY[money_key],to_jsonb(b->>money_key)); END IF;
  IF a?money_key AND a->money_key<>'null'::jsonb THEN a:=jsonb_set(a,ARRAY[money_key],to_jsonb(a->>money_key)); END IF;
 END LOOP;
 IF TG_TABLE_NAME='bank_connections' THEN
  b:=b-ARRAY['access_url_encrypted','checkpoint','last_error']; a:=a-ARRAY['access_url_encrypted','checkpoint','last_error'];
 END IF;
 IF TG_TABLE_NAME='bank_transactions' THEN b:=b-'raw_payload'; a:=a-'raw_payload'; END IF;
 IF TG_TABLE_NAME='invoice_sources' THEN b:=b-ARRAY['api_key_encrypted','lease_run_id','lease_until']; a:=a-ARRAY['api_key_encrypted','lease_run_id','lease_until']; END IF;
 IF TG_TABLE_NAME='tax_links' THEN b:=b-ARRAY['inputs','results','forecast_inputs']; a:=a-ARRAY['inputs','results','forecast_inputs']; END IF;
 op:=coalesce(nullif(current_setting('accounting.operation_id',true),'')::uuid,gen_random_uuid());
 kind:=coalesce(nullif(current_setting('accounting.actor_kind',true),''),CASE WHEN actor IS NULL THEN 'system' ELSE 'owner' END);
 IF kind NOT IN ('owner','api') THEN actor:=NULL; END IF;
 payload:=coalesce(a,b); identity:=coalesce(payload->>'id',payload->>'month',payload->>'idempotency_key','1');
 action_name:=coalesce(nullif(current_setting('accounting.action',true),''),lower(TG_OP));
 INSERT INTO accounting.audit_log(actor_user_id,actor_kind,operation_id,table_name,row_id,action,before,after,reason)
 VALUES(actor,kind,op,TG_TABLE_NAME,CASE WHEN identity ~ '^[0-9a-f-]{36}$' THEN identity::uuid ELSE md5(TG_TABLE_NAME||':'||identity)::uuid END,action_name,b,a,coalesce(nullif(current_setting('accounting.reason',true),''),payload->>'reason',''));
 IF TG_TABLE_NAME IN ('accounts','journal_entries','journal_lines','tax_mappings','tax_adjustments','payroll_runs','registers') THEN
  UPDATE accounting.settings SET financial_revision=financial_revision+1 WHERE id=1;
 END IF;
 RETURN NULL;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.recurring(params jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE zone text; as_of date; since date; result jsonb; min_count integer; start_at integer; page_size integer;
 wanted text:=coalesce(params->>'status','all'); working boolean:=coalesce(params->>'mode','posted')='working';
BEGIN
 PERFORM accounting.require_reader();
 IF jsonb_typeof(params) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER'; END IF;
 min_count:=coalesce((params->>'min_count')::integer,3); start_at:=coalesce((params->>'offset')::integer,0); page_size:=coalesce((params->>'limit')::integer,50);
 IF coalesce(params->>'mode','posted') NOT IN ('posted','working') OR wanted NOT IN ('all','active','stopped') OR min_count NOT BETWEEN 2 AND 100 OR start_at<0 OR page_size NOT BETWEEN 1 AND 100
  OR (params->>'contact' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM accounting.parties p WHERE p.id::text=params->>'contact')) THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER'; END IF;
 zone:=coalesce((SELECT books_timezone FROM public.business_profile WHERE id=1),'America/Phoenix');
 as_of:=coalesce((params->>'as_of')::date,(now() AT TIME ZONE zone)::date);
 -- 37 months back by default: enough for three charges of a yearly renewal.
 since:=coalesce((params->>'from')::date,(as_of-interval '37 months')::date);
 IF since>as_of THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE'; END IF;
 WITH charges AS (
  -- Money out on exactly one bank, card or cash line, paying at least one expense account. Transfers, card payments
  -- and reversed pairs never count. The series is the contact, or the bank description when there is none.
  SELECT e.id,e.entry_date,e.payee_id,nullif(btrim(e.descriptor_key),'') AS descriptor,-m.bank_amount AS amount,m.bank_account,m.category
  FROM accounting.journal_entries e CROSS JOIN LATERAL (
   SELECT count(*) FILTER(WHERE a.subtype IN ('bank','card','cash')) AS bank_count,sum(l.amount_cents) FILTER(WHERE a.subtype IN ('bank','card','cash')) AS bank_amount,
    (min(l.account_id::text) FILTER(WHERE a.subtype IN ('bank','card','cash')))::uuid AS bank_account,
    (array_agg(l.account_id ORDER BY l.amount_cents DESC,l.id) FILTER(WHERE a.type='expense'))[1] AS category,
    count(*) AS line_count,coalesce(sum(l.amount_cents),0) AS balance
   FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id) m
  WHERE e.entry_date BETWEEN since AND as_of AND (e.status='posted' OR (working AND e.status='draft' AND m.line_count>=2 AND m.balance=0))
   AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)
   AND e.transfer_group_id IS NULL AND e.pair_entry_id IS NULL AND e.kind<>'transfer'
   AND m.bank_count=1 AND m.bank_amount<0 AND m.category IS NOT NULL
   AND (e.payee_id IS NOT NULL OR nullif(btrim(e.descriptor_key),'') IS NOT NULL)
   AND (params->>'contact' IS NULL OR e.payee_id::text=params->>'contact')
 ), occurrences AS (
  -- Two charges in one series on the same day are one payment.
  SELECT coalesce('c:'||c.payee_id::text,'d:'||c.descriptor) AS series,c.entry_date,sum(c.amount) AS amount,
   (array_agg(c.bank_account ORDER BY c.amount DESC,c.id))[1] AS bank_account,(array_agg(c.category ORDER BY c.amount DESC,c.id))[1] AS category,
   (array_agg(c.descriptor ORDER BY c.amount DESC,c.id) FILTER(WHERE c.descriptor IS NOT NULL))[1] AS descriptor,(array_agg(c.payee_id) FILTER(WHERE c.payee_id IS NOT NULL))[1] AS payee_id
  FROM charges c GROUP BY 1,2
 ), ordered AS (
  SELECT o.*,o.entry_date-lag(o.entry_date) OVER w AS gap,lag(o.amount) OVER w AS previous
  FROM occurrences o WINDOW w AS (PARTITION BY o.series ORDER BY o.entry_date)
 ), series AS (
  SELECT o.series,count(*) AS occurrences,min(o.entry_date) AS first_date,max(o.entry_date) AS last_date,
   percentile_cont(0.5) WITHIN GROUP (ORDER BY o.gap) AS median_gap,array_agg(o.gap) FILTER(WHERE o.gap IS NOT NULL) AS gaps,round(avg(o.amount)) AS average,
   (array_agg(o.amount ORDER BY o.entry_date DESC))[1] AS last_amount,(array_agg(o.amount ORDER BY o.entry_date DESC))[2] AS previous_amount,
   -- The latest occurrence whose amount differs from the one before it.
   (array_agg(jsonb_build_object('on',o.entry_date,'from_cents',o.previous::text,'to_cents',o.amount::text) ORDER BY o.entry_date DESC) FILTER(WHERE o.previous IS NOT NULL AND o.previous<>o.amount))[1] AS price_change,
   (array_agg(o.bank_account ORDER BY o.entry_date DESC))[1] AS bank_account,(array_agg(o.category ORDER BY o.entry_date DESC))[1] AS category,
   (array_agg(o.descriptor ORDER BY o.entry_date DESC) FILTER(WHERE o.descriptor IS NOT NULL))[1] AS descriptor,(array_agg(o.payee_id) FILTER(WHERE o.payee_id IS NOT NULL))[1] AS payee_id
  FROM ordered o GROUP BY o.series HAVING count(*)>=min_count
 ), classified AS (
  -- The cadence the median gap falls in, and at least 60% of the gaps must fit it too: a vendor bought from
  -- now and then is not a subscription. A series that fits no cadence is not listed.
  SELECT s.*,c.cadence,c.step,c.nominal,c.per_year FROM series s JOIN LATERAL (
   SELECT v.cadence,v.step,v.nominal,v.per_year FROM (VALUES ('weekly',interval '7 days',5,9,7,52),('monthly',interval '1 month',25,35,30,12),('quarterly',interval '3 months',80,100,91,4),('annual',interval '1 year',330,400,365,1))
    AS v(cadence,step,low,high,nominal,per_year)
   WHERE s.median_gap BETWEEN v.low AND v.high AND (SELECT (count(*) FILTER(WHERE g BETWEEN v.low AND v.high))::numeric/count(*) FROM unnest(s.gaps) AS g)>=0.6
  ) c ON true
 ), scored AS (
  -- Stopped once no charge has come for one and a half cadences.
  SELECT c.*,(c.last_date+c.step)::date AS next_expected,c.last_amount*c.per_year AS annual,
   CASE WHEN as_of-c.last_date>1.5*c.nominal THEN 'stopped' ELSE 'active' END AS status
  FROM classified c
 ), listed AS (
  SELECT s.*,row_number() OVER (ORDER BY s.status='stopped',s.annual DESC,s.last_date DESC,s.series) AS position FROM scored s WHERE wanted='all' OR s.status=wanted
 )
 SELECT jsonb_build_object('as_of',as_of,'from',since,'min_count',min_count,'book_mode',CASE WHEN working THEN 'working' ELSE 'posted' END,'status',wanted,
  'total',(SELECT count(*) FROM listed),'offset',start_at,'limit',page_size,
  'totals',(SELECT jsonb_build_object('active',count(*) FILTER(WHERE s.status='active'),'stopped',count(*) FILTER(WHERE s.status='stopped'),
   'active_annual_cents',coalesce(sum(s.annual) FILTER(WHERE s.status='active'),0)::text,'active_monthly_cents',round(coalesce(sum(s.annual) FILTER(WHERE s.status='active'),0)/12.0)::text) FROM scored s),
  'series',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'contact',CASE WHEN l.payee_id IS NULL THEN NULL ELSE jsonb_build_object('id',l.payee_id,'name',(SELECT p.name FROM accounting.parties p WHERE p.id=l.payee_id)) END,
    'descriptor_key',l.descriptor,'category',(SELECT a.name FROM accounting.accounts a WHERE a.id=l.category),'bank_account',(SELECT a.name FROM accounting.accounts a WHERE a.id=l.bank_account),
    'cadence',l.cadence,'count',l.occurrences,'first_date',l.first_date,'last_date',l.last_date,'next_expected',l.next_expected,'status',l.status,
    'last_cents',l.last_amount::text,'previous_cents',l.previous_amount::text,'average_cents',l.average::text,'price_change',l.price_change,'annual_cents',l.annual::text) ORDER BY l.position)
   FROM listed l WHERE l.position>start_at AND l.position<=start_at+page_size),'[]'::jsonb),
  'revision',(SELECT financial_revision::text FROM accounting.settings WHERE id=1)) INTO result;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.register_command(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE t text:=c->>'type';key uuid:=coalesce((c->>'id')::uuid,gen_random_uuid());actor uuid:=accounting.require_owner();run accounting.payroll_runs;reg accounting.registers;
 body jsonb:=coalesce(c->'body',c);components jsonb;lines jsonb:='[]';result jsonb;x jsonb;config jsonb;v integer;gross bigint;net bigint;withheld bigint;employer bigint;bank uuid;wages uuid;taxes uuid;entry uuid;amount bigint;cost bigint;depreciation bigint;principal bigint;total bigint;action_kind text;mode text:=coalesce(c->>'template','cash');action_date date;candidate_count integer;source_id uuid;bank_line record;discarded jsonb;match_list jsonb;
BEGIN
 IF t='payroll.save' THEN
  SELECT * INTO run FROM accounting.payroll_runs WHERE id=key;
  IF (c->>'expected_version')::integer IS DISTINCT FROM coalesce(run.version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF run.status IS NOT NULL AND run.status<>'draft' THEN RAISE EXCEPTION 'ACCT_PAYROLL_IMMUTABLE';END IF;
  PERFORM accounting.require_open((body->>'pay_date')::date);
  components:=coalesce(body->'components','[]');gross:=coalesce(body->>'gross_cents',body->>'declared_gross_cents')::bigint;net:=coalesce(body->>'net_cents',body->>'declared_net_cents')::bigint;
  SELECT coalesce(sum((value->>'amount_cents')::bigint) FILTER(WHERE value->>'kind'='employee_tax'),0),coalesce(sum((value->>'amount_cents')::bigint) FILTER(WHERE value->>'kind'='employer_tax'),0) INTO withheld,employer FROM jsonb_array_elements(components);
  withheld:=coalesce((body->>'employee_withholding_cents')::bigint,withheld);employer:=coalesce((body->>'employer_tax_cents')::bigint,employer);
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(components) WHERE coalesce(value->>'amount_cents','')!~'^[0-9]+$' OR (value->>'amount_cents')::numeric>9223372036854775807) THEN RAISE EXCEPTION 'ACCT_INVALID_CENTS';END IF;
  INSERT INTO accounting.payroll_runs(id,provider_run_id,pay_date,period_start,period_end,gross_cents,net_cents,employee_withholding_cents,employer_tax_cents,components,document_id,ytd,created_by)
   VALUES(key,c->>'provider_run_id',(body->>'pay_date')::date,coalesce(body->>'period_start',body->>'period_from')::date,coalesce(body->>'period_end',body->>'period_to')::date,gross,net,withheld,employer,components,(c->>'document_id')::uuid,
    coalesce(c->'ytd',body->'ytd',jsonb_build_object('verified',false))||jsonb_build_object('run_employees',coalesce(body->'employees','[]')),actor)
   ON CONFLICT(id) DO UPDATE SET provider_run_id=excluded.provider_run_id,pay_date=excluded.pay_date,period_start=excluded.period_start,period_end=excluded.period_end,gross_cents=excluded.gross_cents,net_cents=excluded.net_cents,employee_withholding_cents=excluded.employee_withholding_cents,employer_tax_cents=excluded.employer_tax_cents,components=excluded.components,document_id=excluded.document_id,ytd=excluded.ytd RETURNING version INTO v;
 ELSIF t IN ('payroll.post','payroll.approve','payroll.void','payroll.discard') THEN
  SELECT * INTO run FROM accounting.payroll_runs WHERE id=key;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  IF run.version IS DISTINCT FROM (c->>'expected_version')::integer THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF t='payroll.discard' THEN
   IF run.status<>'draft' OR btrim(coalesce(c->>'reason',''))='' THEN RAISE EXCEPTION 'ACCT_PAYROLL_DISCARD';END IF;
   UPDATE accounting.payroll_runs SET status='void' WHERE id=key RETURNING version INTO v;
  ELSIF t='payroll.void' THEN
   IF run.status<>'posted' THEN RAISE EXCEPTION 'ACCT_PAYROLL_NOT_POSTED';END IF;
   result:=accounting.ledger_command(jsonb_build_object('type','entry.reverse','id',run.entry_id,'expected_version',(SELECT version FROM accounting.journal_entries WHERE id=run.entry_id),'entry_date',c->>'effective_date','reason',c->>'reason'));
   UPDATE accounting.payroll_runs SET status='void' WHERE id=key RETURNING version INTO v;
  ELSE
   result:=accounting.payroll_plan(c);lines:=result->'lines';bank:=(c->>'bank_account_id')::uuid;
   IF coalesce(c->>'mode','new')='historical' THEN
    entry:=(c->>'entry_id')::uuid;
    IF c?'entry_version' AND (c->>'entry_version')::integer IS DISTINCT FROM (SELECT version FROM accounting.journal_entries WHERE id=entry) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
    IF EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=entry) THEN RAISE EXCEPTION 'ACCT_REVERSED_ENTRY';END IF;
    IF NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE id=entry AND status='posted' AND entry_date=run.pay_date) OR
     (SELECT jsonb_agg(jsonb_build_array(account_id,amount_cents::text) ORDER BY account_id,amount_cents) FROM accounting.journal_lines WHERE entry_id=entry) IS DISTINCT FROM
     (SELECT jsonb_agg(jsonb_build_array((value->>'account_id')::uuid,((value->>'amount_cents')::bigint)::text) ORDER BY (value->>'account_id')::uuid,(value->>'amount_cents')::bigint) FROM jsonb_array_elements(lines)) THEN RAISE EXCEPTION 'ACCT_PAYROLL_JOURNAL_MISMATCH';END IF;
   ELSE
    result:=accounting.ledger_command(jsonb_build_object('type','draft.save','id',gen_random_uuid(),'expected_version',0,'entry_date',run.pay_date,'memo','Payroll '||run.provider_run_id,'kind','payroll','lines',lines));
    result:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',result->'id','expected_version',result->'version'));entry:=(result->>'id')::uuid;
   END IF;
   UPDATE accounting.payroll_runs SET status='posted',entry_id=entry WHERE id=key RETURNING version INTO v;
   INSERT INTO accounting.document_links(document_id,payroll_run_id,created_by) VALUES(run.document_id,key,actor) ON CONFLICT DO NOTHING;
   match_list:=coalesce(c->'bank_matches','[]');
   IF jsonb_array_length(match_list)=0 AND mode='cash' THEN
    FOR bank_line IN SELECT * FROM accounting.journal_lines WHERE entry_id=entry AND account_id=bank LOOP
     SELECT count(*),(array_agg(o.id ORDER BY o.id))[1] INTO candidate_count,source_id FROM accounting.bank_transactions o JOIN accounting.bank_accounts ba ON ba.id=o.bank_account_id
      WHERE ba.account_id=bank AND o.amount_cents=bank_line.amount_cents AND o.state='posted' AND o.review<>'excluded' AND abs(o.posted_date-run.pay_date)<=(SELECT transfer_window_days FROM accounting.settings)
      AND NOT EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE m.bank_transaction_id=o.id AND e.status='posted');
     IF candidate_count=1 THEN match_list:=match_list||jsonb_build_array(jsonb_build_object('bank_transaction_id',source_id,'sort_order',bank_line.sort_order,'amount_cents',abs(bank_line.amount_cents)::text));END IF;
    END LOOP;
   END IF;
   FOR x IN SELECT value FROM jsonb_array_elements(match_list) LOOP
    SELECT coalesce(jsonb_agg(d),'[]') INTO discarded FROM (
     SELECT DISTINCT jsonb_build_object('id',e.id,'expected_version',e.version) d FROM accounting.bank_matches m JOIN accounting.journal_lines l ON l.id=m.journal_line_id JOIN accounting.journal_entries e ON e.id=l.entry_id
     WHERE m.bank_transaction_id=(x->>'bank_transaction_id')::uuid AND e.status='draft' AND e.origin IN ('csv','simplefin')) q;
    PERFORM set_config('accounting.reason','Matched payroll register',true);
    PERFORM accounting.banking_command(jsonb_build_object('type','bank.match','id',gen_random_uuid(),'bank_transaction_id',x->'bank_transaction_id','reason','Matched payroll register','discard_drafts',discarded,
      'allocations',jsonb_build_array(jsonb_build_object('line_id',(SELECT id FROM accounting.journal_lines WHERE entry_id=entry AND sort_order=(x->>'sort_order')::integer),'amount_cents',x->'amount_cents'))));
   END LOOP;
  END IF;
 ELSIF t='register.save' THEN
  SELECT * INTO reg FROM accounting.registers WHERE id=key;
  IF (c->>'expected_version')::integer IS DISTINCT FROM coalesce(reg.version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  action_kind:=CASE WHEN c->>'kind'='asset' THEN 'fixed_asset' ELSE c->>'kind' END;
  IF NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(body->>'account_id')::uuid AND type=CASE action_kind WHEN 'fixed_asset' THEN 'asset' ELSE 'liability' END AND subtype=CASE action_kind WHEN 'fixed_asset' THEN 'fixed_asset' ELSE 'loan' END) THEN RAISE EXCEPTION 'ACCT_REGISTER_ACCOUNT_TYPE';END IF;
  IF action_kind='fixed_asset' AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=coalesce(body->>'contra_account_id',body->>'accumulated_account_id')::uuid AND type='asset' AND is_contra) THEN RAISE EXCEPTION 'ACCT_REGISTER_CONTRA_REQUIRED';END IF;
  config:=jsonb_strip_nulls(jsonb_build_object('kind','configuration','expense_account_id',body->'expense_account_id','fee_account_id',body->'fee_account_id','lender',body->'lender','document_id',c->'document_id'));
  INSERT INTO accounting.registers(id,kind,name,account_id,contra_account_id,started_on,amount_cents,in_service_on,method,schedule,notes)
   VALUES(key,action_kind,body->>'name',(body->>'account_id')::uuid,coalesce(body->>'contra_account_id',body->>'accumulated_account_id')::uuid,(body->>'started_on')::date,coalesce(body->>'amount_cents',body->>'initial_cents')::bigint,(body->>'in_service_on')::date,coalesce(body->>'method',''),jsonb_build_array(config)||coalesce(c->'schedule','[]'),coalesce(body->>'notes',body->>'terms',''))
   ON CONFLICT(id) DO UPDATE SET name=excluded.name,kind=excluded.kind,account_id=excluded.account_id,contra_account_id=excluded.contra_account_id,started_on=excluded.started_on,amount_cents=excluded.amount_cents,in_service_on=excluded.in_service_on,method=excluded.method,notes=excluded.notes,
    schedule=jsonb_build_array(config)||(SELECT coalesce(jsonb_agg(value),'[]') FROM jsonb_array_elements(accounting.registers.schedule) WHERE value->>'kind'<>'configuration') RETURNING version INTO v;
 ELSIF t IN ('register.post','register.void') THEN
  SELECT * INTO reg FROM accounting.registers WHERE id=(c->>'register_id')::uuid;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  IF reg.version IS DISTINCT FROM (c->>'expected_version')::integer THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF t='register.void' THEN
   SELECT value INTO x FROM jsonb_array_elements(reg.schedule) WHERE value->>'entry_id'=c->>'movement_id' OR value->>'id'=c->>'movement_id';
   entry:=coalesce(x->>'entry_id',c->>'movement_id')::uuid;
   IF NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE id=entry AND register_id=reg.id) THEN RAISE EXCEPTION 'ACCT_REGISTER_MOVEMENT_REQUIRED';END IF;
   result:=accounting.ledger_command(jsonb_build_object('type','entry.reverse','id',entry,'expected_version',(SELECT version FROM accounting.journal_entries WHERE id=entry),'entry_date',c->>'date','reason',c->>'reason'));
   UPDATE accounting.journal_entries SET register_id=reg.id WHERE id=(result->>'id')::uuid;
   UPDATE accounting.registers SET status='active',ended_on=NULL,schedule=(SELECT jsonb_agg(CASE WHEN value->>'entry_id'=entry::text THEN value||jsonb_build_object('void',result,'void_date',c->'date') ELSE value END) FROM jsonb_array_elements(schedule)) WHERE id=reg.id RETURNING version INTO v;
  ELSE
   result:=accounting.register_plan(reg.id,body);lines:=result->'lines';principal:=(result->'state'->>'principal_cents')::bigint;
   action_kind:=body->>'kind';action_date:=(body->>'date')::date;amount:=(body->>'amount_cents')::bigint;
   IF c->>'mode'='historical' THEN
    entry:=(c->>'entry_id')::uuid;
    IF c?'entry_version' AND (c->>'entry_version')::integer IS DISTINCT FROM (SELECT version FROM accounting.journal_entries WHERE id=entry) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
    IF EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=entry) THEN RAISE EXCEPTION 'ACCT_REVERSED_ENTRY';END IF;
    IF NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE id=entry AND status='posted' AND entry_date=action_date AND (register_id IS NULL OR register_id=reg.id)) OR
      (SELECT jsonb_agg(jsonb_build_array(account_id,amount_cents::text) ORDER BY account_id,amount_cents) FROM accounting.journal_lines WHERE entry_id=entry) IS DISTINCT FROM
      (SELECT jsonb_agg(jsonb_build_array((value->>'account_id')::uuid,((value->>'amount_cents')::bigint)::text) ORDER BY (value->>'account_id')::uuid,(value->>'amount_cents')::bigint) FROM jsonb_array_elements(lines)) THEN RAISE EXCEPTION 'ACCT_REGISTER_JOURNAL_MISMATCH';END IF;
    UPDATE accounting.journal_entries SET register_id=reg.id WHERE id=entry;
   ELSE
    result:=accounting.ledger_command(jsonb_build_object('type','draft.save','id',gen_random_uuid(),'expected_version',0,'entry_date',action_date,'memo',reg.name||': '||action_kind,'kind',CASE reg.kind WHEN 'fixed_asset' THEN 'asset' ELSE 'loan' END,'register_id',reg.id,'lines',lines));
    result:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',result->'id','expected_version',result->'version'));entry:=(result->>'id')::uuid;
   END IF;
   UPDATE accounting.registers SET schedule=schedule||jsonb_build_array(body||jsonb_build_object('id',key,'entry_id',entry)),status=CASE WHEN action_kind='disposal' THEN 'disposed' WHEN action_kind='payment' AND amount=principal THEN 'paid_off' ELSE status END,
    ended_on=CASE WHEN action_kind='disposal' OR (action_kind='payment' AND amount=principal) THEN action_date ELSE ended_on END WHERE id=reg.id RETURNING version INTO v;
   IF c->>'document_id' IS NOT NULL THEN INSERT INTO accounting.document_links(document_id,entry_id,created_by) VALUES((c->>'document_id')::uuid,entry,actor) ON CONFLICT DO NOTHING;END IF;
  END IF;
 ELSE RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND: %',t;
 END IF;
 RETURN jsonb_strip_nulls(jsonb_build_object('id',key,'version',v,'entry_id',entry));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.register_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE tracked accounting.registers;invalid boolean;
BEGIN
 IF TG_LEVEL='STATEMENT' THEN PERFORM accounting.write_lock();RETURN NULL;END IF;
 IF TG_OP='DELETE' THEN RAISE EXCEPTION 'ACCT_NO_HARD_DELETE';END IF;
 IF TG_TABLE_NAME='journal_entries' THEN
  -- Review metadata does not change register balances or reversal dependencies.
  IF TG_OP='UPDATE' AND (to_jsonb(NEW)-ARRAY['review_pending','version','updated_at'])=(to_jsonb(OLD)-ARRAY['review_pending','version','updated_at']) THEN RETURN NEW; END IF;
  IF TG_WHEN='AFTER' AND NEW.status='posted' AND NEW.register_id IS NOT NULL THEN
   SELECT * INTO tracked FROM accounting.registers WHERE id=NEW.register_id;
   WITH daily AS(SELECT e.entry_date,coalesce(sum(l.amount_cents) FILTER(WHERE l.account_id=tracked.account_id),0) cost,coalesce(sum(l.amount_cents) FILTER(WHERE l.account_id=tracked.contra_account_id),0) contra
    FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id WHERE e.register_id=tracked.id AND e.status='posted' GROUP BY e.entry_date),running AS(SELECT sum(cost) OVER(ORDER BY entry_date) cost,sum(contra) OVER(ORDER BY entry_date) contra FROM daily)
    SELECT coalesce(bool_or(CASE WHEN tracked.kind='loan' THEN cost>0 ELSE cost<0 OR contra>0 OR cost+contra<0 END),false) INTO invalid FROM running;
   IF invalid THEN RAISE EXCEPTION 'ACCT_REGISTER_NEGATIVE_BASIS';END IF;
  END IF;
  IF NEW.reverses_entry_id IS NOT NULL AND EXISTS(SELECT 1 FROM accounting.payroll_runs p CROSS JOIN LATERAL jsonb_array_elements(p.components) component(value) JOIN accounting.journal_lines l ON l.id=(component.value->>'source_line_id')::uuid WHERE p.status='posted' AND component.value->>'kind'='noncash_reclass' AND l.entry_id=NEW.reverses_entry_id) THEN RAISE EXCEPTION 'ACCT_NONCASH_DEPENDENCY';END IF;
  IF NEW.reverses_entry_id IS NOT NULL AND (SELECT count(*) FROM accounting.payroll_runs WHERE entry_id=NEW.reverses_entry_id AND status='posted')>1 THEN RAISE EXCEPTION 'ACCT_PAYROLL_ENTRY_SHARED';END IF;
  IF NEW.reverses_entry_id IS NOT NULL AND EXISTS(SELECT 1 FROM accounting.payroll_runs WHERE entry_id=NEW.reverses_entry_id AND status='posted') AND current_setting('accounting.action',true)<>'payroll.void' THEN RAISE EXCEPTION 'ACCT_PAYROLL_VOID_REQUIRED';END IF;
  RETURN NEW;
 END IF;
 IF TG_OP='UPDATE' THEN
  IF TG_TABLE_NAME='payroll_runs' THEN
   IF current_setting('accounting.action',true)='payroll.import.undo' AND OLD.status='posted' AND NEW.status='void'
    AND (to_jsonb(NEW)-ARRAY['status','version','updated_at','entry_id','provider_run_id','ytd'])=(to_jsonb(OLD)-ARRAY['status','version','updated_at','entry_id','provider_run_id','ytd']) THEN
    NEW.version:=OLD.version+1;NEW.updated_at:=now();RETURN NEW;
   END IF;
   IF OLD.status<>'draft' AND (to_jsonb(NEW)-ARRAY['status','version','updated_at']) IS DISTINCT FROM (to_jsonb(OLD)-ARRAY['status','version','updated_at']) THEN RAISE EXCEPTION 'ACCT_PAYROLL_IMMUTABLE';END IF;
   IF OLD.status='void' OR (OLD.status='posted' AND NEW.status<>'void') THEN RAISE EXCEPTION 'ACCT_PAYROLL_IMMUTABLE';END IF;
  ELSE
   IF (NEW.kind,NEW.account_id,NEW.contra_account_id,NEW.started_on,NEW.amount_cents) IS DISTINCT FROM (OLD.kind,OLD.account_id,OLD.contra_account_id,OLD.started_on,OLD.amount_cents) AND EXISTS(SELECT 1 FROM accounting.journal_entries WHERE register_id=OLD.id AND status='posted') THEN RAISE EXCEPTION 'ACCT_REGISTER_FINANCIAL_TERMS_FROZEN';END IF;
  END IF;
  NEW.version:=OLD.version+1;NEW.updated_at:=now();
 END IF;
 RETURN NEW;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.register_plan(requested_id uuid, body jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE reg accounting.registers;config jsonb;lines jsonb;action_kind text;action_date date;amount bigint;cost bigint;depreciation bigint;principal bigint;total bigint;
BEGIN
 PERFORM accounting.require_owner();SELECT * INTO reg FROM accounting.registers WHERE registers.id=requested_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
   action_kind:=body->>'kind';action_date:=(body->>'date')::date;amount:=(body->>'amount_cents')::bigint;
   IF reg.status<>'active' OR action_date<reg.started_on OR amount<0 THEN RAISE EXCEPTION 'ACCT_REGISTER_ACTION';END IF;
   IF body?'schedule_row_key' AND EXISTS(SELECT 1 FROM jsonb_array_elements(reg.schedule) WHERE value->>'schedule_row_key'=body->>'schedule_row_key' AND value->>'entry_id' IS NOT NULL AND NOT value?'void') THEN RAISE EXCEPTION 'ACCT_REGISTER_ALREADY_POSTED';END IF;
   SELECT value INTO config FROM jsonb_array_elements(reg.schedule) WHERE value->>'kind'='configuration';
   IF (action_kind='depreciation' OR (action_kind='payment' AND coalesce((body->>'interest_cents')::bigint,0)>0)) AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(config->>'expense_account_id')::uuid AND type='expense') THEN RAISE EXCEPTION 'ACCT_REGISTER_EXPENSE_ACCOUNT';END IF;
   IF action_kind='payment' AND coalesce((body->>'fee_cents')::bigint,0)>0 AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(config->>'fee_account_id')::uuid AND type='expense') THEN RAISE EXCEPTION 'ACCT_REGISTER_EXPENSE_ACCOUNT';END IF;
   SELECT coalesce(sum(l.amount_cents) FILTER(WHERE l.account_id=reg.account_id),0),-coalesce(sum(l.amount_cents) FILTER(WHERE l.account_id=reg.contra_account_id),0) INTO cost,depreciation FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id WHERE e.register_id=reg.id AND e.status='posted' AND e.entry_date<=action_date;
   principal:=-cost;
   IF reg.kind='fixed_asset' AND action_kind='acquisition' THEN
    IF cost<>0 OR amount<>reg.amount_cents THEN RAISE EXCEPTION 'ACCT_REGISTER_COST';END IF;
    lines:=jsonb_build_array(jsonb_build_object('account_id',reg.account_id,'amount_cents',amount::text),jsonb_build_object('account_id',body->'counter_account_id','amount_cents',(-amount)::text));
   ELSIF reg.kind='fixed_asset' AND action_kind='depreciation' THEN
    IF action_date<reg.in_service_on OR amount>cost-depreciation OR amount<=0 THEN RAISE EXCEPTION 'ACCT_DEPRECIATION_EXCEEDS_BASIS';END IF;
    lines:=jsonb_build_array(jsonb_build_object('account_id',config->'expense_account_id','amount_cents',amount::text),jsonb_build_object('account_id',reg.contra_account_id,'amount_cents',(-amount)::text));
   ELSIF reg.kind='fixed_asset' AND action_kind='disposal' THEN
    IF cost<=0 THEN RAISE EXCEPTION 'ACCT_REGISTER_COST';END IF;
    IF cost-depreciation-amount<>0 AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(body->>'gain_loss_account_id')::uuid AND type=CASE WHEN cost-depreciation-amount>0 THEN 'expense' ELSE 'income' END) THEN RAISE EXCEPTION 'ACCT_REGISTER_GAIN_LOSS_ACCOUNT';END IF;
    lines:=jsonb_build_array(jsonb_build_object('account_id',body->'counter_account_id','amount_cents',amount::text),jsonb_build_object('account_id',reg.contra_account_id,'amount_cents',depreciation::text),jsonb_build_object('account_id',reg.account_id,'amount_cents',(-cost)::text),jsonb_build_object('account_id',body->'gain_loss_account_id','amount_cents',(cost-depreciation-amount)::text));
   ELSIF reg.kind='loan' AND action_kind='draw' THEN
    lines:=jsonb_build_array(jsonb_build_object('account_id',body->'counter_account_id','amount_cents',amount::text),jsonb_build_object('account_id',reg.account_id,'amount_cents',(-amount)::text));
   ELSIF reg.kind='loan' AND action_kind='payment' THEN
    IF amount>principal OR amount<0 OR coalesce((body->>'interest_cents')::bigint,0)<0 OR coalesce((body->>'fee_cents')::bigint,0)<0 THEN RAISE EXCEPTION 'ACCT_LOAN_PAYMENT_EXCEEDS_PRINCIPAL';END IF;
    total:=amount+coalesce((body->>'interest_cents')::bigint,0)+coalesce((body->>'fee_cents')::bigint,0);
    lines:=jsonb_build_array(jsonb_build_object('account_id',reg.account_id,'amount_cents',amount::text),jsonb_build_object('account_id',config->'expense_account_id','amount_cents',coalesce(body->>'interest_cents','0')),jsonb_build_object('account_id',config->'fee_account_id','amount_cents',coalesce(body->>'fee_cents','0')),jsonb_build_object('account_id',body->'counter_account_id','amount_cents',(-total)::text));
   ELSE RAISE EXCEPTION 'ACCT_REGISTER_ACTION';END IF;
   SELECT jsonb_agg(value) INTO lines FROM jsonb_array_elements(lines) WHERE (value->>'amount_cents')::bigint<>0;
 RETURN jsonb_build_object('lines',coalesce(lines,'[]'),'cost_delta',CASE action_kind WHEN 'acquisition' THEN amount WHEN 'disposal' THEN -cost ELSE 0 END::text,
 'depreciation_delta',CASE action_kind WHEN 'depreciation' THEN amount WHEN 'disposal' THEN -depreciation ELSE 0 END::text,
 'principal_delta',CASE action_kind WHEN 'draw' THEN amount WHEN 'payment' THEN -amount ELSE 0 END::text,'gain_cents',CASE WHEN action_kind='disposal' THEN amount-cost+depreciation ELSE 0 END::text,
 'state',jsonb_build_object('cost_cents',CASE WHEN reg.kind='fixed_asset' THEN cost ELSE 0 END::text,'depreciation_cents',depreciation::text,'carrying_cents',CASE WHEN reg.kind='fixed_asset' THEN cost-depreciation ELSE 0 END::text,'principal_cents',CASE WHEN reg.kind='loan' THEN principal ELSE 0 END::text,'initialized',EXISTS(SELECT 1 FROM accounting.journal_entries WHERE register_id=reg.id AND status='posted' AND entry_date<=action_date),'disposed',reg.status='disposed' AND reg.ended_on<=action_date));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.registers(view jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb;detail jsonb;rows jsonb;cutoff date:=coalesce((view->>'date')::date,current_date);offset_rows integer:=coalesce((view->>'offset')::integer,0);total_count integer;
BEGIN
 PERFORM accounting.require_owner();
 IF view->>'view'='preview' THEN RETURN accounting.register_plan((view->>'id')::uuid,view->'body');END IF;
 SELECT count(*) INTO total_count FROM accounting.registers r WHERE (view->>'id' IS NULL OR r.id=(view->>'id')::uuid) AND (view->>'kind' IS NULL OR r.kind=CASE view->>'kind' WHEN 'asset' THEN 'fixed_asset' ELSE view->>'kind' END) AND (view->>'query' IS NULL OR r.name ILIKE '%'||(view->>'query')||'%');
 WITH scoped AS (SELECT * FROM accounting.registers r WHERE (view->>'id' IS NULL OR r.id=(view->>'id')::uuid) AND (view->>'kind' IS NULL OR r.kind=CASE view->>'kind' WHEN 'asset' THEN 'fixed_asset' ELSE view->>'kind' END) AND (view->>'query' IS NULL OR r.name ILIKE '%'||(view->>'query')||'%') ORDER BY name,id LIMIT 100 OFFSET offset_rows),
 shaped AS (SELECT r.*,coalesce((SELECT value FROM jsonb_array_elements(schedule) WHERE value->>'kind'='configuration'),'{}') config,
 coalesce((SELECT sum(l.amount_cents) FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id WHERE e.register_id=r.id AND e.status='posted' AND e.entry_date<=cutoff AND l.account_id=r.account_id),0) cost,
 -coalesce((SELECT sum(l.amount_cents) FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id WHERE e.register_id=r.id AND e.status='posted' AND e.entry_date<=cutoff AND l.account_id=r.contra_account_id),0) depreciation FROM scoped r)
 SELECT coalesce(jsonb_agg(to_jsonb(r)-ARRAY['cost','depreciation','config']||jsonb_build_object('kind',CASE r.kind WHEN 'fixed_asset' THEN 'asset' ELSE r.kind END,'amount_cents',amount_cents::text,'book_cents',cost::text,
 'body',jsonb_build_object('name',name,'started_on',started_on,'initial_cents',amount_cents::text,'account_id',account_id,'expense_account_id',config->'expense_account_id','terms',notes,'in_service_on',in_service_on,'accumulated_account_id',contra_account_id,'method',method,'lender',config->'lender','fee_account_id',config->'fee_account_id'),'document_id',config->'document_id',
 'state',jsonb_build_object('cost_cents',CASE WHEN r.kind='fixed_asset' THEN cost ELSE 0 END::text,'depreciation_cents',depreciation::text,'carrying_cents',CASE WHEN r.kind='fixed_asset' THEN cost-depreciation ELSE 0 END::text,'principal_cents',CASE WHEN r.kind='loan' THEN -cost ELSE 0 END::text,'initialized',EXISTS(SELECT 1 FROM accounting.journal_entries WHERE register_id=r.id AND status='posted' AND entry_date<=cutoff),'disposed',status='disposed' AND ended_on<=cutoff)) ORDER BY name,id),'[]') INTO rows FROM shaped r;
 IF view->>'view'='detail' THEN
  result:=rows->0;IF result IS NULL THEN RAISE EXCEPTION 'ACCT_NOT_FOUND';END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',e.id,'entry_id',e.id,'kind',coalesce(item->>'kind',e.kind),'effective_date',e.entry_date,'mode',CASE WHEN item IS NULL THEN 'historical' ELSE 'new' END,'body',item,'lines',(SELECT jsonb_agg(jsonb_build_object('account_id',l.account_id,'amount_cents',l.amount_cents::text)) FROM accounting.journal_lines l WHERE l.entry_id=e.id),'document_id',(SELECT document_id FROM accounting.document_links WHERE entry_id=e.id LIMIT 1),'reason',e.reason,'void',(SELECT jsonb_build_object('effective_date',re.entry_date,'reason',re.reason,'reversal_entry_id',re.id) FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)) ORDER BY e.entry_date DESC,e.id),'[]') INTO detail
   FROM accounting.journal_entries e LEFT JOIN LATERAL (SELECT value item FROM jsonb_array_elements(result->'schedule') WHERE value->>'entry_id'=e.id::text LIMIT 1) schedule_item ON true WHERE e.register_id=(view->>'id')::uuid AND e.status='posted' AND e.reverses_entry_id IS NULL AND e.entry_date<=cutoff;
  RETURN result||jsonb_build_object('as_of',cutoff,'offset',offset_rows,'record',jsonb_build_object('revision',result->'version','body',result->'body','document_id',result->'document_id','reason',result->>'notes','created_at',result->'updated_at'),'movements',detail,'movement_count',jsonb_array_length(detail),
   'revisions',(SELECT coalesce(jsonb_agg(jsonb_build_object('revision',a.after->'version','body',a.after,'document_id',a.after->'schedule'->0->'document_id','reason',a.reason,'created_at',a.at) ORDER BY a.at DESC),'[]') FROM accounting.audit_log a WHERE a.table_name='registers' AND a.row_id=(view->>'id')::uuid),'revision_count',(SELECT count(*) FROM accounting.audit_log a WHERE a.table_name='registers' AND a.row_id=(view->>'id')::uuid));
 END IF;
 RETURN jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'as_of',cutoff,'offset',offset_rows,'count',total_count,'rows',rows);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.report(kind text, params jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE start_date date:=coalesce((params->>'from')::date,date_trunc('year',coalesce((params->>'as_of')::date,current_date))::date);
 end_date date:=coalesce((params->>'as_of')::date,(params->>'to')::date,current_date);year_start date;compare_year_start date;compare_start date:=(params->>'compare_from')::date;compare_end date:=(params->>'compare_to')::date;
 accounts jsonb;totals jsonb;comparison jsonb;monthly jsonb;cash jsonb;quality jsonb;dimensions jsonb;result jsonb;basis text:=coalesce(params->>'basis','cash');bounds date[]:='{}';
BEGIN
 IF NOT (current_setting('role',true)='service_role' AND current_setting('accounting.actor_kind',true)='worker') THEN PERFORM accounting.require_reader();END IF;
 PERFORM accounting.report_validate(params);
 IF kind NOT IN ('profit_loss','balance_sheet','trial_balance','general_ledger','cash_movements','account_balances','summary','owner_activity','payee') THEN RAISE EXCEPTION 'ACCT_REPORT_KIND';END IF;
 IF start_date>end_date OR (compare_start IS NULL)<>(compare_end IS NULL) OR compare_start>compare_end THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE';END IF;
 year_start:=make_date(extract(year FROM end_date)::integer,(SELECT fiscal_year_start_month FROM public.business_profile WHERE id=1),1);
 IF year_start>end_date THEN year_start:=(year_start-interval '1 year')::date;END IF;
 IF compare_end IS NOT NULL THEN compare_year_start:=make_date(extract(year FROM compare_end)::integer,(SELECT fiscal_year_start_month FROM public.business_profile WHERE id=1),1);IF compare_year_start>compare_end THEN compare_year_start:=(compare_year_start-interval '1 year')::date;END IF;END IF;
 -- The accrual view's straight-line earnings split on every date a total below is cut at, so each sum is exact.
 IF basis='accrual' THEN
  bounds:=ARRAY[start_date-1,end_date,year_start-1]||CASE WHEN compare_end IS NULL THEN '{}'::date[] ELSE ARRAY[compare_start-1,compare_end,compare_year_start-1] END
   ||(SELECT coalesce(array_agg((d+interval '1 month - 1 day')::date),'{}') FROM generate_series(date_trunc('month',start_date),date_trunc('month',end_date),interval '1 month') d);
 END IF;
 WITH selected AS (
  SELECT s.entry_date,s.status,s.id,s.entry_id,s.account_id,s.amount_cents,s.line_memo memo,s.sort_order FROM accounting.report_source(params,bounds) s
 ), cancelled AS (
  -- An entry and its reversal both inside the period cancel line for line. The activity debits and credits leave
  -- both out, so a deleted or edited entry never reads as money both in and out (Nov 2026). Net movement is unchanged.
  SELECT o.id FROM accounting.journal_entries o JOIN accounting.journal_entries r ON r.reverses_entry_id=o.id
  WHERE o.status='posted' AND r.status='posted' AND o.entry_date BETWEEN start_date AND end_date AND r.entry_date BETWEEN start_date AND end_date
  UNION ALL
  SELECT r.id FROM accounting.journal_entries o JOIN accounting.journal_entries r ON r.reverses_entry_id=o.id
  WHERE o.status='posted' AND r.status='posted' AND o.entry_date BETWEEN start_date AND end_date AND r.entry_date BETWEEN start_date AND end_date
 ), rows AS (
 SELECT a.*,p.name parent_name,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date<start_date),0) opening,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN start_date AND end_date AND l.amount_cents>0),0) debit,
  -coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN start_date AND end_date AND l.amount_cents<0),0) credit,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN start_date AND end_date AND l.amount_cents>0 AND l.entry_id NOT IN (SELECT id FROM cancelled)),0) activity_debit,
  -coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN start_date AND end_date AND l.amount_cents<0 AND l.entry_id NOT IN (SELECT id FROM cancelled)),0) activity_credit,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN start_date AND end_date),0) movement,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date<=end_date),0) ending,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date<year_start),0) prior,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN year_start AND end_date),0) current_year,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN compare_start AND compare_end),0) compare_movement,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date<=compare_end),0) compare_ending,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date<compare_year_start),0) compare_prior,
  coalesce(sum(l.amount_cents) FILTER(WHERE l.entry_date BETWEEN compare_year_start AND compare_end),0) compare_year
 FROM accounting.accounts a LEFT JOIN accounting.accounts p ON p.id=a.parent_id LEFT JOIN selected l ON l.account_id=a.id
 WHERE (NOT params?'account_ids' OR a.id::text IN(SELECT jsonb_array_elements_text(params->'account_ids'))) AND (NOT params?'account_types' OR a.type IN(SELECT jsonb_array_elements_text(params->'account_types')))
 GROUP BY a.id,p.name
 )
 SELECT coalesce(jsonb_agg(to_jsonb(r)-ARRAY['opening','debit','credit','activity_debit','activity_credit','movement','ending','prior','current_year','compare_movement','compare_ending','compare_prior','compare_year']||jsonb_build_object(
  'code',coalesce(r.code,''),'account_type',r.type,'normal_side',CASE WHEN (r.type IN ('asset','expense'))<>r.is_contra THEN 'debit' ELSE 'credit' END,'parent_account_id',r.parent_id,'purpose',r.system_purpose,'cash_kind',CASE WHEN r.subtype IN ('bank','cash','card') THEN r.subtype ELSE 'none' END,
  'opening_cents',opening::text,'debit_cents',debit::text,'credit_cents',credit::text,'activity_debit_cents',activity_debit::text,'activity_credit_cents',activity_credit::text,'movement_cents',movement::text,'period_cents',movement::text,'ending_cents',ending::text,'prior_cents',prior::text,'year_cents',current_year::text,
  'compare_period_cents',compare_movement::text,'compare_ending_cents',compare_ending::text,'compare_prior_cents',compare_prior::text,'compare_year_cents',compare_year::text) ORDER BY r.code NULLS LAST,r.name,r.id),'[]') INTO accounts FROM rows r;
 WITH a AS(SELECT value r FROM jsonb_array_elements(accounts)),s AS(SELECT
  -coalesce(sum((r->>'period_cents')::numeric) FILTER(WHERE r->>'type'='income'),0) income,
  coalesce(sum((r->>'period_cents')::numeric) FILTER(WHERE r->>'type'='expense'),0) expense,
  coalesce(sum((r->>'period_cents')::numeric) FILTER(WHERE r->>'type'='expense' AND lower(r->>'subtype') IN ('cogs','cost_of_goods_sold','cost of goods sold','direct_costs')),0) cogs,
  coalesce(sum((r->>'ending_cents')::numeric) FILTER(WHERE r->>'type'='asset'),0) assets,
  -coalesce(sum((r->>'ending_cents')::numeric) FILTER(WHERE r->>'type'='liability'),0) liabilities,
  -coalesce(sum((r->>'ending_cents')::numeric) FILTER(WHERE r->>'type'='equity'),0) equity,
  -coalesce(sum((r->>'prior_cents')::numeric) FILTER(WHERE r->>'type' IN ('income','expense')),0) prior,
  -coalesce(sum((r->>'year_cents')::numeric) FILTER(WHERE r->>'type' IN ('income','expense')),0) current_year,
  coalesce(sum((r->>'opening_cents')::numeric) FILTER(WHERE r->>'subtype' IN ('bank','cash')),0) cash_opening,
  coalesce(sum((r->>'ending_cents')::numeric) FILTER(WHERE r->>'subtype' IN ('bank','cash')),0) cash_ending
 FROM a)
 SELECT jsonb_build_object('income_cents',income::text,'expense_cents',expense::text,'cogs_cents',cogs::text,'net_cents',(income-expense)::text,'assets_cents',assets::text,'liabilities_cents',liabilities::text,'equity_cents',equity::text,'prior_cents',prior::text,'year_cents',current_year::text,'difference_cents',(assets-liabilities-equity-prior-current_year)::text,'cash_opening_cents',cash_opening::text,'cash_ending_cents',cash_ending::text) INTO totals FROM s;
 IF kind='balance_sheet' AND NOT params ?| ARRAY['account_ids','account_types','payee'] AND (totals->>'difference_cents')::numeric<>0 THEN RAISE EXCEPTION 'ACCT_BALANCE_SHEET_UNBALANCED';END IF;
 IF compare_start IS NOT NULL THEN comparison:=accounting.report(kind,(params-ARRAY['compare_from','compare_to','as_of'])||jsonb_build_object('from',compare_start,'to',compare_end))->'totals';
 ELSE comparison:=(SELECT jsonb_object_agg(key,'0'::text) FROM jsonb_each(totals));END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',month,'income_cents',income::text,'expense_cents',expense::text,'net_cents',(income-expense)::text) ORDER BY month),'[]') INTO monthly FROM (
 SELECT d::date AS month,-coalesce(sum(l.amount_cents) FILTER(WHERE a.type='income' AND (NOT params?'account_ids' OR a.id::text IN(SELECT jsonb_array_elements_text(params->'account_ids'))) AND (NOT params?'account_types' OR a.type IN(SELECT jsonb_array_elements_text(params->'account_types')))),0) income,coalesce(sum(l.amount_cents) FILTER(WHERE a.type='expense' AND (NOT params?'account_ids' OR a.id::text IN(SELECT jsonb_array_elements_text(params->'account_ids'))) AND (NOT params?'account_types' OR a.type IN(SELECT jsonb_array_elements_text(params->'account_types')))),0) expense
 FROM generate_series(date_trunc('month',start_date),date_trunc('month',end_date),interval '1 month') d
 LEFT JOIN accounting.report_source(params,bounds) l ON l.entry_date>=d::date AND l.entry_date<(d+interval '1 month')::date AND l.entry_date BETWEEN start_date AND end_date
 LEFT JOIN accounting.accounts a ON a.id=l.account_id GROUP BY d) m;
 SELECT coalesce(jsonb_agg(jsonb_build_object('classification',classification,'amount_cents',cents::text,'line_count',n) ORDER BY classification),'[]') INTO cash FROM (SELECT classification,sum(amount_cents) cents,count(DISTINCT id) n FROM accounting.cash_lines(params||jsonb_build_object('from',start_date,'to',end_date)) GROUP BY classification) c;
 SELECT jsonb_build_object('draft_count',(SELECT count(*) FROM accounting.journal_entries WHERE status='draft' AND entry_date BETWEEN start_date AND end_date),
 'unbalanced_drafts',(SELECT count(*) FROM accounting.journal_entries e WHERE e.status='draft' AND e.entry_date BETWEEN start_date AND end_date AND (SELECT count(*)<2 OR coalesce(sum(amount_cents),0)<>0 FROM accounting.journal_lines WHERE entry_id=e.id)),
 'unclassified_cash_lines',0,'uncategorized_lines',(SELECT count(*) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id JOIN accounting.journal_entries e ON e.id=l.entry_id WHERE a.subtype='uncategorized' AND e.status='posted' AND e.entry_date BETWEEN start_date AND end_date),
 'reconciliations',(SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',b.account_id,'through',r.statement_end)),'[]') FROM accounting.reconciliations r JOIN accounting.bank_accounts b ON b.id=r.bank_account_id WHERE r.status='completed'),
 'feeds',(SELECT coalesce(jsonb_agg(jsonb_build_object('name',name,'last_success_at',last_success_at,'status',status)),'[]') FROM accounting.bank_connections)) INTO quality;
 IF basis='accrual' THEN quality:=quality||jsonb_build_object('accrual',accounting.accrual_summary(params,start_date,end_date,bounds));END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('kind','payee','id',party,'name',name,'income_cents',income::text,'expense_cents',expense::text,'compare_income_cents',compare_income::text,'compare_expense_cents',compare_expense::text)),'[]') INTO dimensions FROM (
 SELECT coalesce(l.payee_id::text,'unassigned') party,coalesce(p.name,'Unassigned') name,
 -coalesce(sum(l.amount_cents) FILTER(WHERE a.type='income' AND l.entry_date BETWEEN start_date AND end_date),0) income,coalesce(sum(l.amount_cents) FILTER(WHERE a.type='expense' AND l.entry_date BETWEEN start_date AND end_date),0) expense,
 -coalesce(sum(l.amount_cents) FILTER(WHERE a.type='income' AND l.entry_date BETWEEN compare_start AND compare_end),0) compare_income,coalesce(sum(l.amount_cents) FILTER(WHERE a.type='expense' AND l.entry_date BETWEEN compare_start AND compare_end),0) compare_expense
 FROM accounting.report_source(params,bounds||CASE WHEN compare_end IS NULL OR basis<>'accrual' THEN '{}'::date[] ELSE ARRAY[compare_start-1,compare_end] END) l JOIN accounting.accounts a ON a.id=l.account_id LEFT JOIN accounting.parties p ON p.id=l.payee_id
 WHERE (NOT params?'account_ids' OR a.id::text IN(SELECT jsonb_array_elements_text(params->'account_ids'))) AND (NOT params?'account_types' OR a.type IN(SELECT jsonb_array_elements_text(params->'account_types'))) AND (l.entry_date BETWEEN start_date AND end_date OR l.entry_date BETWEEN compare_start AND compare_end) GROUP BY l.payee_id,p.name) q;
 result:=jsonb_build_object('legal_name',(SELECT legal_name FROM public.business_profile WHERE id=1),'revision',(SELECT financial_revision::text FROM accounting.settings),'definition_version',1,'currency','USD','basis',basis,'generated_at',now(),
 'filter',(params-'as_of')||jsonb_build_object('from',start_date,'to',end_date,'mode',coalesce(params->>'mode','posted'),'offset',coalesce((params->>'offset')::integer,0)),'accounts',accounts,'rows',accounts,'totals',totals,'comparison',comparison,'monthly',monthly,'dimensions',dimensions,'cash',cash,'quality',quality);
 RETURN result||jsonb_build_object('income_cents',totals->'income_cents','expense_cents',totals->'expense_cents','net_income_cents',totals->'net_cents','cost_of_goods_sold_cents',totals->'cogs_cents',
 'gross_profit_cents',((totals->>'income_cents')::numeric-(totals->>'cogs_cents')::numeric)::text,'operating_expense_cents',((totals->>'expense_cents')::numeric-(totals->>'cogs_cents')::numeric)::text,
 'assets_cents',totals->'assets_cents','liabilities_cents',totals->'liabilities_cents','equity_cents',totals->'equity_cents','retained_cents',totals->'prior_cents','year_income_cents',totals->'year_cents',
 'equity_total_cents',((totals->>'equity_cents')::numeric+(totals->>'prior_cents')::numeric+(totals->>'year_cents')::numeric)::text,'balance_difference_cents',totals->'difference_cents','trial_balance_cents',totals->'difference_cents');
END $function$
;

CREATE OR REPLACE FUNCTION accounting.report_command(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE k uuid:=coalesce((c->>'id')::uuid,gen_random_uuid());t text:=c->>'type';p jsonb:=coalesce(c->'params',c->'filter',jsonb_build_object('from',c->>'from','to',c->>'to'));r jsonb;payload jsonb;kind text;detail jsonb;rows jsonb;offset_rows integer:=0;revision bigint;actor uuid:=accounting.require_owner();report_id text:=c->'options'->>'report_id';parts jsonb;item text;support jsonb:='[]';
BEGIN
 SELECT financial_revision INTO revision FROM accounting.settings;
 IF c->>'expected_revision' IS NOT NULL AND (c->>'expected_revision')::bigint<>revision THEN RAISE EXCEPTION 'ACCT_STALE_REPORT';END IF;
 IF t='report.books.capture' THEN p:=jsonb_build_object('from',make_date((c->>'year')::integer,1,1),'to',(c->>'through')::date,'mode','posted');END IF;
 IF t='report.capture' AND coalesce(report_id,'')<>'general-ledger' AND p ?| ARRAY['account_ids','account_types','cash_class'] THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
 kind:=coalesce(c->>'kind',CASE report_id WHEN 'profit-loss' THEN 'profit_loss' WHEN 'balance-sheet' THEN 'balance_sheet' WHEN 'trial-balance' THEN 'trial_balance' WHEN 'general-ledger' THEN 'general_ledger' WHEN 'cash-flow' THEN 'cash_movements' ELSE 'profit_loss' END);
 IF t='report.books.capture' THEN kind:='year_end_package';END IF;
 r:=accounting.report(CASE WHEN kind='year_end_package' THEN 'summary' ELSE kind END,p);
 p:=r->'filter';
 IF t='report.books.capture' AND extract(year FROM (p->>'to')::date)<>(c->>'year')::integer THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE';END IF;
 IF t IN ('report.capture','report.snapshot') THEN
  payload:=jsonb_build_object('type','detailed_report','export_definition',1,'data',r,'options',coalesce(c->'options',jsonb_build_object('report_id',replace(kind,'_','-'),'show_zero',false,'details',true)));
  IF kind='general_ledger' THEN detail:=accounting.report_lines('general_ledger',p||jsonb_build_object('offset',0,'limit',100000));IF (detail->>'total')::integer>100000 THEN RAISE EXCEPTION 'ACCT_EXPORT_TOO_LARGE';END IF;payload:=jsonb_set(payload,'{ledger}',detail->'rows');END IF;
 ELSIF t='report.books.capture' THEN
  detail:=accounting.report_lines('general_ledger',p||jsonb_build_object('offset',0,'limit',100000));IF (detail->>'total')::integer>100000 THEN RAISE EXCEPTION 'ACCT_EXPORT_TOO_LARGE';END IF;
  FOREACH item IN ARRAY ARRAY['payroll-register','contractor-worksheet','asset-register','loan-register','tax-workpapers'] LOOP
   support:=support||jsonb_build_array(accounting.support_report(p||jsonb_build_object('report_id',item,'offset',0,'limit',100000)));
  END LOOP;
  payload:=jsonb_build_object('type','books_package','export_definition',1,'year',(c->>'year')::integer,'through',c->>'through','core',r,'ledger',detail->'rows','ledger_count',detail->'total','support',support,'payroll',accounting.payroll(jsonb_build_object('year',(c->>'year')::integer,'through',c->>'through')),
  'review_items',accounting.books_package(jsonb_build_object('year',(c->>'year')::integer,'through',c->>'through'))->'review_items','notes',jsonb_build_array('This package contains posted books and retained source references. Payroll and tax support are review worksheets, not a completed tax return.'),
  'account_mappings',(SELECT coalesce(jsonb_agg(value||jsonb_build_object('profile',jsonb_build_object('account_id',value->'id','purpose',value->'purpose','cash_kind',value->'cash_kind','subtype',value->'subtype','parent_account_id',value->'parent_account_id'))),'[]') FROM jsonb_array_elements(r->'accounts')),
  'document_index',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'original_name',name,'content_hash',sha256,'mime_type',mime,'size_bytes',size_bytes::text,'state',CASE WHEN status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=documents.storage_path) THEN 'available' ELSE status END) ORDER BY uploaded_at,id),'[]') FROM accounting.documents));
 ELSIF t='report.support.capture' THEN
  kind:='year_end_package';
  payload:=jsonb_build_object('type','support_report','export_definition',1,'data',accounting.support_report(p||jsonb_build_object('report_id',c->'filter'->>'report_id','offset',0,'limit',100000)));
 ELSE RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND';END IF;
 IF c->>'document_id' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM accounting.documents d WHERE d.id=(c->>'document_id')::uuid AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.name=d.storage_path AND o.bucket_id='accounting-private')) THEN RAISE EXCEPTION 'ACCT_DOCUMENT_UNAVAILABLE';END IF;
 IF t='report.support.capture' AND jsonb_array_length(payload->'data'->'rows')<>(payload->'data'->>'count')::integer THEN RAISE EXCEPTION 'ACCT_EXPORT_TOO_LARGE';END IF;
 INSERT INTO accounting.report_snapshots(id,kind,params,from_date,to_date,financial_revision,data,document_id,created_by) VALUES(k,kind,p,(p->>'from')::date,(p->>'to')::date,revision,payload,(c->>'document_id')::uuid,actor);
 RETURN jsonb_build_object('id',k,'revision',revision::text);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.report_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 IF TG_OP<>'INSERT' THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_SNAPSHOT';END IF;
 RETURN NEW;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.report_lines(kind text, params jsonb, account uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE start_date date:=(params->>'from')::date;end_date date:=coalesce((params->>'as_of')::date,(params->>'to')::date);offset_rows integer:=coalesce((params->>'offset')::integer,0);limit_rows integer:=coalesce((params->>'limit')::integer,100);result jsonb;opening numeric;bounds date[]:='{}';
BEGIN
 PERFORM accounting.require_reader();
 PERFORM accounting.report_validate(params);
 IF start_date IS NULL OR end_date IS NULL OR start_date>end_date OR offset_rows<0 OR limit_rows NOT BETWEEN 1 AND 100000 THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE';END IF;
 IF report_lines.kind NOT IN ('general_ledger','profit_loss','balance_sheet','trial_balance','account_balances','cash_movements','owner_activity','summary','payee') THEN RAISE EXCEPTION 'ACCT_REPORT_KIND';END IF;
 IF account IS NOT NULL THEN params:=params||jsonb_build_object('account_ids',jsonb_build_array(account));END IF;
 params:=(params-'as_of')||jsonb_build_object('from',start_date,'to',end_date);
 -- Cash is cash on either basis; only the other ledgers read the accrual view's adjustments, split on the range edges and month ends.
 IF report_lines.kind='cash_movements' THEN params:=params-'basis';
 ELSIF params->>'basis'='accrual' THEN
  bounds:=ARRAY[start_date-1,end_date]||(SELECT coalesce(array_agg((d+interval '1 month - 1 day')::date),'{}') FROM generate_series(date_trunc('month',start_date),date_trunc('month',end_date),interval '1 month') d);
 END IF;
 WITH selected AS (
 SELECT s.id,s.entry_id,s.account_id,s.amount_cents,s.line_memo memo,s.sort_order,s.entry_date,s.entry_memo,s.status,s.origin,a.name account_name,a.type account_type
 FROM accounting.report_source(params,bounds) s JOIN accounting.accounts a ON a.id=s.account_id
 WHERE s.entry_date<=end_date
 AND (NOT params?'account_ids' OR a.id::text IN(SELECT jsonb_array_elements_text(params->'account_ids'))) AND (NOT params?'account_types' OR a.type IN(SELECT jsonb_array_elements_text(params->'account_types')))
 AND (report_lines.kind<>'owner_activity' OR a.type='equity') AND (report_lines.kind<>'profit_loss' OR a.type IN ('income','expense')) AND (report_lines.kind<>'cash_movements' OR a.subtype IN ('bank','cash'))
 ), scoped AS (
 SELECT s.id,s.entry_id,s.account_id,s.entry_date,s.entry_memo,s.memo,s.status,s.origin,s.account_name,s.account_type,s.sort_order,s.amount_cents::numeric amount_cents,NULL::text classification,0::bigint allocation_index FROM selected s WHERE report_lines.kind<>'cash_movements'
 UNION ALL SELECT s.id,s.entry_id,s.account_id,s.entry_date,s.entry_memo,s.memo,s.status,s.origin,s.account_name,s.account_type,s.sort_order,c.amount_cents,c.classification,c.allocation_index FROM selected s JOIN accounting.cash_lines(params||jsonb_build_object('from','1900-01-01')) c ON c.id=s.id WHERE report_lines.kind='cash_movements' AND (params->>'cash_class' IS NULL OR c.classification=params->>'cash_class')
 ), running AS (
 SELECT *,sum(amount_cents) OVER(PARTITION BY account_id ORDER BY entry_date,entry_id,sort_order,id,allocation_index ROWS UNBOUNDED PRECEDING) running_cents FROM scoped
 ), in_range AS(SELECT * FROM running WHERE entry_date>=start_date),paged AS(SELECT * FROM in_range ORDER BY entry_date,entry_id,sort_order,id,allocation_index LIMIT limit_rows OFFSET offset_rows)
 SELECT jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'total',(SELECT count(*) FROM in_range),'total_cents',(SELECT coalesce(sum(amount_cents),0)::text FROM in_range),
 'opening_cents',(SELECT coalesce(sum(amount_cents),0)::text FROM scoped WHERE entry_date<start_date),
 'rows',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'entry_id',entry_id,'entry_date',entry_date,'memo',entry_memo,'line_memo',memo,'account_id',account_id,'account_name',account_name,'account_type',account_type,'amount_cents',amount_cents::text,'running_cents',running_cents::text,'status',status,'primary_origin',origin,'classification',classification,'allocation_index',allocation_index,'allocation_source',CASE WHEN report_lines.kind='cash_movements' THEN 'derived' ELSE NULL END) ORDER BY entry_date,entry_id,sort_order,id,allocation_index),'[]') FROM paged)) INTO result;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.report_source(params jsonb, boundaries date[] DEFAULT '{}'::date[])
 RETURNS TABLE(id uuid, entry_id uuid, entry_date date, status text, origin text, entry_memo text, account_id uuid, amount_cents bigint, payee_id uuid, line_memo text, sort_order integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- The lines every report reads: the ledger (posted, or balanced drafts in working mode) and, on the accrual basis, the accrual view's
-- computed adjustments. Cash basis is the ledger exactly as before.
BEGIN
 RETURN QUERY SELECT l.id,e.id,e.entry_date,e.status,e.origin,e.memo,l.account_id,l.amount_cents,e.payee_id,l.memo,l.sort_order::integer
 FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id
 WHERE (e.status='posted' OR (params->>'mode'='working' AND e.status='draft' AND (SELECT count(*)>=2 AND coalesce(sum(bl.amount_cents),0)=0 FROM accounting.journal_lines bl WHERE bl.entry_id=e.id)))
  AND (params->>'payee' IS NULL OR (params->>'payee'='unassigned' AND e.payee_id IS NULL) OR e.payee_id::text=params->>'payee');
 IF coalesce(params->>'basis','cash')='accrual' THEN
  RETURN QUERY SELECT a.id,a.entry_id,a.entry_date,'posted'::text,'internal'::text,a.memo,a.account_id,a.amount_cents,a.payee_id,''::text,a.sort_order
  FROM accounting.accrual_lines(params,boundaries) a
  WHERE (params->>'payee' IS NULL OR (params->>'payee'='unassigned' AND a.payee_id IS NULL) OR a.payee_id::text=params->>'payee');
 END IF;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.report_validate(params jsonb)
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE ids jsonb;value text;
BEGIN
 IF jsonb_typeof(params) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
 IF coalesce(params->>'mode','posted') NOT IN ('posted','working') THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE';END IF;
 IF coalesce(params->>'basis','cash') NOT IN ('cash','accrual') THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
 IF params ?| ARRAY['customer','project','business_line'] THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
 IF params?'account_ids' THEN
  ids:=params->'account_ids';IF jsonb_typeof(ids) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
  IF jsonb_array_length(ids) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements_text(ids) x WHERE NOT EXISTS(SELECT 1 FROM accounting.accounts a WHERE a.id::text=x.value)) THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
 END IF;
 IF params?'account_types' THEN
  ids:=params->'account_types';IF jsonb_typeof(ids) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
  IF jsonb_array_length(ids) NOT BETWEEN 1 AND 5 OR EXISTS(SELECT 1 FROM jsonb_array_elements_text(ids) x WHERE x.value NOT IN ('asset','liability','equity','income','expense')) THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
 END IF;
 IF params?'payee' AND params->>'payee'<>'unassigned' AND NOT EXISTS(SELECT 1 FROM accounting.parties WHERE id::text=params->>'payee') THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
 IF params?'cash_class' AND params->>'cash_class' NOT IN ('operating','investing','financing','internal_transfer','unclassified') THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER';END IF;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.require_open(d date)
 RETURNS void
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 IF EXISTS(SELECT 1 FROM accounting.periods WHERE month=date_trunc('month',d)::date AND status='locked') THEN RAISE EXCEPTION 'ACCT_PERIOD_LOCKED'; END IF;
 IF EXISTS(SELECT 1 FROM accounting.periods WHERE month>date_trunc('month',d)::date AND status='locked') THEN RAISE EXCEPTION 'ACCT_LATER_PERIOD_LOCKED'; END IF;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.require_owner()
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE actor uuid:=auth.uid();
BEGIN
 IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
 -- A payroll-scoped key passes only inside public.api_accounting's support_report call, which makes the
 -- transaction read only before setting the flag, so this can never let the key write.
 IF NOT EXISTS(SELECT 1 FROM accounting.settings WHERE id=1 AND (owner_user_id=actor OR public.has_permission('accounting.manage') OR (current_setting('api.command',true)='drafts' AND accounting.api_key_allows(actor,'accounting.draft'))
  OR (current_setting('api.command',true)='payroll_read' AND current_setting('transaction_read_only')='on' AND accounting.api_key_allows(actor,'accounting.payroll')))) THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
 RETURN actor;
END $function$
;
CREATE OR REPLACE FUNCTION accounting.require_reader()
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE actor uuid:=auth.uid();
BEGIN
 IF actor IS NULL THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
 IF NOT EXISTS(SELECT 1 FROM accounting.settings WHERE id=1 AND (owner_user_id=actor OR public.has_permission('accounting.manage') OR accounting.api_key_allows(actor,'accounting.read') OR accounting.api_key_allows(actor,'accounting.draft')
  OR (current_setting('api.command',true)='payroll_read' AND current_setting('transaction_read_only')='on' AND accounting.api_key_allows(actor,'accounting.payroll')))) THEN RAISE EXCEPTION 'ACCT_FORBIDDEN'; END IF;
 RETURN actor;
END $function$
;
CREATE OR REPLACE FUNCTION accounting.revision()
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM accounting.require_reader();
 RETURN (SELECT financial_revision::text FROM accounting.settings WHERE id=1);
END $function$
;
CREATE OR REPLACE FUNCTION accounting.work_signal()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE since date; result jsonb;
BEGIN
 PERFORM accounting.require_reader();
 since:=(now() AT TIME ZONE coalesce((SELECT books_timezone FROM public.business_profile WHERE id=1),'America/Phoenix'))::date-30;
 WITH queue AS (
  -- Drafts the agent can act on, by the rules of the API's transactions (presentTransaction); a money line is a bank, cash or card account.
  SELECT e.id,e.created_at FROM accounting.journal_entries e CROSS JOIN LATERAL (
   SELECT count(*) AS line_count,count(*) FILTER(WHERE a.subtype IN ('bank','cash','card')) AS bank_count,
    count(DISTINCT l.account_id) FILTER(WHERE a.subtype IN ('bank','cash','card')) AS bank_accounts,
    coalesce(sum(l.amount_cents),0) AS total,coalesce(bool_or(l.amount_cents=0),false) AS zero_line,
    coalesce(bool_or(a.system_purpose IN ('uncategorized_income','uncategorized_expense','opening_balance_equity')),false) AS suspense
   FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id) m
  WHERE e.status='draft' AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)
   AND e.transfer_group_id IS NULL AND e.pair_entry_id IS NULL AND NOT (m.bank_accounts>1 AND m.bank_count=m.line_count)
   AND (m.line_count<2 OR m.zero_line OR m.total<>0 OR m.suspense)
 ), blank AS (
  -- Recent transactions without a contact: a register search with contact=none, transfers=exclude and from=since.
  SELECT e.id FROM accounting.journal_entries e CROSS JOIN LATERAL (
   SELECT count(*) AS line_count,count(*) FILTER(WHERE a.subtype IN ('bank','cash','card')) AS bank_count,
    count(DISTINCT l.account_id) FILTER(WHERE a.subtype IN ('bank','cash','card')) AS bank_accounts
   FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id) m
  WHERE e.entry_date>=since AND e.payee_id IS NULL AND e.status<>'discarded' AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)
   AND e.transfer_group_id IS NULL AND e.pair_entry_id IS NULL AND NOT (m.bank_accounts>1 AND m.bank_count=m.line_count)
 )
 SELECT jsonb_build_object(
  'actionable_drafts',(SELECT jsonb_build_object('count',count(*),'fingerprint',left(md5(coalesce(string_agg(q.id::text,',' ORDER BY q.id),'')),16),
   'newest_at',to_char(max(q.created_at) AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')) FROM queue q),
  'contacts_needed',jsonb_build_object('count',(SELECT count(*) FROM blank),'since',since)) INTO result;
 RETURN result;
END $function$
;
CREATE OR REPLACE FUNCTION accounting.api_key_allows(actor uuid, scope text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 RETURN current_setting('accounting.actor_kind',true)='api' AND public.has_permission(scope) AND EXISTS(SELECT 1 FROM public.api_keys k JOIN public.team_members m ON m.id=k.team_member_id WHERE k.id::text=current_setting('api.key_id',true) AND m.auth_user_id=actor AND m.status='active' AND k.revoked_at IS NULL AND k.disabled_at IS NULL AND (k.expires_at IS NULL OR k.expires_at>now()) AND scope=ANY(k.scopes));
END $function$
;
CREATE OR REPLACE FUNCTION accounting.payees_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM accounting.require_reader();
 -- Each contact's live entries as the register lists them (not discarded, not part of a reversed pair): first and
 -- last date, and money in and out on each entry's one bank, card or cash line, as the register's totals add them.
 RETURN (WITH money AS (
  SELECT e.id,e.payee_id,e.entry_date,CASE WHEN count(*) FILTER(WHERE a.subtype IN ('bank','cash','card'))=1 THEN sum(l.amount_cents) FILTER(WHERE a.subtype IN ('bank','cash','card')) END bank_amount
  FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id JOIN accounting.accounts a ON a.id=l.account_id
  WHERE e.payee_id IS NOT NULL AND e.status<>'discarded' AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)
  GROUP BY e.id,e.payee_id,e.entry_date
 ), seen AS (
  SELECT payee_id,min(entry_date) first_date,max(entry_date) last_date,coalesce(sum(bank_amount) FILTER(WHERE bank_amount>0),0) in_cents,-coalesce(sum(bank_amount) FILTER(WHERE bank_amount<0),0) out_cents FROM money GROUP BY payee_id
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'roles',to_jsonb(p.roles),'email',p.email,'phone',p.phone,'website',p.website,'notes',p.notes,
  'default_account_id',p.default_account_id,'review_status',p.review_status,'suggested_by_name',(SELECT m.name FROM public.team_members m WHERE m.id=p.suggested_by),
  'is_archived',p.is_archived,'version',p.version,'transaction_count',(SELECT count(*) FROM accounting.journal_entries e WHERE e.payee_id=p.id AND e.status<>'discarded'),'top_category',CASE WHEN t.account_id IS NULL THEN NULL ELSE jsonb_build_object('id',t.account_id,'name',t.account_name) END,
  'first_date',s.first_date,'last_date',s.last_date,'in_cents',coalesce(s.in_cents,0)::text,'out_cents',coalesce(s.out_cents,0)::text) ORDER BY lower(p.name),p.id),'[]'::jsonb)
  FROM accounting.parties p LEFT JOIN accounting.contact_top_categories() t ON t.party_id=p.id LEFT JOIN seen s ON s.payee_id=p.id);
END $function$
;
CREATE OR REPLACE FUNCTION accounting.rules_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM accounting.require_reader();
 RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.name,'priority',r.priority,'enabled',r.enabled,'auto_post',r.auto_post,'conditions',r.conditions,'actions',r.actions,'version',r.version,
  'review_status',r.review_status,'suggested_by',r.suggested_by,'suggested_by_name',(SELECT m.name FROM public.team_members m WHERE m.id=r.suggested_by)) ORDER BY r.priority,r.name,r.id),'[]'::jsonb) FROM accounting.rules r);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.rule_evidence(rule uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r accounting.rules; pattern text; result jsonb;
BEGIN
 SELECT * INTO r FROM accounting.rules WHERE id=rule;
 IF NOT FOUND THEN RETURN NULL; END IF;
 pattern:=upper(regexp_replace(btrim(coalesce(r.conditions->>'description',(SELECT value#>>'{}' FROM jsonb_each(coalesce(r.conditions->'descriptor_key','{}')) LIMIT 1),'')),'\s+',' ','g'));
 -- What the rule matches in the books today, tested by the preview's own matcher on the live transactions whose text holds its pattern.
 SELECT jsonb_build_object('matches',count(*),'posted',count(*) FILTER(WHERE q.c->>'status'='posted'),
  'in_category',count(*) FILTER(WHERE r.actions?'account_id' AND EXISTS(SELECT 1 FROM jsonb_array_elements(q.c->'lines') l WHERE l->>'account_id'=r.actions->>'account_id')),
  'ready',count(*) FILTER(WHERE (q.c->>'eligible')::boolean)) INTO result
 FROM (SELECT accounting.rule_candidate(e.id,r.id) c FROM accounting.journal_entries e
  WHERE e.status<>'discarded' AND pattern<>'' AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries x WHERE x.reverses_entry_id=e.id)
   AND position(pattern IN upper(regexp_replace(coalesce(e.source_description,'')||' '||coalesce(e.memo,'')||' '||coalesce(e.descriptor_key,accounting.descriptor_key(e.memo),''),'\s+',' ','g')))>0) q
 WHERE q.c IS NOT NULL;
 -- The agent's own words when it proposed the rule, unless it gave none.
 RETURN result||jsonb_build_object('note',(SELECT nullif(nullif(btrim(a.reason),''),'Created through the API') FROM accounting.audit_log a WHERE a.table_name='rules' AND a.row_id=rule AND a.before IS NULL ORDER BY a.id LIMIT 1));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.rule_candidate(entry uuid, rule_filter uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE e accounting.journal_entries; bank accounting.journal_lines; r accounting.rules; descriptor text; mode text; pattern text;
 matches jsonb:='[]';winner jsonb;why text:='';alias_count integer;
BEGIN
 SELECT * INTO e FROM accounting.journal_entries WHERE id=entry;
 IF NOT FOUND OR e.status='discarded' THEN RETURN NULL; END IF;
 SELECT l.* INTO bank FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=entry AND a.subtype IN ('bank','cash','card');
 IF NOT FOUND OR (SELECT count(*) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=entry AND a.subtype IN ('bank','cash','card'))<>1 THEN RETURN NULL; END IF;
 FOR r IN SELECT * FROM accounting.rules WHERE (rule_filter IS NULL AND enabled) OR id=rule_filter ORDER BY priority,id LOOP
  descriptor:=upper(regexp_replace(btrim(CASE WHEN r.conditions?'description' THEN coalesce(e.source_description,e.memo) ELSE coalesce(e.descriptor_key,accounting.descriptor_key(e.memo)) END),'\s+',' ','g'));
  mode:=coalesce(r.conditions->>'description_mode',(SELECT key FROM jsonb_each(coalesce(r.conditions->'descriptor_key','{}')) LIMIT 1));
  pattern:=upper(regexp_replace(btrim(coalesce(r.conditions->>'description',r.conditions->'descriptor_key'->>mode)),'\s+',' ','g'));
  IF mode NOT IN ('exact','equals','prefix','contains') OR pattern IS NULL THEN CONTINUE; END IF;
  IF (mode IN ('exact','equals') AND descriptor<>pattern) OR (mode='prefix' AND left(descriptor,length(pattern))<>pattern) OR (mode='contains' AND position(pattern IN descriptor)=0) THEN CONTINUE; END IF;
  IF r.conditions->>'bank_account_id' IS NOT NULL AND (r.conditions->>'bank_account_id')::uuid<>bank.account_id THEN CONTINUE; END IF;
  IF r.conditions->>'direction' IN ('increase','in') AND bank.amount_cents<0 OR r.conditions->>'direction' IN ('decrease','out') AND bank.amount_cents>0 THEN CONTINUE; END IF;
  IF r.conditions->>'amount_min' IS NOT NULL AND abs(bank.amount_cents::numeric)<(r.conditions->>'amount_min')::numeric THEN CONTINUE; END IF;
  IF r.conditions->>'amount_max' IS NOT NULL AND abs(bank.amount_cents::numeric)>(r.conditions->>'amount_max')::numeric THEN CONTINUE; END IF;
  IF r.conditions->>'payee_id' IS NOT NULL AND e.payee_id IS DISTINCT FROM (r.conditions->>'payee_id')::uuid THEN CONTINUE; END IF;
  matches:=matches||jsonb_build_array(to_jsonb(r)||jsonb_build_object('rule_id',r.id,
   'description_mode',CASE WHEN mode='equals' THEN 'exact' ELSE mode END,'description',pattern,
   'bank_account_id',r.conditions->'bank_account_id','direction',r.conditions->'direction',
   'min_cents',coalesce(r.conditions->>'amount_min','0'),'max_cents',coalesce(r.conditions->>'amount_max','9223372036854775807'),
   'match_payee_id',r.conditions->'payee_id','category_account_id',r.actions->'account_id','assign_payee_id',r.actions->'payee_id',
   'category_name',coalesce((SELECT name FROM accounting.accounts WHERE id=(r.actions->>'account_id')::uuid),'Split categories'),'reason',''));
 END LOOP;
 IF jsonb_array_length(matches)=0 THEN RETURN NULL; END IF;
 winner:=matches->0;
 descriptor:=upper(regexp_replace(btrim(coalesce(e.source_description,e.memo)),'\s+',' ','g'));
 SELECT count(DISTINCT party_id) INTO alias_count FROM accounting.payee_aliases a WHERE enabled AND
  ((match_kind='key' AND a.pattern=e.descriptor_key) OR (match_kind='exact' AND upper(a.pattern)=descriptor) OR (match_kind='prefix' AND left(descriptor,length(a.pattern))=upper(a.pattern)));
 IF e.status='posted' THEN why:='Posted history is preview only';
 ELSIF NOT EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=entry AND a.system_purpose IN ('uncategorized_income','uncategorized_expense')) THEN why:='Category already reviewed';
 ELSIF alias_count>1 THEN why:='Conflicting payee aliases';
 ELSIF (SELECT count(*) FROM jsonb_array_elements(matches) m WHERE m->>'priority'=winner->>'priority')>1 THEN why:='Rules share the winning priority';
 -- A category archived after the rule was saved: the draft waits for a person instead of failing the sync (Nov 2026).
 ELSIF EXISTS(SELECT 1 FROM accounting.accounts a WHERE a.is_archived AND (a.id::text=winner->'actions'->>'account_id'
  OR a.id::text IN (SELECT s->>'account_id' FROM jsonb_array_elements(coalesce(winner->'actions'->'splits','[]')) s))) THEN why:='The rule''s category is archived'; END IF;
 RETURN winner||jsonb_build_object('id',e.id,'version',e.version,'entry_id',entry,'entry_version',e.version,'rule_id',winner->'id','rule_version',winner->'version',
  'entry_date',e.entry_date,'memo',e.memo,'status',e.status,'payee_id',e.payee_id,
  'aliases',jsonb_build_object('conflict',alias_count>1,'aliases',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',a.id,'name',p.name,'description',a.pattern)),'[]') FROM accounting.payee_aliases a JOIN accounting.parties p ON p.id=a.party_id WHERE a.enabled AND ((a.match_kind='key' AND a.pattern=e.descriptor_key) OR (a.match_kind='exact' AND upper(a.pattern)=descriptor) OR (a.match_kind='prefix' AND left(descriptor,length(a.pattern))=upper(a.pattern))))),
  'eligible',why='','reason',why,'winner',winner,'matches',matches,'bank_account_id',bank.account_id,'bank_amount_cents',bank.amount_cents::text,
  'lines',(SELECT jsonb_agg(jsonb_build_object('account_id',account_id,'amount_cents',amount_cents::text) ORDER BY sort_order) FROM accounting.journal_lines WHERE entry_id=entry));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.rules_preview(filter jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE result jsonb;
BEGIN
 PERFORM accounting.require_owner();
 SELECT coalesce(jsonb_agg(candidate ORDER BY entry_date,id),'[]') INTO result FROM (
 SELECT e.id,e.entry_date,accounting.rule_candidate(e.id,(filter->>'rule_id')::uuid) candidate FROM accounting.journal_entries e
 WHERE (filter->>'from' IS NULL OR e.entry_date>=(filter->>'from')::date) AND (filter->>'to' IS NULL OR e.entry_date<=(filter->>'to')::date)) q WHERE candidate IS NOT NULL;
 RETURN jsonb_build_object('revision',(SELECT financial_revision::text FROM accounting.settings),'total',jsonb_array_length(result),'rows',result);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.search_terms(query text)
 RETURNS TABLE(kind text, pattern text, cents bigint, op text)
 LANGUAGE sql
 IMMUTABLE STRICT SECURITY DEFINER
 SET search_path TO ''
AS $function$
 WITH raw AS (
  SELECT lower(btrim(coalesce(m.groups[1],m.groups[2]),' "')) term,m.ordinality
  FROM regexp_matches(left(query,200),'"([^"]*)"|(\S+)','g') WITH ORDINALITY m(groups,ordinality)
 ), terms AS (
  SELECT term,ordinality,substring(term FROM '^([<>]=?)') op,
   CASE WHEN term ~ '^([<>]=?|[-+])?\$?(\d{1,3}(,\d{3})+|\d{1,15})(\.\d{1,2})?$' THEN replace(regexp_replace(term,'^([<>]=?|[-+])?\$?',''),',','') END number
  FROM raw WHERE term<>'' AND ordinality<=12
 )
 SELECT CASE WHEN number IS NULL THEN 'text' WHEN op IS NOT NULL THEN 'compare' WHEN position('.' IN number)>0 THEN 'amount' ELSE 'dollars' END,
  CASE WHEN number IS NULL THEN replace(replace(replace(term,'\','\\'),'%','\%'),'_','\_') ELSE '(^|[^0-9])'||replace(number,'.','\.')||'([^0-9]|$)' END,
  CASE WHEN number IS NULL THEN NULL ELSE round(number::numeric*100)::bigint END,op
 FROM terms ORDER BY ordinality
$function$
;

CREATE OR REPLACE FUNCTION accounting.setup_status(year integer, cutoff date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE through_date date;
BEGIN
 PERFORM accounting.require_owner();
 IF year IS NULL OR year NOT BETWEEN 1900 AND 2100 THEN RAISE EXCEPTION 'ACCT_TAX_RANGE';END IF;
 through_date:=least(coalesce(cutoff,make_date(year,12,31)),(now() AT TIME ZONE (SELECT books_timezone FROM public.business_profile WHERE id=1))::date);
 IF extract(year FROM through_date)<>year THEN RAISE EXCEPTION 'ACCT_TAX_RANGE';END IF;
 RETURN jsonb_build_object('year',year,'through',through_date,'revision',(SELECT financial_revision::text FROM accounting.settings WHERE id=1),
  'primary_system',(SELECT primary_system FROM accounting.settings WHERE id=1),
  'acknowledged',(SELECT setup FROM accounting.settings WHERE id=1),
  'accounts_total',(SELECT count(*) FROM accounting.accounts),
  'missing_purposes',(SELECT coalesce(jsonb_agg(p ORDER BY p),'[]') FROM unnest(ARRAY['uncategorized_income','uncategorized_expense','transfers_in_transit']) p WHERE NOT EXISTS(SELECT 1 FROM accounting.accounts a WHERE a.system_purpose=p AND NOT a.is_archived)),
  'profile',(SELECT jsonb_build_object('legal_name',legal_name,'entity_type',entity_type,'classification',tax_classification,'since',tax_classification_since,'timezone',books_timezone,'history_start',earliest_history_date) FROM public.business_profile WHERE id=1),
  'unmapped_accounts',(SELECT count(DISTINCT account_id) FILTER(WHERE NOT mapping_current) FROM accounting.tax_lines(year,through_date)),
  'runs_without_register',(SELECT count(*) FROM accounting.payroll_runs p WHERE p.entry_id IS NOT NULL AND p.pay_date BETWEEN make_date(year,1,1) AND through_date AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=p.entry_id AND re.status='posted' AND re.entry_date<=through_date) AND NOT EXISTS(SELECT 1 FROM accounting.documents d WHERE d.id=p.document_id AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path))));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.snapshot_read(id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM accounting.require_owner();RETURN (SELECT jsonb_build_object('id',s.id,'revision',financial_revision::text,'created_at',created_at,'payload',data,'document_id',document_id) FROM accounting.report_snapshots s WHERE s.id=snapshot_read.id);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.support_report(params jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE report_id text:=params->>'report_id';start_date date:=(params->>'from')::date;end_date date:=(params->>'to')::date;rows jsonb;columns jsonb;total_cells jsonb;source jsonb;controls jsonb;notes jsonb:='[]';result jsonb;offset_rows integer:=coalesce((params->>'offset')::integer,0);limit_rows integer:=coalesce((params->>'limit')::integer,100);row_count integer;
BEGIN
 PERFORM accounting.require_owner();
 PERFORM accounting.report_validate(params);
 IF start_date IS NULL OR end_date IS NULL OR start_date>end_date OR offset_rows<0 OR limit_rows NOT BETWEEN 1 AND 100000 THEN RAISE EXCEPTION 'ACCT_REPORT_RANGE';END IF;
 IF report_id='payroll-register' THEN
  columns:='[{"label":"Pay date","numeric":false},{"label":"Provider run","numeric":false},{"label":"Gross wages","numeric":true},{"label":"Employee withholding","numeric":true},{"label":"Employer taxes","numeric":true},{"label":"Net pay","numeric":true}]';
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id,'run_id',p.id,'cells',jsonb_build_array(p.pay_date,p.provider_run_id,p.gross_cents::text,p.employee_withholding_cents::text,p.employer_tax_cents::text,p.net_cents::text)) ORDER BY pay_date,id),'[]'),
   jsonb_build_array('Total','',coalesce(sum(gross_cents),0)::text,coalesce(sum(employee_withholding_cents),0)::text,coalesce(sum(employer_tax_cents),0)::text,coalesce(sum(net_cents),0)::text) INTO rows,total_cells
  FROM accounting.payroll_runs p WHERE p.pay_date BETWEEN start_date AND end_date AND p.entry_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=p.entry_id AND re.status='posted' AND re.entry_date<=end_date);
  notes:=jsonb_build_array('Includes posted runs not reversed by the selected cutoff. A later void does not remove a run from an earlier report.');
 ELSIF report_id IN ('asset-register','loan-register') THEN
  columns:=CASE report_id WHEN 'asset-register' THEN '[{"label":"Asset","numeric":false},{"label":"Acquired","numeric":false},{"label":"Recorded cost","numeric":true},{"label":"Accumulated depreciation","numeric":true},{"label":"Carrying value","numeric":true}]'::jsonb ELSE '[{"label":"Loan","numeric":false},{"label":"Originated","numeric":false},{"label":"Principal balance","numeric":true}]'::jsonb END;
  WITH balances AS (
   SELECT r.id,r.kind,r.name,r.started_on,r.account_id,r.contra_account_id,coalesce(sum(l.amount_cents) FILTER(WHERE l.account_id=r.account_id),0) cost,-coalesce(sum(l.amount_cents) FILTER(WHERE l.account_id=r.contra_account_id),0) depreciation
   FROM accounting.registers r LEFT JOIN accounting.journal_entries e ON e.register_id=r.id AND e.status='posted' AND e.entry_date<=end_date LEFT JOIN accounting.journal_lines l ON l.entry_id=e.id
   WHERE r.started_on<=end_date AND r.kind=CASE report_id WHEN 'asset-register' THEN 'fixed_asset' ELSE 'loan' END GROUP BY r.id)
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'register_id',id,'register_kind',CASE kind WHEN 'fixed_asset' THEN 'asset' ELSE 'loan' END,'cells',CASE kind WHEN 'fixed_asset' THEN jsonb_build_array(name,started_on,cost::text,depreciation::text,(cost-depreciation)::text) ELSE jsonb_build_array(name,started_on,(-cost)::text) END) ORDER BY name,id),'[]'),
  CASE report_id WHEN 'asset-register' THEN jsonb_build_array('Total','',coalesce(sum(cost),0)::text,coalesce(sum(depreciation),0)::text,coalesce(sum(cost-depreciation),0)::text) ELSE jsonb_build_array('Total','',(-coalesce(sum(cost),0))::text) END INTO rows,total_cells FROM balances;
  WITH scoped AS (
   SELECT l.account_id,sum(l.amount_cents) register_amount FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id JOIN accounting.registers r ON r.id=e.register_id AND l.account_id IN(r.account_id,r.contra_account_id)
   WHERE e.status='posted' AND e.entry_date<=end_date AND r.kind=CASE report_id WHEN 'asset-register' THEN 'fixed_asset' ELSE 'loan' END GROUP BY l.account_id
  ), balances AS (
   SELECT a.id,a.name,coalesce(s.register_amount,0) register_amount,coalesce(sum(l.amount_cents) FILTER(WHERE e.id IS NOT NULL),0) book_amount
   FROM accounting.accounts a LEFT JOIN scoped s ON s.account_id=a.id LEFT JOIN accounting.journal_lines l ON l.account_id=a.id LEFT JOIN accounting.journal_entries e ON e.id=l.entry_id AND e.status='posted' AND e.entry_date<=end_date
   WHERE a.subtype=CASE report_id WHEN 'asset-register' THEN 'fixed_asset' ELSE 'loan' END OR (report_id='asset-register' AND a.subtype='accumulated_depreciation') GROUP BY a.id,s.register_amount)
  SELECT jsonb_build_object('rows',coalesce(jsonb_agg(jsonb_build_object('account_id',id,'name',name,'register_cents',register_amount::text,'book_cents',book_amount::text,'difference_cents',(book_amount-register_amount)::text) ORDER BY name,id),'[]'),'ready',coalesce(bool_and(register_amount=book_amount),true),'missing_documents',0) INTO controls FROM balances;
  notes:=jsonb_build_array('Balances include actual posted movements through the cutoff. Proposed schedule rows do not change the ledger.');
 ELSIF report_id='contractor-worksheet' THEN
  IF extract(year FROM start_date)<>extract(year FROM end_date) THEN RAISE EXCEPTION 'ACCT_TAX_RANGE';END IF;
  source:=accounting.contractor_report(extract(year FROM end_date)::integer);
  columns:='[{"label":"Payee","numeric":false},{"label":"Classification","numeric":false},{"label":"Documentation","numeric":false},{"label":"Cash paid net of refunds","numeric":true},{"label":"Card payments excluded","numeric":true}]';
  WITH paid AS (
   SELECT p.id,p.name,p.contractor_classification,p.documentation_status,-coalesce(sum(l.amount_cents) FILTER(WHERE a.subtype IN ('bank','cash')),0) cash,-coalesce(sum(l.amount_cents) FILTER(WHERE a.subtype='card'),0) card
   FROM accounting.parties p LEFT JOIN accounting.journal_entries e ON e.payee_id=p.id AND e.status='posted' AND e.entry_date BETWEEN start_date AND end_date LEFT JOIN accounting.journal_lines l ON l.entry_id=e.id LEFT JOIN accounting.accounts a ON a.id=l.account_id WHERE 'contractor'=ANY(p.roles) GROUP BY p.id)
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'contractor_party_id',id,'cells',jsonb_build_array(name,contractor_classification,documentation_status,cash::text,card::text)) ORDER BY name,id),'[]'),jsonb_build_array('Total','','',coalesce(sum(cash),0)::text,coalesce(sum(card),0)::text) INTO rows,total_cells FROM paid;
  notes:=jsonb_build_array('Annual reporting threshold in cents: '||(source->>'threshold_cents')||'. Owner classifications and exclusions require review; this worksheet does not file a return.');
 ELSIF report_id='tax-workpapers' THEN
  IF start_date<>make_date(extract(year FROM end_date)::integer,1,1) THEN RAISE EXCEPTION 'ACCT_TAX_RANGE';END IF;
  source:=accounting.tax_source(extract(year FROM end_date)::integer,end_date);
  columns:='[{"label":"Account or adjustment","numeric":false},{"label":"Treatment","numeric":false},{"label":"Book profit contribution","numeric":true},{"label":"Ordinary taxable contribution","numeric":true},{"label":"Book-to-tax difference","numeric":true}]';
  SELECT coalesce(jsonb_agg(row ORDER BY label,id),'[]') INTO rows FROM (
   SELECT value->>'name' label,value->>'account_id' id,jsonb_build_object('id',value->'account_id','tax_kind','account','tax_account_id',value->'account_id','cells',jsonb_build_array(value->>'name',coalesce(value->'mapping'->>'concept','Unmapped'),value->>'book_cents',value->>'ordinary_cents',((value->>'ordinary_cents')::numeric-(value->>'book_cents')::numeric)::text)) row FROM jsonb_array_elements(source->'accounts') WHERE (value->>'line_count')::integer>0
   UNION ALL SELECT value->>'reason',value->>'id',jsonb_build_object('id',value->'id','tax_kind','adjustment','cells',jsonb_build_array(value->>'reason',value->>'concept','0',CASE WHEN value->>'concept' IN ('stock_basis_opening','debt_basis_opening','interest','qualified_dividend','short_gain','long_gain','charity','tax_exempt') THEN '0' ELSE value->>'amount_cents' END,CASE WHEN value->>'concept' IN ('stock_basis_opening','debt_basis_opening','interest','qualified_dividend','short_gain','long_gain','charity','tax_exempt') THEN '0' ELSE value->>'amount_cents' END)) FROM jsonb_array_elements(source->'adjustments')) q;
  total_cells:=jsonb_build_array('Total','',source->>'book_profit_cents',source->>'adjusted_ordinary_cents',source->>'book_to_tax_cents');
  notes:=jsonb_build_array('Tax workpapers use year-to-date posted activity through the cutoff. Separately stated items and basis amounts are retained in the attached tax source.');
 ELSE RAISE EXCEPTION 'ACCT_REPORT_KIND';END IF;
 row_count:=jsonb_array_length(rows);
 result:=jsonb_build_object('definition_version',1,'report_id',report_id,'legal_name',(SELECT legal_name FROM public.business_profile WHERE id=1),'revision',(SELECT financial_revision::text FROM accounting.settings),'filter',params- 'limit','columns',columns,
 'rows',(SELECT coalesce(jsonb_agg(value ORDER BY ordinality),'[]') FROM jsonb_array_elements(rows) WITH ORDINALITY WHERE ordinality>offset_rows AND ordinality<=offset_rows+limit_rows),'count',row_count,'total_cells',total_cells,'notes',notes);
 IF controls IS NOT NULL THEN result:=result||jsonb_build_object('controls',controls);END IF;
 IF report_id='tax-workpapers' THEN result:=result||jsonb_build_object('tax_workpaper',source);END IF;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.sync_server(command jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE c accounting.bank_connections; ba accounting.bank_accounts; observation accounting.bank_transactions; a jsonb; tx jsonb; normalized jsonb;
 provider_key text; legacy text[]; legacy_key text; legacy_id text; discover_id uuid; new_checkpoint jsonb; discovered jsonb; due_list jsonb; zone text; run uuid:=coalesce((command->>'run_id')::uuid,gen_random_uuid());
 run_complete boolean:=coalesce((command->>'complete')::boolean,true);count_new integer:=0;count_pending integer:=0;count_drafts integer:=0;count_conflicts integer:=0; book_date date; amount bigint; existing_id uuid;
 candidate_id uuid; candidate_count integer; allocation bigint; draft jsonb; bank_line uuid; category uuid; account_complete boolean; balance_sign smallint; seen jsonb; blocked jsonb; conflicts_before integer; partial boolean:=coalesce((command->>'partial')::boolean,false); discovery_only boolean:=coalesce((command->>'discovery')::boolean,false);
BEGIN
 IF current_setting('role',true)<>'service_role' THEN RAISE EXCEPTION 'ACCT_WORKER_REQUIRED'; END IF;
 PERFORM accounting.write_lock();
 PERFORM set_config('accounting.operation_id',run::text,true);PERFORM set_config('accounting.actor_kind','worker',true);PERFORM set_config('accounting.action','sync',true);
 IF command->>'action'='due' THEN
  due_list:=coalesce((SELECT jsonb_agg(id ORDER BY next_sync_at NULLS FIRST,id) FROM accounting.bank_connections WHERE status='active' AND scheduled AND (next_sync_at IS NULL OR next_sync_at<=now()) AND (lease_until IS NULL OR lease_until<=now())),'[]');
  -- The heartbeat tells the Feeds screen a scheduler is really calling; sync on open never asks what is due.
  INSERT INTO accounting.feed_worker(id,last_tick_at,last_tick_due,source) VALUES(1,now(),jsonb_array_length(due_list),left(coalesce(command->>'source',''),40))
   ON CONFLICT (id) DO UPDATE SET last_tick_at=excluded.last_tick_at,last_tick_due=excluded.last_tick_due,source=excluded.source;
  RETURN due_list;
 END IF;
 SELECT * INTO c FROM accounting.bank_connections WHERE id=(command->>'id')::uuid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
 IF command->>'action' IN ('claim.send','claim.complete','claim.fail') THEN
  IF c.status<>'reconnect_required' OR c.checkpoint->'claim'->>'id' IS DISTINCT FROM command->>'claim_id' THEN RAISE EXCEPTION 'ACCT_FEED_CLAIM'; END IF;
  IF command->>'action'='claim.send' THEN
   IF c.checkpoint->'claim'->>'state'<>'prepared' THEN RAISE EXCEPTION 'ACCT_FEED_CLAIM'; END IF;
   UPDATE accounting.bank_connections SET checkpoint=jsonb_set(checkpoint,'{claim,state}','"sent"') WHERE id=c.id;
  ELSIF command->>'action'='claim.complete' THEN
   IF c.checkpoint->'claim'->>'state'<>'sent' OR length(coalesce(command->>'ciphertext',''))<20 THEN RAISE EXCEPTION 'ACCT_FEED_CLAIM'; END IF;
   UPDATE accounting.bank_connections SET access_url_encrypted=command->>'ciphertext',key_version=coalesce((command->>'key_version')::smallint,1),status='active',last_error='',checkpoint=jsonb_set(checkpoint,'{claim,state}','"completed"') WHERE id=c.id;
  ELSE
   IF c.checkpoint->'claim'->>'state'<>'sent' THEN RAISE EXCEPTION 'ACCT_FEED_CLAIM'; END IF;
   UPDATE accounting.bank_connections SET last_error=left(coalesce(command->>'error','Connection setup failed'),1000),checkpoint=jsonb_set(checkpoint,'{claim,state}','"failed"') WHERE id=c.id;
  END IF;
  RETURN jsonb_build_object('id',c.id);
 END IF;
 IF command->>'action'='lease' THEN
  IF c.status<>'active' OR (c.lease_until>now() AND c.lease_run_id<>run) THEN RETURN jsonb_build_object('id',c.id,'acquired',false); END IF;
  UPDATE accounting.bank_connections SET lease_run_id=run,lease_until=now()+interval '5 minutes',checkpoint=jsonb_set(checkpoint,ARRAY['sync_run'],CASE WHEN c.lease_run_id=run AND c.lease_until>now() THEN coalesce(checkpoint->'sync_run','{}') ELSE jsonb_build_object('seen','[]'::jsonb,'complete',true) END) WHERE id=c.id;
  RETURN jsonb_build_object('id',c.id,'acquired',true,'run_id',run,'access_url_encrypted',c.access_url_encrypted,'key_version',c.key_version,'checkpoint',c.checkpoint,'books_timezone',(SELECT books_timezone FROM public.business_profile WHERE id=1),
   'identities',coalesce((SELECT jsonb_agg(jsonb_build_object('id',b.id,'provider_connection_id',(b.provider_account_id::jsonb)->>0,'provider_account_id',(b.provider_account_id::jsonb)->>1,
    'history_start',extract(epoch FROM (coalesce(b.coverage_from,(SELECT earliest_history_date FROM public.business_profile WHERE id=1))::timestamp AT TIME ZONE (SELECT books_timezone FROM public.business_profile WHERE id=1)))::bigint::text,'checkpoint',c.checkpoint->>b.provider_account_id,'resume_floor',NULL)) FROM accounting.bank_accounts b WHERE b.connection_id=c.id AND NOT b.is_closed),'[]'));
 END IF;
 IF c.lease_run_id IS DISTINCT FROM run OR c.lease_until<=now() OR c.status<>'active' THEN RAISE EXCEPTION 'ACCT_STALE_LEASE'; END IF;
 IF command->>'action'='fail' THEN
  UPDATE accounting.bank_connections SET last_error=left(coalesce(command->>'error','Bank sync failed'),1000),
   status=CASE WHEN coalesce((command->>'reconnect_required')::boolean,false) THEN 'reconnect_required' ELSE status END,
   next_sync_at=now()+greatest(interval '1 hour',make_interval(secs=>least(coalesce((command->>'retry_seconds')::numeric,0),86400))),lease_run_id=NULL,lease_until=NULL WHERE id=c.id;
  RETURN jsonb_build_object('id',c.id,'status','error');
 END IF;
 IF command->>'action'<>'complete' OR jsonb_typeof(command->'accounts') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 zone:=(SELECT books_timezone FROM public.business_profile WHERE id=1);new_checkpoint:=c.checkpoint;
 discovered:=coalesce(c.checkpoint->'discovery','{}');seen:=coalesce(c.checkpoint->'sync_run'->'seen','[]');blocked:=coalesce(c.checkpoint->'sync_run'->'blocked','[]');
 run_complete:=run_complete AND coalesce((c.checkpoint->'sync_run'->>'complete')::boolean,true);
 FOR a IN SELECT value FROM jsonb_array_elements(command->'accounts') LOOP
  provider_key:=jsonb_build_array(a->>'provider_connection_id',a->>'provider_account_id')::text;
  -- Protocol v2 replaces the derived v1:<hash> connection id with the provider's own; account ids do not change.
  -- The first v2 sighting re-keys the one v1 identity with this account id, so mapping, coverage and evidence carry over.
  IF a->>'provider_connection_id' NOT LIKE 'v1:%' AND NOT EXISTS(SELECT 1 FROM jsonb_each(discovered) d WHERE d.value->>'provider_account_id'=provider_key) THEN
   SELECT array_agg(DISTINCT k) INTO legacy FROM (
    SELECT d.value->>'provider_account_id' k FROM jsonb_each(discovered) d WHERE d.value->>'raw_provider_account_id'=a->>'provider_account_id' AND d.value->>'provider_connection_id' LIKE 'v1:%'
    UNION SELECT b.provider_account_id FROM accounting.bank_accounts b WHERE b.connection_id=c.id AND CASE WHEN b.provider_account_id LIKE '["v1:%' THEN (b.provider_account_id::jsonb)->>1 END=a->>'provider_account_id') l;
   IF cardinality(legacy)=1 THEN
    legacy_key:=legacy[1];
    SELECT d.key INTO legacy_id FROM jsonb_each(discovered) d WHERE d.value->>'provider_account_id'=legacy_key;
    IF legacy_id IS NOT NULL THEN
     discovered:=jsonb_set(discovered,ARRAY[legacy_id],discovered->legacy_id||jsonb_build_object('provider_account_id',provider_key,'provider_connection_id',a->>'provider_connection_id'));
    END IF;
    UPDATE accounting.bank_accounts SET provider_account_id=provider_key WHERE connection_id=c.id AND provider_account_id=legacy_key;
    IF new_checkpoint ? legacy_key THEN new_checkpoint:=jsonb_set(new_checkpoint-legacy_key,ARRAY[provider_key],new_checkpoint->legacy_key); END IF;
   END IF;
  END IF;
  -- A re-keyed entry keeps its original id: feed accounts are keyed by it.
  discover_id:=coalesce((SELECT d.key::uuid FROM jsonb_each(discovered) d WHERE d.value->>'provider_account_id'=provider_key LIMIT 1),md5(c.id::text||':'||provider_key)::uuid);
  discovered:=jsonb_set(discovered,ARRAY[discover_id::text],jsonb_build_object('id',discover_id,'provider_account_id',provider_key,'raw_provider_account_id',a->>'provider_account_id','provider_connection_id',a->>'provider_connection_id','name',a->>'name','institution',a->>'institution','currency',a->>'currency','balance_cents',a->>'balance_cents','available_cents',a->>'available_cents','balance_at',a->'balance_at','ownership',coalesce(discovered->discover_id::text->>'ownership','unreviewed'),
   'seen_at',extract(epoch FROM now())::bigint,'not_replacing',coalesce(discovered->discover_id::text->'not_replacing','[]'::jsonb)));
  SELECT * INTO ba FROM accounting.bank_accounts WHERE connection_id=c.id AND provider_account_id=provider_key AND NOT is_closed;
  IF NOT FOUND THEN CONTINUE; END IF;
  IF a->>'currency'<>'USD' THEN run_complete:=false; CONTINUE; END IF;
  IF NOT seen ? provider_key THEN seen:=seen||jsonb_build_array(provider_key); END IF;
  balance_sign:=coalesce((new_checkpoint->'balance_signs'->>ba.id::text)::smallint,1);
  IF a->>'balance_cents' IS NOT NULL AND a->>'balance_at' IS NOT NULL THEN
   UPDATE accounting.bank_accounts SET observed_balance_cents=(a->>'balance_cents')::bigint*balance_sign,observed_at=to_timestamp((a->>'balance_at')::bigint) WHERE id=ba.id;
   -- Every balance the bank reports is kept, signed as above, so the books can tell since when they and the bank disagree.
   INSERT INTO accounting.balance_observations(bank_account_id,observed_at,balance_cents) VALUES(ba.id,to_timestamp((a->>'balance_at')::bigint),(a->>'balance_cents')::bigint*balance_sign)
    ON CONFLICT (bank_account_id,observed_at) DO UPDATE SET balance_cents=excluded.balance_cents,recorded_at=now() WHERE accounting.balance_observations.balance_cents<>excluded.balance_cents;
  END IF;
  IF discovery_only THEN CONTINUE; END IF;
  conflicts_before:=count_conflicts;account_complete:=coalesce((a->>'complete')::boolean,false) AND NOT blocked ? provider_key;
  IF coalesce((a->>'chunk_partial')::boolean,false) THEN account_complete:=false; END IF;
  FOR tx IN SELECT value FROM jsonb_array_elements(coalesce(a->'transactions','[]')) LOOP
   IF (tx->>'state' IN ('pending','nonfinancial') OR (tx->>'amount_cents')::bigint=0) AND EXISTS(SELECT 1 FROM accounting.bank_transactions WHERE bank_account_id=ba.id AND external_id=tx->>'external_id' AND state='posted') THEN
    account_complete:=false;count_conflicts:=count_conflicts+1;CONTINUE;
   END IF;
   IF tx->>'state'='pending' THEN count_pending:=count_pending+1; CONTINUE; END IF;
   IF tx->>'state'='nonfinancial' OR (tx->>'amount_cents')::bigint=0 THEN CONTINUE; END IF;
   book_date:=(to_timestamp((tx->>'posted')::bigint) AT TIME ZONE zone)::date;
   amount:=(tx->>'amount_cents')::bigint*ba.movement_sign;
   IF ba.coverage_from IS NOT NULL AND book_date<ba.coverage_from THEN CONTINUE; END IF;
   SELECT * INTO observation FROM accounting.bank_transactions WHERE bank_account_id=ba.id AND external_id=tx->>'external_id';
   IF FOUND THEN
    IF observation.content_hash IS DISTINCT FROM tx->>'hash' OR observation.amount_cents<>amount OR observation.posted_date<>book_date THEN
     account_complete:=false;count_conflicts:=count_conflicts+1;CONTINUE;
    END IF;
   ELSE
    INSERT INTO accounting.bank_transactions(bank_account_id,source,external_id,posted_date,transacted_at,amount_cents,description,descriptor_key,content_hash,raw_payload,state)
     VALUES(ba.id,'simplefin',tx->>'external_id',book_date,to_timestamp((tx->>'transacted_at')::bigint),amount,tx->>'description',accounting.descriptor_key(tx->>'description'),tx->>'hash',tx->'raw','posted') RETURNING * INTO observation;
    count_new:=count_new+1;
   END IF;
   IF observation.review<>'unmatched' OR EXISTS(SELECT 1 FROM accounting.bank_matches WHERE bank_transaction_id=observation.id) THEN CONTINUE; END IF;
   -- Same-amount entries already in the books take the bank lines one each, nearest date first. Two $25 charges
   -- next to two $25 entries used to match neither and add two drafts, four entries for two charges (Nov 2026).
   SELECT count(*),(array_agg(l.id ORDER BY abs(e.entry_date-book_date),e.entry_date,l.id))[1] INTO candidate_count,candidate_id
    FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id
    WHERE l.account_id=ba.account_id AND l.amount_cents=amount AND e.status IN ('draft','posted') AND e.reverses_entry_id IS NULL
     AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries WHERE reverses_entry_id=e.id)
     AND abs(e.entry_date-book_date)<=(SELECT transfer_window_days FROM accounting.settings WHERE id=1)
     AND (NOT EXISTS(SELECT 1 FROM accounting.bank_matches WHERE journal_line_id=l.id)
      OR EXISTS(SELECT 1 FROM accounting.bank_matches m JOIN accounting.bank_transactions o ON o.id=m.bank_transaction_id WHERE m.journal_line_id=l.id AND m.amount_cents=abs(amount) AND o.source<>observation.source AND o.bank_account_id=ba.id AND o.amount_cents=amount AND abs(o.posted_date-book_date)<=(SELECT transfer_window_days FROM accounting.settings WHERE id=1)));
   IF candidate_count>=1 THEN
    allocation:=CASE WHEN EXISTS(SELECT 1 FROM accounting.bank_matches WHERE journal_line_id=candidate_id) THEN 0 ELSE abs(amount) END;
    INSERT INTO accounting.bank_matches(bank_transaction_id,journal_line_id,amount_cents) VALUES(observation.id,candidate_id,allocation);
   ELSIF coalesce((command->>'create_drafts')::boolean,false) THEN
    -- Closed-period evidence stays unmatched for owner resolution; never shift its date.
    IF EXISTS(SELECT 1 FROM accounting.periods WHERE status='locked' AND month>=date_trunc('month',book_date)::date) THEN CONTINUE; END IF;
    SELECT id INTO category FROM accounting.accounts WHERE system_purpose=CASE WHEN amount>0 THEN 'uncategorized_income' ELSE 'uncategorized_expense' END;
    draft:=accounting.ledger_command(jsonb_build_object('type','draft.save','id',gen_random_uuid(),'expected_version',0,'entry_date',book_date,'memo',observation.description,'source_description',observation.description,'origin','simplefin','kind',CASE WHEN amount>0 THEN 'income' ELSE 'expense' END,
     'lines',jsonb_build_array(jsonb_build_object('account_id',ba.account_id,'amount_cents',amount::text),jsonb_build_object('account_id',category,'amount_cents',(-amount)::text))));
    SELECT id INTO bank_line FROM accounting.journal_lines WHERE entry_id=(draft->>'id')::uuid AND account_id=ba.account_id;
    INSERT INTO accounting.bank_matches(bank_transaction_id,journal_line_id,amount_cents) VALUES(observation.id,bank_line,abs(amount));
    PERFORM accounting.apply_treatment((draft->>'id')::uuid);count_drafts:=count_drafts+1;
   END IF;
  END LOOP;
  IF count_conflicts>conflicts_before AND NOT blocked ? provider_key THEN blocked:=blocked||jsonb_build_array(provider_key); END IF;
  IF NOT account_complete AND NOT coalesce((a->>'chunk_partial')::boolean,false) THEN run_complete:=false; END IF;
  IF account_complete THEN
   new_checkpoint:=jsonb_set(new_checkpoint,ARRAY[provider_key],coalesce(a->'through',command->'through','null'));
  END IF;
 END LOOP;
 IF NOT partial AND NOT discovery_only AND EXISTS(SELECT 1 FROM accounting.bank_accounts b WHERE b.connection_id=c.id AND NOT b.is_closed AND NOT seen ? b.provider_account_id) THEN run_complete:=false; END IF;
 new_checkpoint:=jsonb_set(new_checkpoint,ARRAY['discovery'],discovered);
 new_checkpoint:=jsonb_set(new_checkpoint,ARRAY['sync_run'],jsonb_build_object('seen',seen,'blocked',blocked,'complete',run_complete AND count_conflicts=0));
 -- Bridge refreshes each institution about every 24 hours; its accounts' balance-date is the last refresh.
 -- Rest until two hours before the next one is due (six hours at most), poll each half-hour tick until four
 -- hours after, and fall back to two hours for an overdue one. An incomplete run retries in an hour.
 UPDATE accounting.bank_connections SET checkpoint=new_checkpoint,last_success_at=CASE WHEN NOT partial AND NOT discovery_only AND count_conflicts=0 AND run_complete THEN now() ELSE last_success_at END,
  last_error=CASE WHEN count_conflicts>0 THEN 'Provider records changed. Original evidence was retained; review before advancing coverage.' WHEN NOT run_complete THEN 'The provider reported incomplete account data.' ELSE '' END,
  lease_run_id=CASE WHEN partial THEN run ELSE NULL END,lease_until=CASE WHEN partial THEN c.lease_until ELSE NULL END,next_sync_at=CASE WHEN NOT (run_complete AND count_conflicts=0) THEN now()+interval '1 hour'
   ELSE coalesce((SELECT min(CASE WHEN now()<r.refreshed+interval '22 hours' THEN least(r.refreshed+interval '22 hours',now()+interval '6 hours')
     WHEN now()<r.refreshed+interval '28 hours' THEN now()+interval '25 minutes' ELSE now()+interval '110 minutes' END)
    FROM (SELECT d.value->>'provider_connection_id' institution,max(to_timestamp((d.value->>'balance_at')::bigint)) refreshed FROM jsonb_each(discovered) d
     WHERE (d.value->>'seen_at')::bigint>=extract(epoch FROM now())-600 AND jsonb_typeof(d.value->'balance_at')='number' GROUP BY 1) r),now()+interval '110 minutes') END WHERE id=c.id;
 INSERT INTO accounting.audit_log(actor_kind,operation_id,table_name,row_id,action,after)
  VALUES('worker',run,'bank_connections',c.id,'sync',jsonb_build_object('accounts',jsonb_array_length(command->'accounts'),'new',count_new,'pending',count_pending,'drafts',count_drafts,'errors',count_conflicts));
 RETURN jsonb_build_object('id',c.id,'new',count_new,'pending',count_pending,'drafts',count_drafts,'conflicts',count_conflicts,'complete',run_complete AND count_conflicts=0);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.tax_command(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE t text:=c->>'type';k uuid:=coalesce((c->>'id')::uuid,gen_random_uuid());y integer:=coalesce((c->>'tax_year')::integer,(c->>'year')::integer);actor uuid:=accounting.require_owner();m accounting.tax_mappings;link accounting.tax_links;mapped_concept text:=c->>'concept';body jsonb:=coalesce(c->'body',c->'forecast_inputs');estimate public.tax_estimates;method text;
BEGIN
 mapped_concept:=CASE mapped_concept WHEN 'ordinary_income' THEN 'gross_receipts' WHEN 'ordinary_expense' THEN 'other_deduction' WHEN 'officer_wages' THEN 'officer_compensation' WHEN 'meals' THEN 'meals_50' WHEN 'excluded_book' THEN 'balance_sheet_only' ELSE mapped_concept END;
 IF t IN ('tax.mapping','tax.mapping.save') THEN
  SELECT * INTO m FROM accounting.tax_mappings WHERE tax_year=y AND account_id=(c->>'account_id')::uuid;
  IF coalesce((c->>'expected_version')::integer,-1)<>coalesce(m.version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  IF NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(c->>'account_id')::uuid) THEN RAISE EXCEPTION 'ACCT_ACCOUNT_NOT_FOUND';END IF;
  IF m.id IS NULL THEN INSERT INTO accounting.tax_mappings(id,tax_year,account_id,concept,deductible_bps,separately_stated,notes) VALUES(k,y,(c->>'account_id')::uuid,mapped_concept,coalesce((c->>'deductible_bps')::integer,CASE WHEN mapped_concept='meals_50' THEN 5000 ELSE 10000 END),coalesce((c->>'separately_stated')::boolean,mapped_concept IN ('qualified_dividend','short_gain','long_gain','charity','tax_exempt') OR (mapped_concept='interest' AND EXISTS(SELECT 1 FROM accounting.accounts WHERE id=(c->>'account_id')::uuid AND type='income'))),coalesce(c->>'notes',c->>'reason','')) RETURNING * INTO m;
  ELSE UPDATE accounting.tax_mappings SET concept=mapped_concept,deductible_bps=coalesce((c->>'deductible_bps')::integer,CASE WHEN mapped_concept='meals_50' THEN 5000 ELSE 10000 END),separately_stated=coalesce((c->>'separately_stated')::boolean,mapped_concept IN ('qualified_dividend','short_gain','long_gain','charity','tax_exempt') OR (mapped_concept='interest' AND EXISTS(SELECT 1 FROM accounting.accounts WHERE id=m.account_id AND type='income'))),notes=coalesce(c->>'notes',c->>'reason','') WHERE id=m.id RETURNING * INTO m;END IF;
  RETURN jsonb_build_object('id',m.id,'version',m.version);
 ELSIF t IN ('tax.adjustment','tax.adjustment.save') THEN
  IF coalesce((c->>'expected_version')::integer,0)<>0 OR c->>'active'='false' THEN RAISE EXCEPTION 'ACCT_TAX_OFFSET_REQUIRED';END IF;
  IF c->>'document_id' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM accounting.documents d WHERE d.id=(c->>'document_id')::uuid AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path)) THEN RAISE EXCEPTION 'ACCT_DOCUMENT_UNAVAILABLE';END IF;
  INSERT INTO accounting.tax_adjustments(id,tax_year,concept,effective_date,amount_cents,reason,document_id,created_by) VALUES(k,y,mapped_concept,coalesce((c->>'effective_date')::date,make_date(y,12,31)),(c->>'amount_cents')::bigint,c->>'reason',(c->>'document_id')::uuid,actor);
  RETURN jsonb_build_object('id',k,'version',1);
 ELSIF t='tax.link.save' THEN
  SELECT * INTO link FROM accounting.tax_links WHERE id=k;
  IF coalesce((c->>'expected_version')::integer,-1)<>coalesce(link.version,0) THEN RAISE EXCEPTION 'ACCT_STALE_VERSION';END IF;
  SELECT * INTO estimate FROM public.tax_estimates WHERE id=coalesce((c->>'tax_estimate_id')::uuid,(c->>'estimate_id')::uuid) AND deleted_at IS NULL;
  IF estimate.id IS NULL THEN RAISE EXCEPTION 'ACCT_TAX_ESTIMATE_NOT_FOUND';END IF;
  IF link.id IS NOT NULL AND link.tax_estimate_id<>estimate.id THEN RAISE EXCEPTION 'ACCT_TAX_LINK_IDENTITY';END IF;
  IF body IS NULL OR jsonb_typeof(body)<>'object' OR extract(year FROM (body->>'through')::date)<>estimate.tax_year THEN RAISE EXCEPTION 'ACCT_TAX_LINK_SCOPE';END IF;
  method:=CASE body->'forecast'->>'method' WHEN 'average' THEN 'average_months' WHEN 'prior_pattern' THEN 'prior_year_pattern' ELSE body->'forecast'->>'method' END;
  IF link.id IS NULL THEN INSERT INTO accounting.tax_links(id,tax_estimate_id,tax_year,cutoff_mode,cutoff_date,forecast_method,forecast_inputs) VALUES(k,estimate.id,estimate.tax_year,body->>'cutoff_mode',(body->>'through')::date,method,body||jsonb_build_object('enabled',coalesce((c->>'enabled')::boolean,true),'reason',coalesce(c->>'reason',''))) RETURNING * INTO link;
  ELSE UPDATE accounting.tax_links SET cutoff_mode=body->>'cutoff_mode',cutoff_date=(body->>'through')::date,forecast_method=method,forecast_inputs=body||jsonb_build_object('enabled',coalesce((c->>'enabled')::boolean,true),'reason',coalesce(c->>'reason','')),status='stale',error=NULL,inputs=inputs-'_refresh' WHERE id=k RETURNING * INTO link;END IF;
  RETURN jsonb_build_object('id',link.id,'version',link.version);
 END IF;
 RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND';
END $function$
;

CREATE OR REPLACE FUNCTION accounting.tax_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM accounting.write_lock();
 IF TG_OP='DELETE' OR (TG_TABLE_NAME='tax_adjustments' AND TG_OP<>'INSERT') THEN RAISE EXCEPTION 'ACCT_IMMUTABLE_TAX_ADJUSTMENT';END IF;
 IF TG_TABLE_NAME IN ('tax_adjustments','tax_mappings') THEN
  IF NEW.concept NOT IN ('gross_receipts','cogs','officer_compensation','salaries','payroll_taxes','rent','advertising','meals_50','travel','depreciation','interest','other_deduction','nondeductible','distribution','contribution','balance_sheet_only','qualified_dividend','short_gain','long_gain','charity','tax_exempt','ordinary_adjustment','stock_basis_opening','debt_basis_opening') THEN RAISE EXCEPTION 'ACCT_TAX_CONCEPT';END IF;
  IF TG_TABLE_NAME='tax_mappings' AND NEW.concept IN ('ordinary_adjustment','stock_basis_opening','debt_basis_opening') THEN RAISE EXCEPTION 'ACCT_TAX_CONCEPT';END IF;
 END IF;
 IF TG_TABLE_NAME='tax_mappings' THEN
  IF NEW.deductible_bps NOT BETWEEN 0 AND 10000 OR
   (NEW.concept='gross_receipts' AND (NEW.deductible_bps<>10000 OR NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=NEW.account_id AND type='income'))) OR
   (NEW.concept IN ('cogs','officer_compensation','salaries','payroll_taxes','rent','advertising','meals_50','travel','depreciation','other_deduction','charity') AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=NEW.account_id AND type='expense')) OR
   (NEW.concept IN ('qualified_dividend','short_gain','long_gain','tax_exempt') AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=NEW.account_id AND type='income')) OR
   (NEW.concept='interest' AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=NEW.account_id AND type IN ('income','expense'))) OR
   (NEW.concept IN ('distribution','contribution') AND NOT EXISTS(SELECT 1 FROM accounting.accounts WHERE id=NEW.account_id AND type='equity'))
   THEN RAISE EXCEPTION 'ACCT_TAX_MAPPING';END IF;
 END IF;
 IF TG_OP='UPDATE' THEN NEW.version:=CASE WHEN TG_TABLE_NAME='tax_links' AND current_setting('accounting.actor_kind',true)='worker' THEN OLD.version ELSE OLD.version+1 END;NEW.updated_at:=now();END IF;
 RETURN NEW;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.tax_lines(year integer, cutoff date)
 RETURNS TABLE(line_id uuid, entry_id uuid, entry_date date, account_id uuid, book_cents numeric, ordinary_cents numeric, concept text, mapping_current boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 SELECT l.id,e.id,e.entry_date,a.id,-l.amount_cents::numeric,
 CASE WHEN m.separately_stated THEN 0 WHEN m.concept='gross_receipts' THEN -l.amount_cents::numeric
 WHEN m.concept IN ('cogs','officer_compensation','salaries','payroll_taxes','rent','advertising','meals_50','travel','depreciation','interest','other_deduction') THEN -round(l.amount_cents::numeric*m.deductible_bps/10000) ELSE 0 END,
 m.concept,m.id IS NOT NULL
 FROM accounting.journal_entries e JOIN accounting.journal_lines l ON l.entry_id=e.id JOIN accounting.accounts a ON a.id=l.account_id
 LEFT JOIN accounting.tax_mappings m ON m.account_id=a.id AND m.tax_year=year
 WHERE e.status='posted' AND e.entry_date BETWEEN make_date(year,1,1) AND cutoff AND a.type IN ('income','expense')
$function$
;

CREATE OR REPLACE FUNCTION accounting.tax_link(id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE l accounting.tax_links;e jsonb;personal_hash text;cutoff date;is_current boolean;
BEGIN
 PERFORM accounting.require_owner();SELECT * INTO l FROM accounting.tax_links WHERE tax_links.id=tax_link.id OR tax_estimate_id=tax_link.id;
 SELECT to_jsonb(t) INTO e FROM public.tax_estimates t WHERE t.id=coalesce(l.tax_estimate_id,tax_link.id) AND deleted_at IS NULL;
 personal_hash:=encode(sha256(convert_to(e::text,'UTF8')),'hex');
 cutoff:=CASE WHEN l.cutoff_mode='fixed' THEN l.cutoff_date ELSE least(make_date(l.tax_year,12,31),(now() AT TIME ZONE (SELECT books_timezone FROM public.business_profile WHERE business_profile.id=1))::date) END;
 is_current:=coalesce(l.status='fresh' AND l.financial_revision=(SELECT financial_revision FROM accounting.settings) AND l.inputs->>'personal_hash'=personal_hash AND l.inputs->>'through'=cutoff::text AND l.inputs->>'profile_hash'=encode(sha256(convert_to((SELECT to_jsonb(p)::text FROM public.business_profile p WHERE p.id=1),'UTF8')),'hex'),false);
 RETURN jsonb_build_object('estimate',e,'personal_hash',personal_hash,'current',is_current,'link',CASE WHEN l.id IS NULL THEN NULL ELSE (to_jsonb(l)-ARRAY['inputs','results'])||jsonb_build_object('financial_revision',l.financial_revision::text,'estimate_id',l.tax_estimate_id,'enabled',coalesce((l.forecast_inputs->>'enabled')::boolean,true),'body',l.forecast_inputs-ARRAY['enabled','reason'],'reason',coalesce(l.forecast_inputs->>'reason',''),'status',CASE WHEN l.status='fresh' AND NOT is_current THEN 'stale' ELSE l.status END) END,
 'snapshot',CASE WHEN l.computed_at IS NULL THEN NULL ELSE jsonb_build_object('id',l.id,'link_id',l.id,'link_version',l.inputs->'link_version','financial_revision',l.financial_revision::text,'personal_hash',l.inputs->'personal_hash','through_date',l.inputs->'through','created_at',l.computed_at,'payload',l.results,'inputs',l.inputs->'calculation') END);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.tax_refresh_server(command jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE t text:=command->>'type';l accounting.tax_links;e jsonb;cutoff date;ph text;profile_hash text;rev bigint;token uuid;calc jsonb;prior jsonb;exclusions jsonb;payroll jsonb;ytd_run accounting.payroll_runs;refresh jsonb;ids jsonb;
BEGIN
 IF current_setting('role',true)<>'service_role' THEN RAISE EXCEPTION 'ACCT_WORKER_REQUIRED';END IF;
 PERFORM accounting.write_lock();PERFORM set_config('accounting.actor_kind','worker',true);PERFORM set_config('accounting.operation_id',gen_random_uuid()::text,true);PERFORM set_config('accounting.action','tax_refresh',true);
 IF t='due' THEN
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',id) ORDER BY computed_at NULLS FIRST,id),'[]') INTO ids FROM (
   SELECT tl.id,tl.computed_at FROM accounting.tax_links tl JOIN public.tax_estimates te ON te.id=tl.tax_estimate_id AND te.deleted_at IS NULL CROSS JOIN public.business_profile bp CROSS JOIN accounting.settings st
   WHERE coalesce((tl.forecast_inputs->>'enabled')::boolean,true) AND coalesce((tl.inputs->'_refresh'->>'until')::timestamptz,'-infinity')<=now() AND coalesce((tl.inputs->>'retry_after')::timestamptz,'-infinity')<=now()
   AND (tl.status<>'fresh' OR tl.financial_revision<>st.financial_revision OR tl.inputs->>'personal_hash' IS DISTINCT FROM encode(sha256(convert_to(to_jsonb(te)::text,'UTF8')),'hex') OR tl.inputs->>'profile_hash' IS DISTINCT FROM encode(sha256(convert_to(to_jsonb(bp)::text,'UTF8')),'hex') OR tl.inputs->>'through' IS DISTINCT FROM (CASE WHEN tl.cutoff_mode='fixed' THEN tl.cutoff_date ELSE least(make_date(tl.tax_year,12,31),(now() AT TIME ZONE bp.books_timezone)::date) END)::text)
   ORDER BY tl.computed_at NULLS FIRST,tl.id LIMIT 25) q;
  RETURN ids;
 END IF;
 SELECT * INTO l FROM accounting.tax_links WHERE id=(command->>'link_id')::uuid FOR UPDATE;
 IF l.id IS NULL THEN RAISE EXCEPTION 'ACCT_TAX_LINK_NOT_FOUND';END IF;
 SELECT to_jsonb(te) INTO e FROM public.tax_estimates te WHERE te.id=l.tax_estimate_id AND deleted_at IS NULL;
 IF e IS NULL THEN RETURN jsonb_build_object('state','disabled');END IF;
 ph:=encode(sha256(convert_to(e::text,'UTF8')),'hex');profile_hash:=encode(sha256(convert_to((SELECT to_jsonb(p)::text FROM public.business_profile p WHERE p.id=1),'UTF8')),'hex');SELECT financial_revision INTO rev FROM accounting.settings;
 cutoff:=CASE WHEN l.cutoff_mode='fixed' THEN l.cutoff_date ELSE least(make_date(l.tax_year,12,31),(now() AT TIME ZONE (SELECT books_timezone FROM public.business_profile WHERE id=1))::date) END;
 IF cutoff<make_date(l.tax_year,1,1) OR NOT coalesce((l.forecast_inputs->>'enabled')::boolean,true) THEN RETURN jsonb_build_object('state','disabled');END IF;
 IF t='start' THEN
  IF NOT coalesce((command->>'force')::boolean,false) AND l.status='fresh' AND l.financial_revision=rev AND l.inputs->>'personal_hash'=ph AND l.inputs->>'profile_hash'=profile_hash AND l.inputs->>'through'=cutoff::text THEN RETURN jsonb_build_object('state','fresh','snapshot_id',l.id);END IF;
  IF (l.inputs->'_refresh'->>'until')::timestamptz>now() THEN RETURN jsonb_build_object('state','busy');END IF;
  token:=gen_random_uuid();prior:=CASE WHEN l.forecast_method='prior_year_pattern' THEN accounting.tax_source(l.tax_year-1,make_date(l.tax_year-1,12,31)) ELSE NULL END;
  SELECT coalesce(jsonb_agg(jsonb_build_object('entry_id',entry_id,'entry_date',entry_date,'ordinary_cents',amount::text)),'[]') INTO exclusions FROM (
   SELECT x.entry_id,x.entry_date,sum(x.ordinary_cents) amount FROM accounting.tax_lines(CASE WHEN l.forecast_method='prior_year_pattern' THEN l.tax_year-1 ELSE l.tax_year END,CASE WHEN l.forecast_method='prior_year_pattern' THEN make_date(l.tax_year-1,12,31) ELSE cutoff END) x WHERE x.entry_id::text IN(SELECT value->>'entry_id' FROM jsonb_array_elements(coalesce(l.forecast_inputs->'forecast'->'exclusions','[]'))) GROUP BY x.entry_id,x.entry_date) q;
  SELECT p.* INTO ytd_run FROM accounting.payroll_runs p JOIN accounting.journal_entries je ON je.id=p.entry_id WHERE p.pay_date BETWEEN make_date(l.tax_year,1,1) AND cutoff AND je.status='posted' AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=je.id AND re.status='posted' AND re.entry_date<=cutoff) ORDER BY p.pay_date DESC,p.created_at DESC,p.id LIMIT 1;
  IF ytd_run.id IS NOT NULL AND ytd_run.ytd->>'verified'='true' AND EXISTS(SELECT 1 FROM accounting.documents d WHERE d.id=ytd_run.document_id AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path)) THEN payroll:=jsonb_build_object('year',l.tax_year,'coverage',jsonb_build_object('current',true,'through_date',cutoff,'source_through_date',ytd_run.pay_date,'document_id',ytd_run.document_id,'employees',coalesce(ytd_run.ytd->'employees','[]')));END IF;
  calc:=jsonb_build_object('link',jsonb_build_object('id',l.id,'version',l.version,'body',l.forecast_inputs-ARRAY['enabled','reason']),'estimate',e,'source',accounting.tax_source(l.tax_year,cutoff),'forecast_evidence',jsonb_build_object('prior',prior,'exclusions',exclusions),'payroll',payroll,
  'manual_review_document_available',EXISTS(SELECT 1 FROM accounting.documents d WHERE d.id=(l.forecast_inputs->'manual_separate_review'->>'document_id')::uuid AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path)),
  'after_cutoff_count',(SELECT count(*) FROM accounting.journal_entries WHERE status='posted' AND entry_date>cutoff AND entry_date<=make_date(l.tax_year,12,31)));
  refresh:=jsonb_build_object('token',token,'until',now()+interval '5 minutes','revision',rev::text,'personal_hash',ph,'profile_hash',profile_hash,'through',cutoff,'calculation',calc);
  UPDATE accounting.tax_links SET inputs=jsonb_set(inputs,'{_refresh}',refresh),status='stale',error=NULL WHERE id=l.id;
  RETURN jsonb_build_object('state','running','lease_token',token,'inputs',calc);
 ELSIF t IN ('finish','fail') THEN
  refresh:=l.inputs->'_refresh';
  IF t='finish' AND l.inputs->>'refresh_token'=command->>'lease_token' THEN
   IF l.results IS DISTINCT FROM command->'payload' THEN RAISE EXCEPTION 'ACCT_IDEMPOTENCY_CONFLICT';END IF;RETURN jsonb_build_object('state','fresh','snapshot_id',l.id);END IF;
  IF refresh IS NULL OR refresh->>'token' IS DISTINCT FROM command->>'lease_token' OR (refresh->>'until')::timestamptz<=now() THEN RETURN jsonb_build_object('state','superseded');END IF;
  IF refresh->>'revision'<>rev::text OR refresh->>'personal_hash'<>ph OR refresh->>'profile_hash'<>profile_hash OR refresh->>'through'<>cutoff::text THEN
   UPDATE accounting.tax_links SET inputs=inputs-'_refresh',status='stale' WHERE id=l.id;RETURN jsonb_build_object('state','stale');END IF;
  IF t='fail' THEN UPDATE accounting.tax_links SET inputs=(inputs-'_refresh')||jsonb_build_object('retry_after',now()+interval '5 minutes'),status='error',error=left(command->>'error',2000) WHERE id=l.id;RETURN jsonb_build_object('state','failed');END IF;
  IF jsonb_typeof(command->'payload') IS DISTINCT FROM 'object' OR NOT command->'payload'?'outputs' OR NOT command->'payload'?'calculation' THEN RAISE EXCEPTION 'ACCT_TAX_RESULT';END IF;
  UPDATE accounting.tax_links SET inputs=(refresh-ARRAY['token','until','revision'])||jsonb_build_object('refresh_token',refresh->'token','link_version',refresh->'calculation'->'link'->'version'),results=command->'payload',financial_revision=rev,status='fresh',error=NULL,computed_at=now() WHERE id=l.id;
  RETURN jsonb_build_object('state','fresh','snapshot_id',l.id);
 END IF;
 RAISE EXCEPTION 'ACCT_UNKNOWN_COMMAND';
END $function$
;

CREATE OR REPLACE FUNCTION accounting.tax_source(year integer, cutoff date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE accounts jsonb;adjustments jsonb;monthly jsonb;separate jsonb;result jsonb;ordinary numeric;adjusted numeric;book numeric;missing integer;report_data jsonb;
BEGIN
 IF NOT (current_setting('role',true)='service_role' AND current_setting('accounting.actor_kind',true)='worker') THEN PERFORM accounting.require_owner();END IF;
 IF year IS NULL OR cutoff IS NULL OR year NOT BETWEEN 1900 AND 2100 OR extract(year FROM cutoff)<>year OR cutoff>(now() AT TIME ZONE (SELECT books_timezone FROM public.business_profile WHERE id=1))::date THEN RAISE EXCEPTION 'ACCT_TAX_RANGE';END IF;
 report_data:=accounting.report('profit_loss',jsonb_build_object('from',make_date(year,1,1),'to',cutoff));book:=(report_data->>'net_income_cents')::numeric;
 WITH grouped AS(SELECT account_id,sum(book_cents) book,sum(ordinary_cents) ordinary,count(*) n FROM accounting.tax_lines(year,cutoff) GROUP BY account_id)
 SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',a.id,'name',a.name,'code',a.code,'account_type',a.type,'mapping',CASE WHEN m.id IS NULL THEN NULL ELSE to_jsonb(m) END,
 'book_cents',coalesce(g.book,0)::text,'ordinary_cents',coalesce(g.ordinary,0)::text,'line_count',coalesce(g.n,0),'current',m.id IS NOT NULL) ORDER BY a.code,a.name,a.id),'[]') INTO accounts
 FROM accounting.accounts a LEFT JOIN grouped g ON g.account_id=a.id LEFT JOIN accounting.tax_mappings m ON m.account_id=a.id AND m.tax_year=year WHERE a.type IN ('income','expense') AND (g.n>0 OR NOT a.is_archived);
 SELECT coalesce(sum(ordinary_cents),0),count(DISTINCT account_id) FILTER(WHERE NOT mapping_current) INTO ordinary,missing FROM accounting.tax_lines(year,cutoff);
 SELECT coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('amount_cents',a.amount_cents::text,'current',true,'active',true,'version',1) ORDER BY effective_date,id),'[]'),
 ordinary+coalesce(sum(a.amount_cents) FILTER(WHERE a.concept NOT IN ('stock_basis_opening','debt_basis_opening','interest','qualified_dividend','short_gain','long_gain','charity','tax_exempt')),0)
 INTO adjustments,adjusted FROM accounting.tax_adjustments a WHERE a.tax_year=year AND a.effective_date<=cutoff;
 WITH months AS(SELECT d::date AS month FROM generate_series(make_date(year,1,1),date_trunc('month',cutoff),interval '1 month') d),
 lines AS(SELECT date_trunc('month',entry_date)::date AS month,sum(book_cents) book,sum(ordinary_cents) ordinary FROM accounting.tax_lines(year,cutoff) GROUP BY 1),
 adj AS(SELECT date_trunc('month',effective_date)::date AS month,sum(amount_cents) amount FROM accounting.tax_adjustments a WHERE a.tax_year=year AND a.effective_date<=cutoff AND a.concept NOT IN ('stock_basis_opening','debt_basis_opening','interest','qualified_dividend','short_gain','long_gain','charity','tax_exempt') GROUP BY 1)
 SELECT coalesce(jsonb_agg(jsonb_build_object('month',m.month,'book_cents',coalesce(l.book,0)::text,'ordinary_cents',(coalesce(l.ordinary,0)+coalesce(a.amount,0))::text,
 'complete',(m.month+interval '1 month -1 day')::date<=cutoff AND EXISTS(SELECT 1 FROM accounting.periods p WHERE p.month=m.month AND p.status='locked')) ORDER BY m.month),'[]') INTO monthly FROM months m LEFT JOIN lines l USING(month) LEFT JOIN adj a USING(month);
 SELECT coalesce(jsonb_object_agg(concept,amount::text),'{}') INTO separate FROM (
 SELECT concept,sum(amount) amount FROM (
 SELECT m.concept,-sum(l.amount_cents)::numeric amount FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id JOIN accounting.tax_mappings m ON m.account_id=l.account_id AND m.tax_year=year WHERE e.status='posted' AND e.entry_date BETWEEN make_date(year,1,1) AND cutoff AND m.separately_stated GROUP BY m.concept
 UNION ALL SELECT a.concept,sum(a.amount_cents)::numeric FROM accounting.tax_adjustments a WHERE a.tax_year=year AND a.effective_date<=cutoff AND a.concept IN ('interest','qualified_dividend','short_gain','long_gain','charity','tax_exempt') GROUP BY a.concept) s GROUP BY concept) q;
 result:=jsonb_build_object('year',year,'through',cutoff,'revision',report_data->'revision','year_settings',(SELECT jsonb_build_object('classification',CASE WHEN tax_classification_since IS NOT NULL AND tax_classification_since>year THEN CASE entity_type WHEN 'llc' THEN 'disregarded' WHEN 'corporation' THEN 'c_corp' WHEN 'sole_proprietorship' THEN 'sole_prop' ELSE 'partnership' END ELSE tax_classification END) FROM public.business_profile WHERE id=1),
 'accounts',accounts,'adjustments',adjustments,'basis',NULL,'monthly',monthly,'separately_stated',separate,'book_profit_cents',book::text,'mapped_ordinary_cents',ordinary::text,'adjusted_ordinary_cents',adjusted::text,'book_to_tax_cents',(adjusted-book)::text,'unmapped_accounts',missing,
 'drafts',report_data->'quality'->'draft_count',
 'unavailable_adjustments',(SELECT count(*) FROM accounting.tax_adjustments a WHERE a.tax_year=year AND a.effective_date<=cutoff AND a.document_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM accounting.documents d WHERE d.id=a.document_id AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path))));
 RETURN result||jsonb_build_object('fingerprint',encode(sha256(convert_to(result::text,'UTF8')),'hex'));
END $function$
;

CREATE OR REPLACE FUNCTION accounting.transactions(filter jsonb DEFAULT '{}'::jsonb, page jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f jsonb:=filter||page; result jsonb; start_at integer:=coalesce((f->>'offset')::integer,0); page_size integer:=coalesce((f->>'limit')::integer,50); sort_by text:=coalesce(f->>'sort','date_desc'); q text:=nullif(btrim(coalesce(f->>'query','')),''); transfers text:=coalesce(f->>'transfers','include');
BEGIN
 PERFORM accounting.require_reader();
 IF start_at<0 OR page_size NOT BETWEEN 1 AND 100 OR sort_by NOT IN ('date_desc','date_asc','amount_desc','amount_asc','description') OR coalesce(f->>'status','all') NOT IN ('all','draft','posted','discarded','reversed') OR (f->>'review' IS NOT NULL AND f->>'review' NOT IN ('needs_review','reviewed')) OR (f->>'from')::date>(f->>'to')::date
  OR (f->>'kind' IS NOT NULL AND f->>'kind' NOT IN ('manual','income','expense','transfer','payroll','opening','owner','asset','loan','refund','correction')) OR transfers NOT IN ('include','exclude','only') THEN RAISE EXCEPTION 'ACCT_INVALID_FILTER'; END IF;
 WITH terms AS MATERIALIZED (SELECT kind,pattern,cents,op FROM accounting.search_terms(q)),
 candidates AS (
 SELECT e.*,CASE WHEN f->>'account' IS NOT NULL THEN abs(coalesce(m.selected_amount,0)) WHEN m.bank_count=1 THEN abs(m.bank_amount) ELSE coalesce(m.debits,0) END magnitude,m.amounts,m.bank_count,m.bank_amount,
 -- The register's transfer flag: a linked or proposed pair, or every line on two or more of the business's own money accounts.
 (e.transfer_group_id IS NOT NULL OR e.pair_entry_id IS NOT NULL OR (m.bank_accounts>1 AND m.bank_count=m.line_count)) is_transfer,
 CASE WHEN q IS NULL THEN NULL ELSE lower(concat_ws(' ',e.memo,e.source_description,e.kind,to_char(e.entry_date,'YYYY-MM-DD'),to_char(e.entry_date,'Mon FMDD, YYYY'),to_char(e.entry_date,'FMMonth FMDD, YYYY'),to_char(e.entry_date,'FMMM/FMDD/YYYY'),
  (SELECT p.name FROM accounting.parties p WHERE p.id=e.payee_id),m.labels,
  (SELECT string_agg(bt.description,' ') FROM accounting.bank_matches bm JOIN accounting.journal_lines bl ON bl.id=bm.journal_line_id JOIN accounting.bank_transactions bt ON bt.id=bm.bank_transaction_id WHERE bl.entry_id=e.id))) END document
 FROM accounting.journal_entries e CROSS JOIN LATERAL (
 SELECT sum(l.amount_cents) FILTER(WHERE l.account_id=(f->>'account')::uuid) selected_amount,
  count(*) FILTER(WHERE a.subtype IN ('bank','cash','card')) bank_count,sum(l.amount_cents) FILTER(WHERE a.subtype IN ('bank','cash','card')) bank_amount,
  sum(l.amount_cents) FILTER(WHERE l.amount_cents>0) debits,array_agg(abs(l.amount_cents)) amounts,count(DISTINCT l.account_id) FILTER(WHERE a.subtype IN ('bank','cash','card')) bank_accounts,count(*) line_count,
  CASE WHEN q IS NULL THEN NULL ELSE string_agg(concat_ws(' ',a.code,a.name,l.memo,to_char(abs(l.amount_cents)/100.0,'FM999999999999990.00'),to_char(abs(l.amount_cents)/100.0,'FM999,999,999,999,990.00'),
   (SELECT string_agg(concat_ws(' ',b.institution,b.mask),' ') FROM accounting.bank_accounts b WHERE b.account_id=a.id)),' ') END labels
  FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id) m
 ), matches AS (
 SELECT e.* FROM candidates e WHERE (f->>'from' IS NULL OR e.entry_date>=(f->>'from')::date) AND (f->>'to' IS NULL OR e.entry_date<=(f->>'to')::date)
 AND (f->>'entry_id' IS NOT NULL OR CASE WHEN f->>'status'='reversed' THEN e.reverses_entry_id IS NULL AND EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id) ELSE e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id) END)
 AND (CASE WHEN coalesce(f->>'status','all')='all' THEN (e.status<>'discarded' OR f->>'entry_id' IS NOT NULL) WHEN f->>'status'='reversed' THEN e.status='posted' ELSE e.status=f->>'status' END)
 AND (f->>'review' IS NULL OR CASE WHEN f->>'review'='reviewed' THEN e.status='posted' AND NOT e.review_pending ELSE e.status='draft' OR (e.status='posted' AND e.review_pending) END)
 AND (f->>'entry_id' IS NULL OR e.id=(f->>'entry_id')::uuid)
 AND (f->>'account' IS NULL OR EXISTS(SELECT 1 FROM accounting.journal_lines WHERE entry_id=e.id AND account_id=(f->>'account')::uuid))
 AND (f->>'source' IS NULL OR e.origin=f->>'source') AND (f->>'payee' IS NULL OR (f->>'payee'='unassigned' AND e.payee_id IS NULL) OR e.payee_id::text=f->>'payee')
 AND (NOT coalesce((f->>'missing_receipt')::boolean,false) OR NOT EXISTS(SELECT 1 FROM accounting.document_links dl JOIN accounting.documents d ON d.id=dl.document_id WHERE dl.entry_id=e.id AND d.status<>'archived' AND EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='accounting-private' AND o.name=d.storage_path)))
 AND (f->>'descriptor_key' IS NULL OR e.descriptor_key=f->>'descriptor_key')
 AND (f->>'kind' IS NULL OR e.kind=f->>'kind') AND (transfers='include' OR e.is_transfer=(transfers='only'))
 AND (q IS NULL OR (SELECT coalesce(bool_and(coalesce(CASE t.kind
  WHEN 'compare' THEN CASE t.op WHEN '>' THEN e.magnitude>t.cents WHEN '>=' THEN e.magnitude>=t.cents WHEN '<' THEN e.magnitude<t.cents ELSE e.magnitude<=t.cents END
  WHEN 'amount' THEN t.cents=ANY(e.amounts) OR t.cents=e.magnitude OR e.document ~ t.pattern
  WHEN 'dollars' THEN EXISTS(SELECT 1 FROM unnest(e.amounts||e.magnitude) v WHERE v/100=t.cents/100) OR e.document ~ t.pattern
  ELSE e.document LIKE '%'||t.pattern||'%' END,false)),true) FROM terms t))
 AND (f->>'min_cents' IS NULL OR e.magnitude>=(f->>'min_cents')::bigint) AND (f->>'max_cents' IS NULL OR e.magnitude<=(f->>'max_cents')::bigint)
 ), ordered AS (
 SELECT *,row_number() OVER(ORDER BY CASE WHEN sort_by='date_asc' THEN entry_date END ASC,CASE WHEN sort_by='date_desc' THEN entry_date END DESC,
 CASE WHEN sort_by='amount_asc' THEN magnitude END ASC,CASE WHEN sort_by='amount_desc' THEN magnitude END DESC,
 CASE WHEN sort_by='description' THEN memo END ASC,id ASC) ordinal FROM matches
 ), selected AS (SELECT * FROM ordered ORDER BY ordinal OFFSET start_at LIMIT page_size)
 SELECT jsonb_build_object('entries',coalesce((SELECT jsonb_agg(accounting.entry_detail(id) ORDER BY ordinal) FROM selected),'[]'),
 'total',(SELECT count(*) FROM matches),'offset',start_at,'limit',page_size,'needs_review_count',(SELECT count(*) FROM accounting.journal_entries e WHERE (status='draft' OR (status='posted' AND review_pending)) AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)),
 -- Totals over every match, not the page: each match's amount_cents (its one bank, card or cash line, money in positive).
 -- A match without exactly one such line (an adjustment, or a transfer kept as one entry) counts but adds to neither side.
 'totals',(SELECT jsonb_build_object('count',count(*),'in_cents',coalesce(sum(bank_amount) FILTER(WHERE bank_count=1 AND bank_amount>0),0)::text,
  'out_cents',(-coalesce(sum(bank_amount) FILTER(WHERE bank_count=1 AND bank_amount<0),0))::text,'net_cents',coalesce(sum(bank_amount) FILTER(WHERE bank_count=1),0)::text,
  'without_bank_line',count(*) FILTER(WHERE bank_count<>1)) FROM matches)) INTO result;
 RETURN result;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.transfer_candidate(entry uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE mine record; theirs record; win integer; n integer; back integer; signal text; a text; b text; ka text; kb text;
 kw constant text:='\m(TRANSFER|AUTOPAY|EPAYMENT|E-PAYMENT|ONLINE PMT|MOBILE PMT)\M|PAYMENT[[:space:]-]*THANK YOU';
BEGIN
 SELECT * INTO mine FROM accounting.transfer_legs() t WHERE t.entry_id=entry;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT transfer_window_days INTO win FROM accounting.settings WHERE id=1;
 SELECT count(*) INTO n FROM accounting.transfer_legs() t WHERE t.entry_id<>entry AND t.account_id<>mine.account_id AND t.amount_cents=-mine.amount_cents AND abs(t.entry_date-mine.entry_date)<=win;
 IF n=0 THEN RETURN NULL; END IF;
 SELECT * INTO theirs FROM accounting.transfer_legs() t WHERE t.entry_id<>entry AND t.account_id<>mine.account_id AND t.amount_cents=-mine.amount_cents AND abs(t.entry_date-mine.entry_date)<=win
  ORDER BY abs(t.entry_date-mine.entry_date),t.entry_date,t.entry_id LIMIT 1;
 -- Mutual: the counterpart must have this movement as its only candidate too, or two payments of one amount could cross.
 SELECT count(*) INTO back FROM accounting.transfer_legs() t WHERE t.entry_id<>theirs.entry_id AND t.account_id<>theirs.account_id AND t.amount_cents=-theirs.amount_cents AND abs(t.entry_date-theirs.entry_date)<=win;
 IF n=1 AND back=1 THEN
  SELECT upper(coalesce(source_description,memo)),descriptor_key INTO a,ka FROM accounting.journal_entries WHERE id=entry;
  SELECT upper(coalesce(source_description,memo)),descriptor_key INTO b,kb FROM accounting.journal_entries WHERE id=theirs.entry_id;
  IF ka IS NOT NULL AND kb IS NOT NULL AND EXISTS(
   -- Learned: a posted transfer between the same two accounts, the same way round, claimed bank lines with these two descriptors.
   SELECT 1 FROM accounting.journal_entries g1
    JOIN accounting.journal_lines l1 ON l1.entry_id=g1.id AND l1.account_id=mine.account_id AND sign(l1.amount_cents)=sign(mine.amount_cents)
    JOIN accounting.bank_matches m1 ON m1.journal_line_id=l1.id
    JOIN accounting.bank_transactions o1 ON o1.id=m1.bank_transaction_id AND o1.descriptor_key=ka
    JOIN accounting.journal_entries g2 ON g2.transfer_group_id=g1.transfer_group_id AND g2.status='posted' AND g2.reverses_entry_id IS NULL
    JOIN accounting.journal_lines l2 ON l2.entry_id=g2.id AND l2.account_id=theirs.account_id AND sign(l2.amount_cents)=sign(theirs.amount_cents)
    JOIN accounting.bank_matches m2 ON m2.journal_line_id=l2.id
    JOIN accounting.bank_transactions o2 ON o2.id=m2.bank_transaction_id AND o2.descriptor_key=kb
    WHERE g1.transfer_group_id IS NOT NULL AND g1.status='posted' AND g1.reverses_entry_id IS NULL
     AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id IN (g1.id,g2.id))
     -- A transfer the owner converted by hand is one judgement, not a pattern: it teaches the matcher nothing.
     AND NOT EXISTS(SELECT 1 FROM accounting.audit_log ca WHERE ca.table_name='journal_entries' AND ca.action='transfer.converted'
      AND ca.row_id IN (g1.id,g2.id,g1.replaces_entry_id,g2.replaces_entry_id))) THEN signal:='learned';
  ELSIF EXISTS(
   -- One side's bank text names the other side's account: its institution or the last digits of its number.
   SELECT 1 FROM accounting.bank_accounts ba CROSS JOIN LATERAL (SELECT CASE WHEN ba.account_id=theirs.account_id THEN a ELSE b END txt) d
    WHERE ba.account_id IN (mine.account_id,theirs.account_id)
     AND ((length(btrim(ba.institution))>=3 AND position(upper(btrim(ba.institution)) IN d.txt)>0)
      OR (substring(ba.mask from '[0-9]{4,}') IS NOT NULL AND position(substring(ba.mask from '[0-9]{4,}') IN d.txt)>0))) THEN signal:='names_account';
  ELSIF a ~ kw OR b ~ kw THEN signal:='keyword';
  END IF;
 END IF;
 RETURN jsonb_build_object('counterpart_id',theirs.entry_id,'account_id',theirs.account_id,'entry_date',theirs.entry_date,'ambiguous',n<>1 OR back<>1,'signal',signal);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.transfer_convert(c jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE key uuid:=(c->>'id')::uuid; out_id uuid:=(c->>'outgoing_entry_id')::uuid; in_id uuid:=(c->>'incoming_entry_id')::uuid;
 reason text:=btrim(coalesce(c->>'reason','')); amount bigint; transit uuid; side record; e accounting.journal_entries; bank accounting.journal_lines;
 out_bank accounting.journal_lines; in_bank accounting.journal_lines; result jsonb; linked uuid; linked_ids uuid[]:='{}'; removed jsonb;
BEGIN
 -- The owner alone. A team member with the books, an API key and an agent are all refused, even through operate.
 IF auth.uid() IS NULL OR coalesce(current_setting('accounting.actor_kind',true),'')='api' OR coalesce(current_setting('api.command',true),'')<>''
  OR NOT EXISTS(SELECT 1 FROM accounting.settings WHERE id=1 AND owner_user_id=auth.uid()) THEN RAISE EXCEPTION 'ACCT_OWNER_ONLY'; END IF;
 IF key IS NULL OR out_id IS NULL OR in_id IS NULL OR out_id=in_id OR reason='' OR length(reason)>1000
  OR coalesce(c->>'amount_cents','') !~ '^[0-9]{1,18}$' OR c->>'from_account_id' IS NULL OR c->>'to_account_id' IS NULL THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 amount:=(c->>'amount_cents')::bigint;
 IF amount<=0 THEN RAISE EXCEPTION 'ACCT_INVALID_COMMAND'; END IF;
 SELECT id INTO transit FROM accounting.accounts WHERE system_purpose='transfers_in_transit' AND NOT is_archived;
 IF transit IS NULL THEN RAISE EXCEPTION 'ACCT_TRANSIT_REQUIRED'; END IF;
 -- Both sides are locked in one order, so two corrections of the same pair cannot interleave.
 PERFORM 1 FROM accounting.journal_entries WHERE id IN (out_id,in_id) ORDER BY id FOR UPDATE;

 FOR side IN SELECT * FROM (VALUES (1,out_id,(c->>'outgoing_version')::integer),(2,in_id,(c->>'incoming_version')::integer)) s(n,entry_id,expected) ORDER BY n LOOP
  SELECT * INTO e FROM accounting.journal_entries WHERE id=side.entry_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACCT_NOT_FOUND'; END IF;
  IF side.expected IS DISTINCT FROM e.version THEN RAISE EXCEPTION 'ACCT_STALE_VERSION'; END IF;
  IF e.status NOT IN ('draft','posted') OR e.reverses_entry_id IS NOT NULL OR EXISTS(SELECT 1 FROM accounting.journal_entries r WHERE r.reverses_entry_id=e.id) THEN RAISE EXCEPTION 'ACCT_TRANSFER_SIDE_STATUS'; END IF;
  IF e.transfer_group_id IS NOT NULL THEN RAISE EXCEPTION 'ACCT_TRANSFER_ALREADY_LINKED'; END IF;
  IF e.pair_entry_id IS NOT NULL THEN RAISE EXCEPTION 'ACCT_TRANSFER_PAIR_CONFIRM'; END IF;
  -- Money another workflow owns changes there: a register, a payroll run, an invoice payment, a reconciliation.
  IF e.register_id IS NOT NULL OR EXISTS(SELECT 1 FROM accounting.payroll_runs p WHERE p.entry_id=e.id AND p.status<>'void')
   OR EXISTS(SELECT 1 FROM accounting.invoice_payments p WHERE p.entry_id=e.id AND p.removed_at IS NULL)
   OR EXISTS(SELECT 1 FROM accounting.journal_lines l JOIN accounting.reconciliation_items ri ON ri.journal_line_id=l.id WHERE l.entry_id=e.id) THEN RAISE EXCEPTION 'ACCT_CORRECTION_LINKED'; END IF;
  -- Each side is one movement: exactly one bank, card or cash line.
  IF (SELECT count(*) FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype IN ('bank','cash','card'))<>1 THEN RAISE EXCEPTION 'ACCT_TRANSFER_SIDE_SHAPE'; END IF;
  SELECT l.* INTO bank FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND a.subtype IN ('bank','cash','card');
  IF side.n=1 THEN out_bank:=bank; ELSE in_bank:=bank; END IF;
 END LOOP;

 -- Lines are debit-positive for every account: money leaving a bank account, or a card's balance owed
 -- rising (a charge, or a credit balance paid back out), is a credit. So the outgoing side's line is
 -- negative and the incoming side's positive, for banks and cards alike, and the two cancel exactly.
 IF out_bank.account_id=in_bank.account_id THEN RAISE EXCEPTION 'ACCT_TRANSFER_SAME_ACCOUNT'; END IF;
 IF abs(out_bank.amount_cents)<>abs(in_bank.amount_cents) THEN RAISE EXCEPTION 'ACCT_TRANSFER_AMOUNT'; END IF;
 IF out_bank.amount_cents>=0 OR in_bank.amount_cents<=0 THEN RAISE EXCEPTION 'ACCT_TRANSFER_DIRECTION'; END IF;
 -- The preview the owner confirmed must still describe these two movements.
 IF out_bank.account_id<>(c->>'from_account_id')::uuid OR in_bank.account_id<>(c->>'to_account_id')::uuid OR in_bank.amount_cents<>amount THEN RAISE EXCEPTION 'ACCT_TRANSFER_CHANGED'; END IF;

 FOR side IN SELECT * FROM (VALUES (1,out_id,in_id),(2,in_id,out_id)) s(n,entry_id,other_id) ORDER BY n LOOP
  SELECT * INTO e FROM accounting.journal_entries WHERE id=side.entry_id;
  IF side.n=1 THEN bank:=out_bank; ELSE bank:=in_bank; END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('account_id',l.account_id,'account',a.name,'amount_cents',l.amount_cents::text) ORDER BY l.sort_order),'[]') INTO removed
   FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=e.id AND l.id<>bank.id;
  IF e.status='draft' THEN
   -- In place: the bank line and its evidence stay; the category becomes transit and the contact goes.
   result:=accounting.ledger_command(jsonb_build_object('type','entry.categorize','id',e.id,'expected_version',e.version,'account_id',transit,'kind','transfer','payee_id',NULL));
   result:=accounting.ledger_command(jsonb_build_object('type','entry.post','id',e.id,'expected_version',(result->>'version')::integer));
   -- Posted so the pair links; still the owner's to tick in Review, as the draft was.
   UPDATE accounting.journal_entries SET review_pending=true WHERE id=e.id;
   linked:=e.id;
  ELSE
   result:=accounting.ledger_command(jsonb_build_object('type','entry.correct','id',e.id,'expected_version',e.version,'replacement_id',gen_random_uuid(),
    'entry_date',e.entry_date,'reversal_date',e.entry_date,'memo',e.memo,'reason',reason,'payee_id',NULL,
    'lines',jsonb_build_array(jsonb_build_object('account_id',bank.account_id,'amount_cents',bank.amount_cents::text,'memo',bank.memo),
     jsonb_build_object('account_id',transit,'amount_cents',(-bank.amount_cents)::text))));
   linked:=(result->>'id')::uuid;
   -- A posted side still waiting for its tick keeps waiting: the correction is not the review.
   IF e.review_pending THEN UPDATE accounting.journal_entries SET review_pending=true WHERE id=linked; END IF;
  END IF;
  linked_ids:=linked_ids||linked;
  INSERT INTO accounting.audit_log(actor_user_id,actor_kind,operation_id,table_name,row_id,action,before,after,reason)
  VALUES(auth.uid(),'owner',coalesce(nullif(current_setting('accounting.operation_id',true),'')::uuid,key),'journal_entries',e.id,'transfer.converted',
   jsonb_build_object('status',e.status,'review_pending',e.review_pending,'kind',e.kind,'payee_id',e.payee_id,'removed_lines',removed),
   jsonb_build_object('transfer_group_id',key,'entry_id',linked,'counterpart_entry_id',side.other_id,'account_id',bank.account_id,'amount_cents',bank.amount_cents::text,'entry_date',e.entry_date),
   reason);
 END LOOP;

 UPDATE accounting.journal_entries SET transfer_group_id=key WHERE id=ANY(linked_ids);
 RETURN jsonb_build_object('id',key,'transfer_group_id',key,'outgoing_entry_id',linked_ids[1],'incoming_entry_id',linked_ids[2]);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.transfer_legs()
 RETURNS TABLE(entry_id uuid, account_id uuid, amount_cents bigint, entry_date date)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Bank drafts that could still be one side of a transfer: one bank line, one uncategorized line, never paired or declined, in open books.
 SELECT e.id,l.account_id,l.amount_cents,e.entry_date
 FROM accounting.journal_entries e
 JOIN accounting.journal_lines l ON l.entry_id=e.id
 JOIN accounting.accounts a ON a.id=l.account_id AND a.subtype IN ('bank','cash','card')
 WHERE e.status='draft' AND e.origin IN ('simplefin','csv') AND e.pair_entry_id IS NULL AND e.transfer_group_id IS NULL AND e.reverses_entry_id IS NULL
  AND (SELECT count(*) FROM accounting.journal_lines x WHERE x.entry_id=e.id)=2
  AND EXISTS(SELECT 1 FROM accounting.journal_lines s JOIN accounting.accounts sa ON sa.id=s.account_id WHERE s.entry_id=e.id AND sa.system_purpose IN ('uncategorized_income','uncategorized_expense'))
  AND NOT EXISTS(SELECT 1 FROM accounting.audit_log g WHERE g.table_name='journal_entries' AND g.row_id=e.id AND g.action='transfer.unpaired')
  AND NOT EXISTS(SELECT 1 FROM accounting.periods p WHERE p.status='locked' AND p.month>=date_trunc('month',e.entry_date)::date)
$function$
;

CREATE OR REPLACE FUNCTION accounting.transfer_pair(first_entry uuid, second_entry uuid, signal text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE transit uuid; leg uuid; other uuid; ver integer;
BEGIN
 SELECT id INTO transit FROM accounting.accounts WHERE system_purpose='transfers_in_transit' AND NOT is_archived;
 IF transit IS NULL THEN RETURN; END IF;
 -- Both bank drafts stay, each moved to transit and pointed at the other; the bank line ids survive so their matches stay attached.
 FOR leg,other IN SELECT v.x,v.y FROM (VALUES(first_entry,second_entry),(second_entry,first_entry)) v(x,y) LOOP
  SELECT version INTO ver FROM accounting.journal_entries WHERE id=leg;
  PERFORM accounting.ledger_command(jsonb_build_object('type','entry.categorize','id',leg,'expected_version',ver,'account_id',transit,'kind','transfer'));
  UPDATE accounting.journal_entries SET pair_entry_id=other,fill_source='transfer_pair',category_source='transfer_pair',category_actor=NULL WHERE id=leg;
  INSERT INTO accounting.audit_log(actor_user_id,actor_kind,operation_id,table_name,row_id,action,after)
  VALUES(CASE WHEN current_setting('accounting.actor_kind',true)='worker' THEN NULL ELSE auth.uid() END,
   coalesce(nullif(current_setting('accounting.actor_kind',true),''),'owner'),
   coalesce(nullif(current_setting('accounting.operation_id',true),'')::uuid,gen_random_uuid()),'journal_entries',leg,'transfer.paired',
   jsonb_build_object('pair_entry_id',other,'signal',signal));
 END LOOP;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.transfer_unpair(entry uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE other uuid; leg uuid; bank accounting.journal_lines; suspense uuid;
BEGIN
 SELECT pair_entry_id INTO other FROM accounting.journal_entries WHERE id=entry AND status='draft';
 IF other IS NULL THEN RETURN; END IF;
 -- Both legs go back to uncategorized; the unpaired mark keeps the books from proposing either of them again.
 FOR leg IN SELECT id FROM accounting.journal_entries WHERE id IN (entry,other) AND status='draft' AND pair_entry_id IS NOT NULL LOOP
  SELECT l.* INTO bank FROM accounting.journal_lines l JOIN accounting.accounts a ON a.id=l.account_id WHERE l.entry_id=leg AND a.subtype IN ('bank','cash','card') ORDER BY l.sort_order LIMIT 1;
  SELECT id INTO suspense FROM accounting.accounts WHERE system_purpose=CASE WHEN bank.amount_cents>0 THEN 'uncategorized_income' ELSE 'uncategorized_expense' END;
  DELETE FROM accounting.journal_lines WHERE entry_id=leg AND id<>bank.id;
  INSERT INTO accounting.journal_lines(entry_id,account_id,amount_cents,sort_order) VALUES(leg,suspense,-bank.amount_cents,CASE WHEN bank.sort_order=0 THEN 1 ELSE 0 END);
  UPDATE accounting.journal_entries SET pair_entry_id=NULL,fill_source=NULL,category_source=NULL,category_actor=NULL,kind=CASE WHEN bank.amount_cents>0 THEN 'income' ELSE 'expense' END WHERE id=leg;
  INSERT INTO accounting.audit_log(actor_user_id,actor_kind,operation_id,table_name,row_id,action,after)
  VALUES(CASE WHEN current_setting('accounting.actor_kind',true)='worker' THEN NULL ELSE auth.uid() END,
   coalesce(nullif(current_setting('accounting.actor_kind',true),''),'owner'),
   coalesce(nullif(current_setting('accounting.operation_id',true),'')::uuid,gen_random_uuid()),'journal_entries',leg,'transfer.unpaired',
   jsonb_build_object('pair_entry_id',CASE WHEN leg=entry THEN other ELSE entry END));
 END LOOP;
END $function$
;

CREATE OR REPLACE FUNCTION accounting.usd_text(cents numeric)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 -- Cents as the owner reads them, for the words the attention items carry: -123456 is -$1,234.56.
 SELECT CASE WHEN cents<0 THEN '-' ELSE '' END||'$'||to_char(abs(cents)/100.0,'FM999,999,999,990.00');
$function$
;

CREATE OR REPLACE FUNCTION accounting.workspace(from_date date, to_date date, mode text DEFAULT 'posted'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r jsonb;
BEGIN
 -- Balances and report totals only: the screens read their transactions from the register, page by page.
 PERFORM accounting.require_reader();r:=accounting.report('summary',jsonb_build_object('from',from_date,'to',to_date,'mode',coalesce(mode,'posted')));
 RETURN jsonb_build_object('legal_name',r->'legal_name','revision',r->'revision','from',from_date,'to',to_date,'accounts',r->'accounts','balances',r->'accounts','draft_count',r->'quality'->'draft_count',
 'needs_review_count',(SELECT count(*) FROM accounting.journal_entries e WHERE (status='draft' OR (status='posted' AND review_pending)) AND e.reverses_entry_id IS NULL AND NOT EXISTS(SELECT 1 FROM accounting.journal_entries re WHERE re.reverses_entry_id=e.id)),'sync_due',EXISTS(SELECT 1 FROM accounting.bank_connections WHERE status='active' AND scheduled AND (last_success_at IS NULL OR last_success_at<now()-interval '6 hours')),
 'reports',r-ARRAY['legal_name','revision','definition_version','currency','basis','generated_at','filter','accounts','rows','totals','comparison','monthly','dimensions','cash','quality']);
END $function$
;

CREATE OR REPLACE FUNCTION accounting.write_lock()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 PERFORM pg_catalog.pg_advisory_xact_lock(64219071);
 PERFORM 1 FROM accounting.settings WHERE id=1 FOR UPDATE;
END $function$
;

REVOKE ALL ON TABLE accounting.accounts FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.accounts TO "postgres";

GRANT SELECT ON TABLE accounting.accounts TO "postgres";

GRANT UPDATE ON TABLE accounting.accounts TO "postgres";

GRANT DELETE ON TABLE accounting.accounts TO "postgres";

GRANT TRUNCATE ON TABLE accounting.accounts TO "postgres";

GRANT REFERENCES ON TABLE accounting.accounts TO "postgres";

GRANT TRIGGER ON TABLE accounting.accounts TO "postgres";

GRANT MAINTAIN ON TABLE accounting.accounts TO "postgres";

REVOKE ALL ON TABLE accounting.audit_log FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.audit_log TO "postgres";

GRANT SELECT ON TABLE accounting.audit_log TO "postgres";

GRANT UPDATE ON TABLE accounting.audit_log TO "postgres";

GRANT DELETE ON TABLE accounting.audit_log TO "postgres";

GRANT TRUNCATE ON TABLE accounting.audit_log TO "postgres";

GRANT REFERENCES ON TABLE accounting.audit_log TO "postgres";

GRANT TRIGGER ON TABLE accounting.audit_log TO "postgres";

GRANT MAINTAIN ON TABLE accounting.audit_log TO "postgres";

REVOKE ALL ON TABLE accounting.bank_accounts FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.bank_accounts TO "postgres";

GRANT SELECT ON TABLE accounting.bank_accounts TO "postgres";

GRANT UPDATE ON TABLE accounting.bank_accounts TO "postgres";

GRANT DELETE ON TABLE accounting.bank_accounts TO "postgres";

GRANT TRUNCATE ON TABLE accounting.bank_accounts TO "postgres";

GRANT REFERENCES ON TABLE accounting.bank_accounts TO "postgres";

GRANT TRIGGER ON TABLE accounting.bank_accounts TO "postgres";

GRANT MAINTAIN ON TABLE accounting.bank_accounts TO "postgres";

REVOKE ALL ON TABLE accounting.bank_connections FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.bank_connections TO "postgres";

GRANT SELECT ON TABLE accounting.bank_connections TO "postgres";

GRANT UPDATE ON TABLE accounting.bank_connections TO "postgres";

GRANT DELETE ON TABLE accounting.bank_connections TO "postgres";

GRANT TRUNCATE ON TABLE accounting.bank_connections TO "postgres";

GRANT REFERENCES ON TABLE accounting.bank_connections TO "postgres";

GRANT TRIGGER ON TABLE accounting.bank_connections TO "postgres";

GRANT MAINTAIN ON TABLE accounting.bank_connections TO "postgres";

REVOKE ALL ON TABLE accounting.bank_matches FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.bank_matches TO "postgres";

GRANT SELECT ON TABLE accounting.bank_matches TO "postgres";

GRANT UPDATE ON TABLE accounting.bank_matches TO "postgres";

GRANT DELETE ON TABLE accounting.bank_matches TO "postgres";

GRANT TRUNCATE ON TABLE accounting.bank_matches TO "postgres";

GRANT REFERENCES ON TABLE accounting.bank_matches TO "postgres";

GRANT TRIGGER ON TABLE accounting.bank_matches TO "postgres";

GRANT MAINTAIN ON TABLE accounting.bank_matches TO "postgres";

REVOKE ALL ON TABLE accounting.bank_transactions FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.bank_transactions TO "postgres";

GRANT SELECT ON TABLE accounting.bank_transactions TO "postgres";

GRANT UPDATE ON TABLE accounting.bank_transactions TO "postgres";

GRANT DELETE ON TABLE accounting.bank_transactions TO "postgres";

GRANT TRUNCATE ON TABLE accounting.bank_transactions TO "postgres";

GRANT REFERENCES ON TABLE accounting.bank_transactions TO "postgres";

GRANT TRIGGER ON TABLE accounting.bank_transactions TO "postgres";

GRANT MAINTAIN ON TABLE accounting.bank_transactions TO "postgres";

REVOKE ALL ON TABLE accounting.command_receipts FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.command_receipts TO "postgres";

GRANT SELECT ON TABLE accounting.command_receipts TO "postgres";

GRANT UPDATE ON TABLE accounting.command_receipts TO "postgres";

GRANT DELETE ON TABLE accounting.command_receipts TO "postgres";

GRANT TRUNCATE ON TABLE accounting.command_receipts TO "postgres";

GRANT REFERENCES ON TABLE accounting.command_receipts TO "postgres";

GRANT TRIGGER ON TABLE accounting.command_receipts TO "postgres";

GRANT MAINTAIN ON TABLE accounting.command_receipts TO "postgres";

REVOKE ALL ON TABLE accounting.document_links FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.document_links TO "postgres";

GRANT SELECT ON TABLE accounting.document_links TO "postgres";

GRANT UPDATE ON TABLE accounting.document_links TO "postgres";

GRANT DELETE ON TABLE accounting.document_links TO "postgres";

GRANT TRUNCATE ON TABLE accounting.document_links TO "postgres";

GRANT REFERENCES ON TABLE accounting.document_links TO "postgres";

GRANT TRIGGER ON TABLE accounting.document_links TO "postgres";

GRANT MAINTAIN ON TABLE accounting.document_links TO "postgres";

REVOKE ALL ON TABLE accounting.documents FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.documents TO "postgres";

GRANT SELECT ON TABLE accounting.documents TO "postgres";

GRANT UPDATE ON TABLE accounting.documents TO "postgres";

GRANT DELETE ON TABLE accounting.documents TO "postgres";

GRANT TRUNCATE ON TABLE accounting.documents TO "postgres";

GRANT REFERENCES ON TABLE accounting.documents TO "postgres";

GRANT TRIGGER ON TABLE accounting.documents TO "postgres";

GRANT MAINTAIN ON TABLE accounting.documents TO "postgres";

REVOKE ALL ON TABLE accounting.balance_observations FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.balance_observations TO "postgres";

GRANT SELECT ON TABLE accounting.balance_observations TO "postgres";

GRANT UPDATE ON TABLE accounting.balance_observations TO "postgres";

GRANT DELETE ON TABLE accounting.balance_observations TO "postgres";

GRANT TRUNCATE ON TABLE accounting.balance_observations TO "postgres";

GRANT REFERENCES ON TABLE accounting.balance_observations TO "postgres";

GRANT TRIGGER ON TABLE accounting.balance_observations TO "postgres";

GRANT MAINTAIN ON TABLE accounting.balance_observations TO "postgres";

REVOKE ALL ON TABLE accounting.earned_work FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.earned_work TO "postgres";

GRANT SELECT ON TABLE accounting.earned_work TO "postgres";

GRANT UPDATE ON TABLE accounting.earned_work TO "postgres";

GRANT DELETE ON TABLE accounting.earned_work TO "postgres";

GRANT TRUNCATE ON TABLE accounting.earned_work TO "postgres";

GRANT REFERENCES ON TABLE accounting.earned_work TO "postgres";

GRANT TRIGGER ON TABLE accounting.earned_work TO "postgres";

GRANT MAINTAIN ON TABLE accounting.earned_work TO "postgres";

REVOKE ALL ON TABLE accounting.feed_worker FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.feed_worker TO "postgres";

GRANT SELECT ON TABLE accounting.feed_worker TO "postgres";

GRANT UPDATE ON TABLE accounting.feed_worker TO "postgres";

GRANT DELETE ON TABLE accounting.feed_worker TO "postgres";

GRANT TRUNCATE ON TABLE accounting.feed_worker TO "postgres";

GRANT REFERENCES ON TABLE accounting.feed_worker TO "postgres";

GRANT TRIGGER ON TABLE accounting.feed_worker TO "postgres";

GRANT MAINTAIN ON TABLE accounting.feed_worker TO "postgres";

REVOKE ALL ON TABLE accounting.invoice_payments FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.invoice_payments TO "postgres";

GRANT SELECT ON TABLE accounting.invoice_payments TO "postgres";

GRANT UPDATE ON TABLE accounting.invoice_payments TO "postgres";

GRANT DELETE ON TABLE accounting.invoice_payments TO "postgres";

GRANT TRUNCATE ON TABLE accounting.invoice_payments TO "postgres";

GRANT REFERENCES ON TABLE accounting.invoice_payments TO "postgres";

GRANT TRIGGER ON TABLE accounting.invoice_payments TO "postgres";

GRANT MAINTAIN ON TABLE accounting.invoice_payments TO "postgres";

REVOKE ALL ON TABLE accounting.invoice_sources FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.invoice_sources TO "postgres";

GRANT SELECT ON TABLE accounting.invoice_sources TO "postgres";

GRANT UPDATE ON TABLE accounting.invoice_sources TO "postgres";

GRANT DELETE ON TABLE accounting.invoice_sources TO "postgres";

GRANT TRUNCATE ON TABLE accounting.invoice_sources TO "postgres";

GRANT REFERENCES ON TABLE accounting.invoice_sources TO "postgres";

GRANT TRIGGER ON TABLE accounting.invoice_sources TO "postgres";

GRANT MAINTAIN ON TABLE accounting.invoice_sources TO "postgres";

REVOKE ALL ON TABLE accounting.invoices FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.invoices TO "postgres";

GRANT SELECT ON TABLE accounting.invoices TO "postgres";

GRANT UPDATE ON TABLE accounting.invoices TO "postgres";

GRANT DELETE ON TABLE accounting.invoices TO "postgres";

GRANT TRUNCATE ON TABLE accounting.invoices TO "postgres";

GRANT REFERENCES ON TABLE accounting.invoices TO "postgres";

GRANT TRIGGER ON TABLE accounting.invoices TO "postgres";

GRANT MAINTAIN ON TABLE accounting.invoices TO "postgres";

REVOKE ALL ON TABLE accounting.journal_entries FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.journal_entries TO "postgres";

GRANT SELECT ON TABLE accounting.journal_entries TO "postgres";

GRANT UPDATE ON TABLE accounting.journal_entries TO "postgres";

GRANT DELETE ON TABLE accounting.journal_entries TO "postgres";

GRANT TRUNCATE ON TABLE accounting.journal_entries TO "postgres";

GRANT REFERENCES ON TABLE accounting.journal_entries TO "postgres";

GRANT TRIGGER ON TABLE accounting.journal_entries TO "postgres";

GRANT MAINTAIN ON TABLE accounting.journal_entries TO "postgres";

REVOKE ALL ON TABLE accounting.journal_lines FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.journal_lines TO "postgres";

GRANT SELECT ON TABLE accounting.journal_lines TO "postgres";

GRANT UPDATE ON TABLE accounting.journal_lines TO "postgres";

GRANT DELETE ON TABLE accounting.journal_lines TO "postgres";

GRANT TRUNCATE ON TABLE accounting.journal_lines TO "postgres";

GRANT REFERENCES ON TABLE accounting.journal_lines TO "postgres";

GRANT TRIGGER ON TABLE accounting.journal_lines TO "postgres";

GRANT MAINTAIN ON TABLE accounting.journal_lines TO "postgres";

REVOKE ALL ON TABLE accounting.parties FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.parties TO "postgres";

GRANT SELECT ON TABLE accounting.parties TO "postgres";

GRANT UPDATE ON TABLE accounting.parties TO "postgres";

GRANT DELETE ON TABLE accounting.parties TO "postgres";

GRANT TRUNCATE ON TABLE accounting.parties TO "postgres";

GRANT REFERENCES ON TABLE accounting.parties TO "postgres";

GRANT TRIGGER ON TABLE accounting.parties TO "postgres";

GRANT MAINTAIN ON TABLE accounting.parties TO "postgres";

REVOKE ALL ON TABLE accounting.payee_aliases FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.payee_aliases TO "postgres";

GRANT SELECT ON TABLE accounting.payee_aliases TO "postgres";

GRANT UPDATE ON TABLE accounting.payee_aliases TO "postgres";

GRANT DELETE ON TABLE accounting.payee_aliases TO "postgres";

GRANT TRUNCATE ON TABLE accounting.payee_aliases TO "postgres";

GRANT REFERENCES ON TABLE accounting.payee_aliases TO "postgres";

GRANT TRIGGER ON TABLE accounting.payee_aliases TO "postgres";

GRANT MAINTAIN ON TABLE accounting.payee_aliases TO "postgres";

REVOKE ALL ON TABLE accounting.payroll_runs FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.payroll_runs TO "postgres";

GRANT SELECT ON TABLE accounting.payroll_runs TO "postgres";

GRANT UPDATE ON TABLE accounting.payroll_runs TO "postgres";

GRANT DELETE ON TABLE accounting.payroll_runs TO "postgres";

GRANT TRUNCATE ON TABLE accounting.payroll_runs TO "postgres";

GRANT REFERENCES ON TABLE accounting.payroll_runs TO "postgres";

GRANT TRIGGER ON TABLE accounting.payroll_runs TO "postgres";

GRANT MAINTAIN ON TABLE accounting.payroll_runs TO "postgres";

REVOKE ALL ON TABLE accounting.periods FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.periods TO "postgres";

GRANT SELECT ON TABLE accounting.periods TO "postgres";

GRANT UPDATE ON TABLE accounting.periods TO "postgres";

GRANT DELETE ON TABLE accounting.periods TO "postgres";

GRANT TRUNCATE ON TABLE accounting.periods TO "postgres";

GRANT REFERENCES ON TABLE accounting.periods TO "postgres";

GRANT TRIGGER ON TABLE accounting.periods TO "postgres";

GRANT MAINTAIN ON TABLE accounting.periods TO "postgres";

REVOKE ALL ON TABLE accounting.reconciliation_items FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.reconciliation_items TO "postgres";

GRANT SELECT ON TABLE accounting.reconciliation_items TO "postgres";

GRANT UPDATE ON TABLE accounting.reconciliation_items TO "postgres";

GRANT DELETE ON TABLE accounting.reconciliation_items TO "postgres";

GRANT TRUNCATE ON TABLE accounting.reconciliation_items TO "postgres";

GRANT REFERENCES ON TABLE accounting.reconciliation_items TO "postgres";

GRANT TRIGGER ON TABLE accounting.reconciliation_items TO "postgres";

GRANT MAINTAIN ON TABLE accounting.reconciliation_items TO "postgres";

REVOKE ALL ON TABLE accounting.reconciliations FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.reconciliations TO "postgres";

GRANT SELECT ON TABLE accounting.reconciliations TO "postgres";

GRANT UPDATE ON TABLE accounting.reconciliations TO "postgres";

GRANT DELETE ON TABLE accounting.reconciliations TO "postgres";

GRANT TRUNCATE ON TABLE accounting.reconciliations TO "postgres";

GRANT REFERENCES ON TABLE accounting.reconciliations TO "postgres";

GRANT TRIGGER ON TABLE accounting.reconciliations TO "postgres";

GRANT MAINTAIN ON TABLE accounting.reconciliations TO "postgres";

REVOKE ALL ON TABLE accounting.registers FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.registers TO "postgres";

GRANT SELECT ON TABLE accounting.registers TO "postgres";

GRANT UPDATE ON TABLE accounting.registers TO "postgres";

GRANT DELETE ON TABLE accounting.registers TO "postgres";

GRANT TRUNCATE ON TABLE accounting.registers TO "postgres";

GRANT REFERENCES ON TABLE accounting.registers TO "postgres";

GRANT TRIGGER ON TABLE accounting.registers TO "postgres";

GRANT MAINTAIN ON TABLE accounting.registers TO "postgres";

REVOKE ALL ON TABLE accounting.report_snapshots FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.report_snapshots TO "postgres";

GRANT SELECT ON TABLE accounting.report_snapshots TO "postgres";

GRANT UPDATE ON TABLE accounting.report_snapshots TO "postgres";

GRANT DELETE ON TABLE accounting.report_snapshots TO "postgres";

GRANT TRUNCATE ON TABLE accounting.report_snapshots TO "postgres";

GRANT REFERENCES ON TABLE accounting.report_snapshots TO "postgres";

GRANT TRIGGER ON TABLE accounting.report_snapshots TO "postgres";

GRANT MAINTAIN ON TABLE accounting.report_snapshots TO "postgres";

REVOKE ALL ON TABLE accounting.rules FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.rules TO "postgres";

GRANT SELECT ON TABLE accounting.rules TO "postgres";

GRANT UPDATE ON TABLE accounting.rules TO "postgres";

GRANT DELETE ON TABLE accounting.rules TO "postgres";

GRANT TRUNCATE ON TABLE accounting.rules TO "postgres";

GRANT REFERENCES ON TABLE accounting.rules TO "postgres";

GRANT TRIGGER ON TABLE accounting.rules TO "postgres";

GRANT MAINTAIN ON TABLE accounting.rules TO "postgres";

REVOKE ALL ON TABLE accounting.settings FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.settings TO "postgres";

GRANT SELECT ON TABLE accounting.settings TO "postgres";

GRANT UPDATE ON TABLE accounting.settings TO "postgres";

GRANT DELETE ON TABLE accounting.settings TO "postgres";

GRANT TRUNCATE ON TABLE accounting.settings TO "postgres";

GRANT REFERENCES ON TABLE accounting.settings TO "postgres";

GRANT TRIGGER ON TABLE accounting.settings TO "postgres";

GRANT MAINTAIN ON TABLE accounting.settings TO "postgres";

REVOKE ALL ON TABLE accounting.tax_adjustments FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.tax_adjustments TO "postgres";

GRANT SELECT ON TABLE accounting.tax_adjustments TO "postgres";

GRANT UPDATE ON TABLE accounting.tax_adjustments TO "postgres";

GRANT DELETE ON TABLE accounting.tax_adjustments TO "postgres";

GRANT TRUNCATE ON TABLE accounting.tax_adjustments TO "postgres";

GRANT REFERENCES ON TABLE accounting.tax_adjustments TO "postgres";

GRANT TRIGGER ON TABLE accounting.tax_adjustments TO "postgres";

GRANT MAINTAIN ON TABLE accounting.tax_adjustments TO "postgres";

REVOKE ALL ON TABLE accounting.tax_links FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.tax_links TO "postgres";

GRANT SELECT ON TABLE accounting.tax_links TO "postgres";

GRANT UPDATE ON TABLE accounting.tax_links TO "postgres";

GRANT DELETE ON TABLE accounting.tax_links TO "postgres";

GRANT TRUNCATE ON TABLE accounting.tax_links TO "postgres";

GRANT REFERENCES ON TABLE accounting.tax_links TO "postgres";

GRANT TRIGGER ON TABLE accounting.tax_links TO "postgres";

GRANT MAINTAIN ON TABLE accounting.tax_links TO "postgres";

REVOKE ALL ON TABLE accounting.tax_mappings FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE accounting.tax_mappings TO "postgres";

GRANT SELECT ON TABLE accounting.tax_mappings TO "postgres";

GRANT UPDATE ON TABLE accounting.tax_mappings TO "postgres";

GRANT DELETE ON TABLE accounting.tax_mappings TO "postgres";

GRANT TRUNCATE ON TABLE accounting.tax_mappings TO "postgres";

GRANT REFERENCES ON TABLE accounting.tax_mappings TO "postgres";

GRANT TRIGGER ON TABLE accounting.tax_mappings TO "postgres";

GRANT MAINTAIN ON TABLE accounting.tax_mappings TO "postgres";

REVOKE ALL ON TABLE public.business_profile FROM PUBLIC, anon, authenticated, service_role;

GRANT INSERT ON TABLE public.business_profile TO "postgres";

GRANT SELECT ON TABLE public.business_profile TO "postgres";

GRANT UPDATE ON TABLE public.business_profile TO "postgres";

GRANT DELETE ON TABLE public.business_profile TO "postgres";

GRANT TRUNCATE ON TABLE public.business_profile TO "postgres";

GRANT REFERENCES ON TABLE public.business_profile TO "postgres";

GRANT TRIGGER ON TABLE public.business_profile TO "postgres";

GRANT MAINTAIN ON TABLE public.business_profile TO "postgres";

GRANT INSERT ON TABLE public.business_profile TO "authenticated";

GRANT SELECT ON TABLE public.business_profile TO "authenticated";

GRANT UPDATE ON TABLE public.business_profile TO "authenticated";

GRANT DELETE ON TABLE public.business_profile TO "authenticated";

REVOKE ALL ON FUNCTION accounting.accrual_lines(jsonb, date[]) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.accrual_lines(jsonb, date[]) TO "postgres";

REVOKE ALL ON FUNCTION accounting.accrual_summary(jsonb, date, date, date[]) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.accrual_summary(jsonb, date, date, date[]) TO "postgres";

REVOKE ALL ON FUNCTION accounting.apply_treatment(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.apply_treatment(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.attention(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.attention(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.attention(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.balance_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.balance_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.balance_off_since(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.balance_off_since(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.bank_review(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.bank_review(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.bank_review(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.banking_command(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.banking_command(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.banking_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.banking_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.books_package(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.books_package(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.books_package(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION business_profile_get() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION business_profile_get() TO "postgres";

GRANT EXECUTE ON FUNCTION business_profile_get() TO "authenticated";

REVOKE ALL ON FUNCTION business_profile_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION business_profile_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.breakdown(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.breakdown(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.breakdown(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.breakdown_amounts(numeric,numeric,bigint,numeric,numeric,boolean) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.breakdown_amounts(numeric,numeric,bigint,numeric,numeric,boolean) TO "postgres";

REVOKE ALL ON FUNCTION accounting.cash_lines(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.cash_lines(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.close_checklist(date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.close_checklist(date) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.close_checklist(date) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.close_command(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.close_command(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.category_stamp(jsonb,jsonb,text,uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.category_stamp(jsonb,jsonb,text,uuid,uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.close_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.close_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.contact_name_key(text) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.contact_name_key(text) TO "postgres";

REVOKE ALL ON FUNCTION accounting.contact_top_categories() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.contact_top_categories() TO "postgres";

REVOKE ALL ON FUNCTION accounting.context(text,jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.context(text,jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.context(text,jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.contractor_report(integer,date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.contractor_report(integer,date) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.contractor_report(integer,date) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.descriptor_key(text) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.descriptor_key(text) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.descriptor_key(text) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.document_access(text,boolean) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.document_access(text,boolean) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.document_access(text,boolean) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.documents(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.documents(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.documents(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.entry_lines(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.entry_lines(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.entry_detail(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.entry_detail(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.entry_detail(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_push_plan(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_push_plan(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_retire_dead(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_retire_dead(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.invoice_sync_server(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.invoice_sync_server(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.invoice_sync_server(jsonb) TO "service_role";

REVOKE ALL ON FUNCTION accounting.ledger(uuid,date,date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.ledger(uuid,date,date) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.ledger(uuid,date,date) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.ledger_command(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.ledger_command(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.lines_key(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.lines_key(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.match_review() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.match_review() TO "postgres";

REVOKE ALL ON FUNCTION accounting.operate(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.operate(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.operate(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.payroll(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.payroll(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.payroll(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.payroll_plan(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.payroll_plan(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.prior_choice(jsonb,bigint) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.prior_choice(jsonb,bigint) TO "postgres";

REVOKE ALL ON FUNCTION accounting.prior_summary(text,uuid,integer) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.prior_summary(text,uuid,integer) TO "postgres";

REVOKE ALL ON FUNCTION accounting.prior_treatment(text,uuid,integer) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.prior_treatment(text,uuid,integer) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.prior_treatment(text,uuid,integer) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.receivables(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.receivables(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.receivables(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.reconciliation_status(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.reconciliation_status(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.reconciliation_status(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.record_audit() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.record_audit() TO "postgres";

REVOKE ALL ON FUNCTION accounting.recurring(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.recurring(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.recurring(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.register_command(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.register_command(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.register_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.register_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.register_plan(uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.register_plan(uuid,jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.registers(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.registers(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.registers(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.report(text,jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.report(text,jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.report(text,jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.report_command(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.report_command(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.report_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.report_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.report_lines(text,jsonb,uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.report_lines(text,jsonb,uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.report_lines(text,jsonb,uuid) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.report_source(jsonb, date[]) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.report_source(jsonb, date[]) TO "postgres";

REVOKE ALL ON FUNCTION accounting.report_validate(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.report_validate(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.require_open(date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.require_open(date) TO "postgres";

REVOKE ALL ON FUNCTION accounting.require_owner() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.require_owner() TO "postgres";

REVOKE ALL ON FUNCTION accounting.require_reader() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.require_reader() TO "postgres";

REVOKE ALL ON FUNCTION accounting.revision() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.revision() TO "postgres";

REVOKE ALL ON FUNCTION accounting.work_signal() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.work_signal() TO "postgres";

REVOKE ALL ON FUNCTION accounting.api_key_allows(uuid,text) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.api_key_allows(uuid,text) TO "postgres";

REVOKE ALL ON FUNCTION accounting.payees_list() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.payees_list() TO "postgres";

REVOKE ALL ON FUNCTION accounting.rules_list() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.rules_list() TO "postgres";

REVOKE ALL ON FUNCTION accounting.rule_candidate(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.rule_candidate(uuid,uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.rule_evidence(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.rule_evidence(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.rules_preview(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.rules_preview(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.rules_preview(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.search_terms(text) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.search_terms(text) TO "postgres";

REVOKE ALL ON FUNCTION accounting.setup_status(integer,date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.setup_status(integer,date) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.setup_status(integer,date) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.snapshot_read(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.snapshot_read(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.snapshot_read(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.support_report(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.support_report(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.support_report(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.sync_server(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.sync_server(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.sync_server(jsonb) TO "service_role";

REVOKE ALL ON FUNCTION accounting.tax_command(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.tax_command(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.tax_guard() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.tax_guard() TO "postgres";

REVOKE ALL ON FUNCTION accounting.tax_lines(integer,date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.tax_lines(integer,date) TO "postgres";

REVOKE ALL ON FUNCTION accounting.tax_link(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.tax_link(uuid) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.tax_link(uuid) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.tax_refresh_server(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.tax_refresh_server(jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.tax_refresh_server(jsonb) TO "service_role";

REVOKE ALL ON FUNCTION accounting.tax_source(integer,date) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.tax_source(integer,date) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.tax_source(integer,date) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.transactions(jsonb,jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.transactions(jsonb,jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.transactions(jsonb,jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.transfer_candidate(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.transfer_candidate(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.transfer_convert(jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.transfer_convert(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION accounting.transfer_legs() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.transfer_legs() TO "postgres";

REVOKE ALL ON FUNCTION accounting.transfer_pair(uuid,uuid,text) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.transfer_pair(uuid,uuid,text) TO "postgres";

REVOKE ALL ON FUNCTION accounting.transfer_unpair(uuid) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.transfer_unpair(uuid) TO "postgres";

REVOKE ALL ON FUNCTION accounting.usd_text(numeric) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.usd_text(numeric) TO "postgres";

REVOKE ALL ON FUNCTION accounting.workspace(date,date,text) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.workspace(date,date,text) TO "postgres";

GRANT EXECUTE ON FUNCTION accounting.workspace(date,date,text) TO "authenticated";

REVOKE ALL ON FUNCTION accounting.write_lock() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION accounting.write_lock() TO "postgres";

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.accounts FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.accounts FOR EACH ROW EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.accounts FOR EACH STATEMENT EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE ON accounting.audit_log FOR EACH ROW EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.bank_accounts FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_accounts FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_accounts FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.bank_connections FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_connections FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_connections FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.bank_matches FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_matches FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER match_review AFTER INSERT OR DELETE ON accounting.bank_matches FOR EACH ROW EXECUTE FUNCTION accounting.match_review();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_matches FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.bank_transactions FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_transactions FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.bank_transactions FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER business_profile_guard BEFORE INSERT OR DELETE OR UPDATE ON public.business_profile FOR EACH ROW EXECUTE FUNCTION business_profile_guard();

CREATE TRIGGER business_profile_lock BEFORE INSERT OR DELETE OR UPDATE ON public.business_profile FOR EACH STATEMENT EXECUTE FUNCTION business_profile_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.command_receipts FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE ON accounting.command_receipts FOR EACH ROW EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.document_links FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.document_links FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.document_links FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.documents FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.documents FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.documents FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.earned_work FOR EACH ROW EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.earned_work FOR EACH STATEMENT EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.invoice_payments FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.invoice_payments FOR EACH ROW EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.invoice_payments FOR EACH STATEMENT EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.invoice_sources FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.invoice_sources FOR EACH ROW EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.invoice_sources FOR EACH STATEMENT EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.invoices FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.invoices FOR EACH ROW EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.invoices FOR EACH STATEMENT EXECUTE FUNCTION accounting.invoice_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.journal_entries FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER bank_entry_date_guard BEFORE INSERT OR UPDATE ON accounting.journal_entries FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE CONSTRAINT TRIGGER entry_balance AFTER INSERT OR UPDATE ON accounting.journal_entries DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION accounting.balance_guard();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.journal_entries FOR EACH ROW EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER payroll_reversal_guard BEFORE INSERT ON accounting.journal_entries FOR EACH ROW EXECUTE FUNCTION accounting.register_guard();

CREATE TRIGGER reconciliation_reopen AFTER INSERT OR UPDATE ON accounting.journal_entries FOR EACH ROW EXECUTE FUNCTION accounting.close_guard();

CREATE TRIGGER register_balance_guard AFTER INSERT OR UPDATE ON accounting.journal_entries FOR EACH ROW EXECUTE FUNCTION accounting.register_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.journal_entries FOR EACH STATEMENT EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.journal_lines FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER bank_line_match_guard BEFORE DELETE OR UPDATE ON accounting.journal_lines FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.journal_lines FOR EACH ROW EXECUTE FUNCTION accounting.guard();

CREATE CONSTRAINT TRIGGER line_balance AFTER INSERT OR DELETE OR UPDATE ON accounting.journal_lines DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION accounting.balance_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.journal_lines FOR EACH STATEMENT EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.parties FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.parties FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.parties FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.payee_aliases FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.payee_aliases FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.payee_aliases FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.payroll_runs FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.payroll_runs FOR EACH ROW EXECUTE FUNCTION accounting.register_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.payroll_runs FOR EACH STATEMENT EXECUTE FUNCTION accounting.register_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.periods FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.periods FOR EACH ROW EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.periods FOR EACH STATEMENT EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.reconciliation_items FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.reconciliation_items FOR EACH ROW EXECUTE FUNCTION accounting.close_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.reconciliation_items FOR EACH STATEMENT EXECUTE FUNCTION accounting.close_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.reconciliations FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.reconciliations FOR EACH ROW EXECUTE FUNCTION accounting.close_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.reconciliations FOR EACH STATEMENT EXECUTE FUNCTION accounting.close_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.registers FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.registers FOR EACH ROW EXECUTE FUNCTION accounting.register_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.registers FOR EACH STATEMENT EXECUTE FUNCTION accounting.register_guard();

CREATE TRIGGER audit AFTER INSERT ON accounting.report_snapshots FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE DELETE OR UPDATE ON accounting.report_snapshots FOR EACH ROW EXECUTE FUNCTION accounting.report_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.rules FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.rules FOR EACH ROW EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.rules FOR EACH STATEMENT EXECUTE FUNCTION accounting.banking_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.settings FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.settings FOR EACH ROW EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER write_lock BEFORE INSERT OR DELETE OR UPDATE ON accounting.settings FOR EACH STATEMENT EXECUTE FUNCTION accounting.guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.tax_adjustments FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.tax_adjustments FOR EACH ROW EXECUTE FUNCTION accounting.tax_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.tax_links FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.tax_links FOR EACH ROW EXECUTE FUNCTION accounting.tax_guard();

CREATE TRIGGER audit AFTER INSERT OR DELETE OR UPDATE ON accounting.tax_mappings FOR EACH ROW EXECUTE FUNCTION accounting.record_audit();

CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON accounting.tax_mappings FOR EACH ROW EXECUTE FUNCTION accounting.tax_guard();

CREATE POLICY "business_profile_delete" ON public.business_profile AS PERMISSIVE FOR DELETE TO "authenticated" USING ((SELECT public.has_permission('settings.manage')));

CREATE POLICY "business_profile_insert" ON public.business_profile AS PERMISSIVE FOR INSERT TO "authenticated" WITH CHECK ((SELECT public.has_permission('settings.manage')));

CREATE POLICY "business_profile_read" ON public.business_profile AS PERMISSIVE FOR SELECT TO "authenticated" USING ((public.current_team_member_id() IS NOT NULL));

CREATE POLICY "business_profile_update" ON public.business_profile AS PERMISSIVE FOR UPDATE TO "authenticated" USING ((SELECT public.has_permission('settings.manage'))) WITH CHECK ((SELECT public.has_permission('settings.manage')));

CREATE POLICY "accounting_private_read" ON storage.objects AS PERMISSIVE FOR SELECT TO "authenticated" USING (((bucket_id = 'accounting-private'::text) AND accounting.document_access(name)));

CREATE POLICY "accounting_private_upload" ON storage.objects AS PERMISSIVE FOR INSERT TO "authenticated" WITH CHECK (((bucket_id = 'accounting-private'::text) AND accounting.document_access(name, true)));

INSERT INTO public.business_profile(legal_name,entity_type,tax_classification) VALUES ('Valiance Media LLC','llc','s_corp');

INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types) VALUES ('accounting-private','accounting-private','f','26214400','{application/pdf,image/png,image/jpeg,image/webp,text/csv,application/zip,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet}');

SET check_function_bodies = true;

-- ACCOUNTING CATALOG END
