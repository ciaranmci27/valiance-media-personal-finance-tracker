import "server-only";
import { createClient } from "@/lib/supabase/server";
import { sessionUser } from "@/lib/supabase/session-user";
import { ACCOUNTING_ENABLED } from "@/lib/env";
import { isDemoMode } from "@/lib/demo";
import { localAccountingTestClient } from "./local-test-client";
import type { AccountingRpc } from "./read";
import { closeRefusal } from "../account-close";

/**
 * The signed-in session's accounting schema, before any books check; the
 * local fixture database stands in for it in tests.
 */
async function signedInAccounting() {
  if (!ACCOUNTING_ENABLED)
    throw new Error("Accounting writes are unavailable.");
  const testClient = localAccountingTestClient();
  if (testClient) return { accounting: testClient, fixture: true };
  if (isDemoMode()) throw new Error("Accounting writes are unavailable.");
  const client = await createClient();
  if (!(await sessionUser(client)))
    throw new Error("Sign in to access accounting.");
  return { accounting: client.schema("accounting"), fixture: false };
}

/**
 * For reads made only through `readAccounting`, whose type admits nothing but
 * RPC calls. Every accounting RPC runs `accounting.require_owner()` itself and
 * raises ACCT_FORBIDDEN for a session without the books (see
 * `isAccountingForbidden`), so the separate session probe `accountingClient`
 * makes first would be a second database round trip for the same check.
 */
export async function accountingReader(): Promise<AccountingRpc> {
  return (await signedInAccounting()).accounting;
}

/** The read was refused by the books' owner check. */
export function isAccountingForbidden(error: { message: string }): boolean {
  return /ACCT_FORBIDDEN/.test(error.message);
}

export async function accountingClient() {
  const { accounting, fixture } = await signedInAccounting();
  if (fixture) return accounting;
  const { error } = await accounting.rpc("context", {
    view: "session",
    params: {},
  });
  if (error) throw new Error("The books are not set up for this account.");
  return accounting;
}

