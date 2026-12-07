"use client";
import { useState } from "react";
import { ExternalLink, ReceiptText } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Select } from "@/components/ui/inputs/Select";
import { MaskedValue } from "@/components/ui/masked-value";
import type { WorkflowCommand } from "@/lib/accounting/workflows";
import type {
  ReceivablesView,
  UnsettledInvoice,
} from "@/lib/accounting/receivables";
import { dateLabel, dateShortLabel, money } from "./format";
import { useAccountingCommand } from "./use-accounting-command";

/** Rows shown before "Show all"; the rest wait one click away. */
const FIRST_ROWS = 3;

/**
 * Invoices whose payment in the invoicing app, a week old or more, no deposit
 * explains, paid in full or only part paid, each with the answer it most
 * likely needs: link the near deposit (writing off the few cents it is short
 * on an invoice paid in full), or book the payment as paid to the owner
 * personally. A settle makes one posted entry the transaction itself can
 * undo; a wrong payment is fixed in the invoicing app instead.
 */
export function UnsettledInvoices({
  view,
  demo,
  onSaved,
}: {
  view: ReceivablesView;
  demo: boolean;
  onSaved: (command?: WorkflowCommand) => Promise<void> | void;
}) {
  const rows = view.unsettled ?? [];
  const [confirming, setConfirming] = useState<string | null>(null);
  const [drawAccount, setDrawAccount] = useState("");
  const [showAll, setShowAll] = useState(false);
  const command = useAccountingCommand(onSaved);
  if (rows.length === 0) return null;

  const owner = view.owner_account ?? null;
  const ownerChoices = view.owner_accounts ?? [];
  const shown = showAll ? rows : rows.slice(0, FIRST_ROWS);
  const baseUrl = (sourceId: string) =>
    view.sources.find((s) => s.id === sourceId)?.base_url ?? null;

  function settle(
    row: UnsettledInvoice,
    mode: "owner" | "shortfall",
    extra: { entry_id?: string; account_id?: string } = {},
  ) {
    return command
      .execute({
        type: "invoice.settle",
        id: crypto.randomUUID(),
        invoice_id: row.invoice_id,
        expected_version: row.version,
        mode,
        ...extra,
      })
      .then((saved) => {
        if (saved) setConfirming(null);
      });
  }

  /** A part paid invoice just links its deposit for what the deposit has left; no write-off. */
  function linkDeposit(row: UnsettledInvoice) {
    if (!row.deposit) return;
    return command.execute({
      type: "invoice.link",
      id: crypto.randomUUID(),
      entry_id: row.deposit.entry_id,
      expected_version: row.deposit.version,
      allocations: [
        { invoice_id: row.invoice_id, amount_cents: row.deposit.amount_cents },
      ],
    });
  }

  function paidLine(row: UnsettledInvoice) {
    const when = `Paid ${dateShortLabel(row.paid_date)}`;
    if (!row.paid_in_full)
      return `Part paid ${dateShortLabel(row.paid_date)} · ${row.deposit ? "deposit not linked" : "no deposit"}`;
    if (row.writeoff_cents !== null && row.writeoff_cents !== "0")
      return `${when} · deposit ${money(row.writeoff_cents)} short`;
    return row.writeoff_cents === "0"
      ? `${when} · deposit not linked`
      : `${when} · no deposit`;
  }

  function shortfallLabel(row: UnsettledInvoice) {
    const off = row.writeoff_cents ?? "0";
    if (!row.deposit) return `Write off ${money(off)}`;
    return off === "0"
      ? "Link deposit"
      : `Link deposit, write off ${money(off)}`;
  }

  return (
    <section aria-labelledby="unsettled-invoices" className="-mx-2 mb-3">
      <div className="flex items-baseline justify-between gap-2 px-2 pb-1">
        <h3
          id="unsettled-invoices"
          className="text-[11px] font-semibold uppercase tracking-[0.12em] text-muted-foreground"
        >
          Paid, no deposit
        </h3>
        <span className="text-xs tabular-nums text-muted-foreground">
          {rows.length === 1 ? "1 invoice" : `${rows.length} invoices`}
        </span>
      </div>
      <ul className="space-y-0.5">
        {shown.map((row) => {
          const url = baseUrl(row.source_id);
          const draw =
            owner?.id ?? (confirming === row.invoice_id ? drawAccount : "");
          return (
            <li key={row.invoice_id} className="rounded-lg px-2 py-2">
              <div className="flex items-center gap-3">
                <span
                  aria-hidden="true"
                  className="flex size-8 shrink-0 items-center justify-center rounded-full bg-copper/15 text-copper"
                >
                  <ReceiptText size={15} />
                </span>
                <span className="min-w-0 flex-1">
                  <span className="block truncate text-sm font-medium">
                    {row.number || "Invoice"}
                    <span aria-hidden="true"> · </span>
                    {row.party_name || row.customer_name || row.project_name}
                  </span>
                  <span className="block truncate text-xs text-muted-foreground">
                    {paidLine(row)}
                  </span>
                </span>
                <span className="shrink-0 text-sm font-medium tabular-nums">
                  <MaskedValue value={money(row.unexplained_cents)} />
                </span>
              </div>
              {confirming === row.invoice_id ? (
                <div className="mt-2 space-y-3 rounded-lg bg-[rgba(var(--ink),0.04)] p-3 sm:ml-11">
                  <p className="text-xs leading-relaxed">
                    Books {money(row.unexplained_cents)} as income on{" "}
                    {dateLabel(row.paid_date)}
                    {owner
                      ? `, and the same amount as a draw from ${owner.name}.`
                      : ", and the same amount as a draw from the account you choose."}{" "}
                    <span className="text-muted-foreground">
                      Undo it from the transaction any time.
                    </span>
                  </p>
                  {!owner && (
                    <Select
                      label="Drawn from"
                      visibleLabel="Drawn from"
                      size="sm"
                      value={drawAccount}
                      placeholder="Choose an owner equity account"
                      emptyText="No owner equity accounts. Add one in Accounts."
                      options={ownerChoices.map((a) => ({
                        value: a.id,
                        label: a.name,
                      }))}
                      onChange={setDrawAccount}
                    />
                  )}
                  <div className="flex flex-wrap justify-end gap-2">
                    <Button
                      type="button"
                      size="sm"
                      variant="ghost"
                      onClick={() => setConfirming(null)}
                    >
                      Cancel
                    </Button>
                    <Button
                      type="button"
                      size="sm"
                      disabled={demo || command.busy || !draw}
                      loading={command.busy}
                      onClick={() =>
                        void settle(
                          row,
                          "owner",
                          owner ? {} : { account_id: drawAccount },
                        )
                      }
                    >
                      Book as paid to me
                    </Button>
                  </div>
                </div>
              ) : (
                <div className="mt-1.5 flex flex-wrap gap-1.5 sm:pl-11">
                  {!row.paid_in_full && row.deposit && (
                    <Button
                      type="button"
                      size="sm"
                      disabled={demo || command.busy}
                      onClick={() => void linkDeposit(row)}
                    >
                      Link deposit
                    </Button>
                  )}
                  {row.writeoff_cents !== null && (
                    <Button
                      type="button"
                      size="sm"
                      disabled={demo || command.busy}
                      onClick={() =>
                        void settle(
                          row,
                          "shortfall",
                          row.deposit ? { entry_id: row.deposit.entry_id } : {},
                        )
                      }
                    >
                      {shortfallLabel(row)}
                    </Button>
                  )}
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    disabled={demo || command.busy}
                    onClick={() => {
                      setConfirming(row.invoice_id);
                      setDrawAccount("");
                    }}
                  >
                    Paid to me personally
                  </Button>
                  {url && (
                    <Button asChild size="sm" variant="ghost">
                      <a
                        href={`${url}/projects/${encodeURIComponent(row.project_ref)}?tab=billing`}
                        target="_blank"
                        rel="noreferrer"
                        aria-label={`View ${row.number || "the invoice"} in the invoicing app`}
                      >
                        View invoice
                        <ExternalLink aria-hidden="true" />
                      </a>
                    </Button>
                  )}
                </div>
              )}
            </li>
          );
        })}
      </ul>
      {rows.length > FIRST_ROWS && (
        <div className="px-2 pt-1">
          <Button
            type="button"
            size="sm"
            variant="ghost"
            className="w-full"
            onClick={() => setShowAll((v) => !v)}
          >
            {showAll ? "Show fewer" : `Show all ${rows.length}`}
          </Button>
        </div>
      )}
      {command.error && (
        <p role="alert" className="px-2 pt-1 text-xs text-destructive">
          {command.error}
        </p>
      )}
    </section>
  );
}