export function accountingError(message: string): string {
  // Close refusals carry the amount or count, so they read as a sentence.
  const refusal = closeRefusal(message);
  if (refusal) return refusal;
  const known: Record<string, string> = {
    ACCT_CLOSE_DATE: "Choose a closing date that is not in the future.",
    ACCT_CLOSE_KIND:
      "Only bank, card and cash accounts can be closed. Archive other accounts instead.",
    accounts_closed_kind_check:
      "Reopen this account before changing what kind of account it is.",
    ACCT_ACCOUNT_CLOSED:
      "This account is closed. Date it on or before its closing day, or reopen the account on the Accounts screen.",
    ACCT_FEED_CURRENCY: "Only USD accounts can feed the books.",
    bank_accounts_one_open_link:
      "That account already has a bank feed. Use Link to an existing account to move it to this one.",
    ACCT_CORRECTION_LINKED:
      "Use this transaction's payroll, transfer, register or reconciliation workflow to change it. No changes were saved.",
    ACCT_PATRIOT_CHANGED:
      "The books changed since the preview. Refresh the preview before importing. No payrolls from this request were saved.",
    ACCT_GUSTO_CHANGED:
      "The books changed since the preview. Refresh the preview before importing. No payrolls from this request were saved.",
    ACCT_GUSTO_GROUP_CHOICE:
      "Payrolls that share one entry in your books are imported together. Choose the same option for each of them.",
    ACCT_PAYROLL_ENTRY_SHARED:
      "Several payrolls are linked to this entry. Undo their import in Payroll before changing or deleting it.",
    ACCT_TAX_RANGE:
      "Choose a cutoff inside the tax year that is not in the future.",
    ACCT_TAX_CONCEPT: "Choose a treatment that fits this account type.",
    ACCT_ACCOUNT_NOT_FOUND: "That account no longer exists.",
    ACCT_TAX_MAPPING:
      "Choose a tax concept and deductible percentage appropriate for this income or expense account.",
    ACCT_PAYROLL_EVIDENCE:
      "Attach the verified payroll register and confirm that its amounts and mappings agree.",
    ACCT_CATEGORY_REQUIRED:
      "Choose a category for every amount before marking the transaction reviewed.",
    ACCT_RESTORE_UNAVAILABLE:
      "This transaction is not available to restore. It may already have been restored or edited. Refresh the list.",
    ACCT_RESTORE_DATE: "Choose a restore date on or after the deletion date.",
    ACCT_RESTORE_WORKFLOW:
      "Restore this through its linked payroll, transfer, or asset/loan workflow. For an undone payroll import, upload the report again.",
    ACCT_IMPORT_UNDO_UNAVAILABLE:
      "Only an active payroll import can be undone. Refresh to see its current status.",
    ACCT_IMPORT_UNDO_LINKED:
      "Resolve the linked bank payments or reconciliation before undoing this import.",
    ACCT_FEED_MAPPING:
      "Discover the current accounts, review ownership, and map each company account before enabling its feed.",
    ACCT_FEED_BUSY:
      "A bank sync is running. Wait for it to finish before changing its mapping.",
    ACCT_LATER_PERIOD_LOCKED:
      "Reopen the affected month and its later closes before changing this financial history.",
    ACCT_BANK_ACCOUNT_REQUIRED:
      "Choose an active bank or card account in the account settings.",
    ACCT_TRANSFER_ALREADY_LINKED:
      "A selected entry already belongs to a transfer group.",
    ACCT_OWNER_ONLY: "Only the owner can convert transactions into a transfer.",
    ACCT_TRANSIT_REQUIRED:
      "Choose a Transfers in transit account on the Accounts screen first.",
    ACCT_TRANSFER_SIDE_STATUS:
      "One of these transactions was deleted or replaced. Refresh and pick its current version.",
    ACCT_TRANSFER_SIDE_SHAPE:
      "Each side must be one movement on one bank, card or cash account. Split transactions cannot be converted.",
    ACCT_TRANSFER_SAME_ACCOUNT:
      "Both sides are on the same account. Pick the movement on the other account.",
    ACCT_TRANSFER_AMOUNT:
      "The two amounts differ. A transfer moves the same amount out of one account and into the other.",
    ACCT_TRANSFER_DIRECTION:
      "These cannot be one transfer: money must leave one account and arrive in the other.",
    ACCT_TRANSFER_CHANGED:
      "One of these transactions changed after the preview. Refresh and check it again.",
    ACCT_TRANSFER_PAIR_CONFIRM:
      "This is one side of a proposed transfer. Confirm the transfer, or choose Not a transfer first.",
    ACCT_TRANSFER_NOT_PAIRED:
      "This transfer proposal is no longer open. Refresh the books.",
    ACCT_TRANSFER_REVERSE_TOGETHER:
      "Delete the transfer from either leg in Transactions. Both legs are deleted together.",
    ACCT_ACCOUNT_KIND:
      "Bank and cash accounts must be assets. Credit cards must be liabilities.",
    ACCT_ACCOUNT_IN_USE:
      "An account with transactions cannot change its financial type or system purpose.",
    ACCT_CHART_EXISTS:
      "Accounts already exist. Map your history to the current chart instead of seeding another chart.",
    ACCT_DOCUMENT_UNAVAILABLE:
      "Upload the evidence file before linking or completing it.",
    ACCT_INVALID_ROLES: "Choose at least one role for this contact.",
    ACCT_INVALID_MERGE:
      "Choose another contact to keep, one that is not archived.",
    parties_name_key_unique:
      "A contact with this name already exists. Use that one, or merge the two.",
    ACCT_NOT_FOUND: "This record is unavailable. Refresh the books.",
    ACCT_POSTED_REQUIRED: "Choose a posted entry for this match.",
    ACCT_UNBALANCED:
      "Debits and credits must balance, with at least two lines, before posting.",
    ACCT_STALE_REVISION:
      "The books changed after this review. Refresh the report before continuing.",
    ACCT_STALE_VERSION:
      "This record changed. Refresh and review the latest version before saving.",
    ACCT_PERIOD_LOCKED:
      "This date belongs to a locked month. Choose a date in an open month.",
    ACCT_IMMUTABLE:
      "Reviewed or deleted transactions cannot be changed in place. Edit one to save a new version.",
    ACCT_ALREADY_REVERSED: "This transaction was already deleted.",
    ACCT_IDEMPOTENCY_CONFLICT:
      "This request changed after submission. Review it and try again.",
    ACCT_ACCOUNT_ARCHIVED: "An account on this entry is archived.",
    ACCT_RULE_INELIGIBLE:
      "One of the selected drafts no longer qualifies. Refresh the preview and review its exception.",
    ACCT_RULE_NOT_SUGGESTED:
      "This rule is already yours, so it cannot be dismissed. Pause it instead.",
    ACCT_RULE_IN_USE:
      "This rule has been switched on or has filled transactions, so it stays in the books. Pause it instead.",
    ACCT_BANK_SOURCE_CHANGED:
      "The bank side of this transaction (date, account and amount) comes from the bank and cannot change. Edit the category, description or payee instead.",
    ACCT_REASON_REQUIRED: "Provide a reason for this change.",
    ACCT_INVALID_SOURCE_URL:
      "Use the invoicing app's public HTTPS address, without a port, query or trailing path segment.",
    ACCT_SOURCE_EXISTS: "That invoicing app is already connected.",
    ACCT_SOURCE_KEY_REQUIRED: "Paste an API key to connect.",
    ACCT_INVALID_ACCOUNT_MAP:
      "Choose an income account for each kind of invoice line (reimbursements may use an expense account).",
    ACCT_INVALID_PARTY_MAP:
      "Choose a client contact for each project. Approve suggested contacts first.",
    ACCT_INVALID_ACCRUAL_START:
      "The accrual view starts on the first of a month.",
    ACCT_ACCRUAL_ACCOUNT:
      "That account belongs to the accrual view and never takes entries. Choose another account.",
    ACCT_LINK_DEPOSIT_REQUIRED:
      "Only money into a bank or cash account can pay an invoice.",
    ACCT_LINK_INVOICE_NOT_OPEN:
      "That invoice is not open: it is a draft, voided, gone from the invoicing app or already fully linked.",
    ACCT_LINK_EXCEEDS_INVOICE: "That is more than the invoice still owes.",
    ACCT_LINK_EXCEEDS_DEPOSIT:
      "That is more than this deposit has left to apply.",
    ACCT_LINK_EXISTS: "This deposit is already linked to that invoice.",
    ACCT_SETTLE_NOT_PAID:
      "The invoicing app shows no payment on this invoice that the books still need to book. A write-off also needs it paid in full there. Fix it there; the next sync updates the books.",
    ACCT_SETTLE_NOTHING_OWED: "The books already explain this invoice in full.",
    ACCT_SETTLE_EXISTS:
      "This invoice is already settled in the books. Undo that first.",
    ACCT_SETTLE_UNDO_REQUIRED:
      "This entry settled an invoice. Use Undo on its invoice link, then settle the invoice again if needed.",
    ACCT_SETTLE_OVER_CAP:
      "That leaves more than the smaller of $5 or 1% of the invoice to write off. Link the right deposit instead.",
    ACCT_SETTLE_DEPOSIT_REQUIRED:
      "A write-off finishes a payment the books hold. Link the deposit first.",
    ACCT_SETTLE_UNMAPPED:
      "Choose an income account for each kind of line on this invoice in the invoicing app connection first.",
    ACCT_OWNER_ACCOUNT_REQUIRED:
      "Choose the owner equity account this payment is drawn from.",
    ACCT_OWNER_ACCOUNT_INVALID:
      "Choose an owner equity account for a payment made to you personally.",
    ACCT_FORBIDDEN: "Your account does not have access to the books.",
  };
  for (const [code, text] of Object.entries(known))
    if (message.includes(code)) return text;
  return "The operation could not be completed. Refresh the books and check the entry before retrying.";
}
