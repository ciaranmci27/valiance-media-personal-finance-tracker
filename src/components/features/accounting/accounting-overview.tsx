"use client";
import { useMemo, useState } from "react";
import {
  ArrowDownLeft,
  ArrowRight,
  ArrowUpRight,
  Briefcase,
  CheckCircle2,
  CircleAlert,
  CircleDashed,
  Landmark,
  LockKeyhole,
  Plus,
  TrendingUp,
} from "lucide-react";
import { StatCard } from "@/components/ui/stat-card";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader } from "@/components/ui/card";
import { SectionHeader } from "@/components/ui/section-header";
import { Skeleton } from "@/components/ui/skeleton";
import { ReadFailed } from "@/components/ui/read-failed";
import { MaskedValue, useMaskedHover } from "@/components/ui/masked-value";
import { InstitutionLogo } from "@/components/ui/institution-logo";
import {
  accountBalances,
  uncategorizedCents,
} from "@/lib/accounting/account-balances";
import {
  CashFlowChart,
  CashFlowLegend,
  type CashFlowPoint,
} from "@/components/charts/cash-flow-chart";
import { cn } from "@/lib/utils";
import {
  AccountingPageHeader,
  accountingHeader,
} from "./accounting-page-header";
import type {
  AccountingWorkspace,
  BalanceRow,
  JournalEntry,
} from "@/lib/accounting/contracts";
import type { FeedData } from "@/lib/accounting/feeds";
import { currentFeedAccount } from "@/lib/accounting/bank-identity";
import { isOpenAccount } from "@/lib/accounting/account-close";
import type { ReportData } from "@/lib/accounting/reports";
import type { CloseChecklist } from "@/lib/accounting/close";
import {
  isTransactionReviewed,
  presentTransaction,
} from "@/lib/accounting/transactions";
import type { BooksMetadata } from "./types";
import { useAccountingRead } from "./use-accounting-read";
import { UnsettledInvoices } from "./accounting-unsettled-invoices";
import type { WorkflowCommand } from "@/lib/accounting/workflows";
import {
  syncOverdue,
  type ReceivablesView,
} from "@/lib/accounting/receivables";
import {
  earnedReportFilter,
  overviewReportFilter,
  registerQuery,
  reportQuery,
} from "@/lib/accounting/preload";
import type { AccountingView } from "@/lib/accounting/views";
import {
  countLabel,
  dateShortLabel,
  money,
  monthLabel,
  timestampLabel,
} from "./format";

type Range = "6mo" | "12mo";

const ZERO = BigInt(0);

function cents(value: string | null | undefined) {
  return Number(value ?? "0") / 100;
}

function RangeToggle({
  value,
  onChange,
}: {
  value: Range;
  onChange: (next: Range) => void;
}) {
  const options: { value: Range; label: string }[] = [
    { value: "6mo", label: "6mo" },
    { value: "12mo", label: "12mo" },
  ];
  return (
    <div
      role="group"
      aria-label="Chart range"
      className="flex items-center gap-0.5 rounded-lg bg-[rgba(var(--ink),0.05)] p-0.5 shadow-[inset_0_0_0_1px_rgba(var(--ink),0.06)]"
    >
      {options.map((option) => (
        <button
          key={option.value}
          type="button"
          aria-pressed={value === option.value}
          onClick={() => onChange(option.value)}
          className={cn(
            "rounded-md px-2 py-1 text-xs font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring",
            value === option.value
              ? "bg-[rgba(var(--ink),0.09)] text-foreground shadow-[inset_0_1px_0_rgba(var(--ink),0.16)]"
              : "text-muted-foreground hover:text-foreground",
          )}
        >
          {option.label}
        </button>
      ))}
    </div>
  );
}

/** A card whose header carries a title plus an optional right slot, matching the dashboard. */
const REPORT_FAILED = "The profit and loss report did not load";

function PanelCard({
  title,
  right,
  className,
  children,
}: {
  title: string;
  right?: React.ReactNode;
  className?: string;
  children: (isRevealed: boolean) => React.ReactNode;
}) {
  const { isRevealed, hoverProps } = useMaskedHover();
  return (
    <Card className={cn("flex min-w-0 flex-col", className)} {...hoverProps}>
      <CardHeader className="pb-3">
        <div className="flex items-center justify-between gap-3">
          {/* An h2 under the page h1; the same look as CardTitle. */}
          <h2 className="text-base font-semibold leading-none">{title}</h2>
          {right}
        </div>
      </CardHeader>
      <CardContent className="flex-1">{children(isRevealed)}</CardContent>
    </Card>
  );
}

function RowSkeleton({ rows }: { rows: number }) {
  return (
    <div role="status" aria-label="Loading" className="space-y-3">
      {Array.from({ length: rows }).map((_, i) => (
        <div key={i} className="flex items-center gap-3">
          <Skeleton className="h-8 w-8 rounded-lg" />
          <div className="flex-1 space-y-1.5">
            <Skeleton className="h-3.5 w-2/3" />
            <Skeleton className="h-3 w-1/3" />
          </div>
          <Skeleton className="h-4 w-16" />
        </div>
      ))}
    </div>
  );
}

/**
 * The accounting home: where the money stands, what still needs a look, the
 * accounts behind it and the month in progress. Everything here links into
 * the deeper screens; nothing is edited in place except the review queue.
 */
/** "Hours $1,200 \u00b7 Retainers $3,000": what the month earned by kind, leaving out what is zero. */
function earnedParts(report: ReportData | undefined | null) {
  const earned = report?.quality.accrual?.earned;
  if (!earned) return "";
  return (
    [
      ["Hours", earned.time_cents],
      ["Retainers", earned.retainer_cents],
      ["Invoiced", earned.invoice_cents],
    ] as const
  )
    .filter(([, c]) => BigInt(c) !== BigInt(0))
    .map(([label, c]) => `${label} ${money(BigInt(c))}`)
    .join(" \u00b7 ");
}

export function AccountingOverview({
  data,
  manage,
  feeds: feedsProp,
  metadataLoading,
  demo,
  onReview,
  onTransactions,
  onAccounts,
  onFeeds,
  onInvoiceSources,
  onMonthEnd,
  onEntry,
  onAdd,
  onIntent,
  onRefresh,
}: {
  data: AccountingWorkspace;
  manage: BooksMetadata;
  /** Feed state when the shell already holds it; the page fetches its own otherwise. */
  feeds?: FeedData | null;
  metadataLoading: boolean;
  demo: boolean;
  onReview: () => void;
  onTransactions: () => void;
  onAccounts: () => void;
  onFeeds: () => void;
  onInvoiceSources: () => void;
  onMonthEnd: () => void;
  onEntry: (entry: JournalEntry) => void;
  onAdd: (direction: "in" | "out") => void;
  /** A pointer or focus on a link to another screen: warm it before the click. */
  onIntent?: (view: AccountingView) => void;
  /** After a change made here: the ledger and reports read again. */
  onRefresh?: (command?: WorkflowCommand) => Promise<void> | void;
}) {
  const [range, setRange] = useState<Range>("12mo");
  // Every read is keyed exactly as the shell warms it (see lib/accounting/preload),
  // so on arrival the answers are already here and nothing paints twice.
  const enabled = !demo;
  const reportRead = useAccountingRead<ReportData>(
    reportQuery("profit-loss", overviewReportFilter(data.to)),
    { enabled, revalidateOnFocus: true },
  );
  // What the month earned so far, invoiced or not, once an invoice source set the accrual start.
  const accrualReady = enabled && !!manage.preferences?.accrual_start;
  const earnedRead = useAccountingRead<ReportData>(
    accrualReady
      ? reportQuery("profit-loss", earnedReportFilter(data.to))
      : null,
    { enabled: accrualReady, revalidateOnFocus: true },
  );
  const feedsRead = useAccountingRead<FeedData>(
    { view: "feeds" },
    { enabled: enabled && feedsProp === undefined },
  );
  // The connections and the paid invoices no deposit explains; one invoice row is enough.
  const receivablesRead = useAccountingRead<ReceivablesView>(
    { view: "receivables", limit: "1", unsettled: "true" },
    { enabled },
  );
  const draftsRead = useAccountingRead<{ entries: JournalEntry[] }>(
    registerQuery({
      review: "needs_review",
      sort: "date_desc",
      offset: 0,
      limit: 5,
    }),
    { enabled, revalidateOnFocus: true },
  );
  const recentRead = useAccountingRead<{ entries: JournalEntry[] }>(
    registerQuery({ status: "posted", sort: "date_desc", offset: 0, limit: 8 }),
    { enabled },
  );
  const closeRead = useAccountingRead<CloseChecklist>(
    { view: "close", date: `${data.to.slice(0, 7)}-01` },
    { enabled },
  );
  const report = reportRead.data ?? null;
  const feeds = feedsProp !== undefined ? feedsProp : (feedsRead.data ?? null);
  const drafts = demo
    ? (data.entries ?? []).filter((e) => !isTransactionReviewed(e)).slice(0, 5)
    : (draftsRead.data?.entries ?? null);
  const recent = demo
    ? (data.entries ?? []).filter((e) => e.status === "posted").slice(0, 8)
    : (recentRead.data?.entries ?? null);
  const close = closeRead.data ?? null;
  // A failed read shows as failed: never as $0, an empty list or "All caught up".
  const reportFailed = !report && !!reportRead.error;
  const draftsFailed = drafts === null && !!draftsRead.error;
  const recentFailed = recent === null && !!recentRead.error;
  const closeFailed = !close && !!closeRead.error;
  const unsettledFailed = !receivablesRead.data && !!receivablesRead.error;
  const intent = (view: AccountingView) => ({
    onPointerEnter: () => onIntent?.(view),
    onFocus: () => onIntent?.(view),
  });

  const profiles = manage.profiles;
  const accounts = useMemo(
    () => new Map(data.accounts.map((a) => [a.id, a])),
    [data.accounts],
  );
  const profileMap = useMemo(
    () => new Map(profiles.map((p) => [p.account_id, p])),
    [profiles],
  );
  const uncategorized = uncategorizedCents(
    data.balances,
    (a) => profileMap.get(a.id)?.purpose,
    (a) => a.ending_cents,
  );
  const bankAccounts = useMemo(
    () =>
      data.balances.filter(
        (a) =>
          (profileMap.get(a.id)?.cash_kind ?? "none") !== "none" &&
          isOpenAccount(a),
      ),
    [data.balances, profileMap],
  );
  const isCard = (a: BalanceRow) => profileMap.get(a.id)?.cash_kind === "card";
  const currentBalances = accountBalances(data.balances, profiles, feeds);
  const cash = bankAccounts
    .filter((a) => !isCard(a))
    .reduce((s, a) => s + currentBalances.get(a.id)!.amount, ZERO);
  const cardDebt = bankAccounts
    .filter(isCard)
    .reduce((s, a) => s + currentBalances.get(a.id)!.amount, ZERO);
  const cashAccounts = bankAccounts.filter((a) => !isCard(a));
  const hasBankBalances = cashAccounts.some(
    (a) => currentBalances.get(a.id)?.bank !== null,
  );
  const hasBookBalances = cashAccounts.some(
    (a) => currentBalances.get(a.id)?.bank === null,
  );

  const monthly = useMemo<CashFlowPoint[]>(() => {
    const points = (report?.monthly ?? []).map((m) => ({
      month: m.month.length === 7 ? `${m.month}-01` : m.month.slice(0, 10),
      income: cents(m.income_cents),
      expenses: Math.abs(cents(m.expense_cents)),
      net: cents(m.net_cents),
    }));
    return points.slice(range === "6mo" ? -6 : -12);
  }, [report, range]);
  const thisMonth = data.to.slice(0, 7);
  const monthIndex = (report?.monthly ?? []).findIndex(
    (m) => m.month.slice(0, 7) === thisMonth,
  );
  const current = monthIndex >= 0 ? report!.monthly[monthIndex] : null;
  const previous = monthIndex > 0 ? report!.monthly[monthIndex - 1] : null;

  const connections = feeds?.connections ?? [];
  const institutionByAccount = new Map<string, string>();
  for (const identity of feeds?.identities ?? []) {
    const feedAccount = feeds?.accounts.find(
      (f) => f.id === identity.feed_account_id,
    );
    if (feedAccount && identity.institution)
      institutionByAccount.set(feedAccount.account_id, identity.institution);
  }
  const lastSync = connections
    .map((c) => c.last_success_at)
    .filter((v): v is string => Boolean(v))
    .sort()
    .at(-1);
  const feedAttention = connections.some(
    (c) =>
      c.status === "reconnect_required" ||
      (c.status === "active" && !c.last_success_at && c.last_error),
  );
  const activeConnection = connections.some((c) => c.status === "active");
  const overdueSource = receivablesRead.data?.sources.find((s) =>
    syncOverdue(s),
  );
  const unmappedIdentities = (feeds?.identities ?? []).filter(
    (i) => i.ownership === "unreviewed" && !i.feed_account_id,
  ).length;
  // Nothing syncs until at least one discovered account is mapped.
  const needsMapping =
    activeConnection &&
    unmappedIdentities > 0 &&
    (feeds?.accounts.length ?? 0) === 0;

  const accountCards = bankAccounts.map((a) => {
    const link = feeds ? currentFeedAccount(feeds.accounts, a.id) : undefined;
    const feedAccount = link && !link.is_closed ? link : undefined;
    const identities = feedAccount
      ? (feeds?.identities ?? []).filter(
          (i) => i.feed_account_id === feedAccount.id,
        )
      : [];
    const identity =
      identities.find(
        (i) =>
          connections.find((c) => c.id === i.connection_id)?.status ===
          "active",
      ) ??
      identities[0] ??
      null;
    const connection = identity
      ? (connections.find((c) => c.id === identity.connection_id) ?? null)
      : null;
    const { bank, book } = currentBalances.get(a.id)!;
    return { account: a, identity, connection, bank, book };
  });

  const reviewCount = data.needs_review_count ?? data.draft_count;
  const unsettledCount = receivablesRead.data?.unsettled?.length ?? 0;
  const closeDrafts = close?.drafts ?? reviewCount;
  const offBanks = (close?.banks ?? []).filter(
    (b) => b.difference_cents !== null && BigInt(b.difference_cents) !== ZERO,
  ).length;
  const observedBanks = (close?.banks ?? []).filter(
    (b) => b.observed_balance_cents !== null,
  ).length;
  const locked = close?.period?.status === "locked";

  // Paid invoices no deposit explains, or why they did not load; shown even when the review list failed.
  const unsettledBlock = (
    <>
      {unsettledFailed && (
        <div
          role="alert"
          className="mb-3 flex items-start gap-2 rounded-lg bg-warning/10 px-3 py-2.5 text-xs leading-relaxed"
        >
          <CircleAlert
            size={14}
            aria-hidden="true"
            className="mt-0.5 shrink-0 text-warning"
          />
          <p className="min-w-0 flex-1">
            Paid invoices with no deposit did not load.{" "}
            <button
              type="button"
              className="rounded font-medium text-teal-light hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
              onClick={() => void receivablesRead.reload()}
            >
              Try again
            </button>
          </p>
        </div>
      )}
      {receivablesRead.data && (
        <UnsettledInvoices
          view={receivablesRead.data}
          demo={demo}
          onSaved={async (command) => {
            await onRefresh?.(command);
            await receivablesRead.reload();
          }}
        />
      )}
    </>
  );

  function categoryLabel(
    entry: JournalEntry,
    p: ReturnType<typeof presentTransaction>,
  ) {
    if (p.transfer) return "Transfer";
    if (p.categoryLines.length > 1) return "Split";
    const id = p.categoryLines[0]?.account_id;
    const name = id ? accounts.get(id)?.name : undefined;
    if (!name)
      // An entry with no bank line moves no money in or out of a bank, so it is
      // a journal entry, not an uncategorized bank transaction.
      return entry.lines.length > 2 || !p.bankLine
        ? "Journal entry"
        : "Uncategorized";
    return profileMap.get(id!)?.purpose?.startsWith("uncategorized")
      ? "Uncategorized"
      : name;
  }

  function entryRow(entry: JournalEntry, emphasizeReview = false) {
    const p = presentTransaction(entry, profiles);
    const bank = p.bankLine ? accounts.get(p.bankLine.account_id) : undefined;
    const category = categoryLabel(entry, p);
    const uncategorized = category === "Uncategorized";
    return (
      <button
        key={entry.id}
        type="button"
        onClick={() => onEntry(entry)}
        className="group flex w-full items-center gap-3 rounded-lg px-2 py-2 text-left transition-colors hover:bg-[rgba(var(--ink),0.05)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        <InstitutionLogo
          institution={bank ? institutionByAccount.get(bank.id) : undefined}
          name={bank?.name ?? entry.source_description ?? entry.memo}
          size={32}
        />
        <span className="min-w-0 flex-1">
          <span className="block truncate text-sm font-medium">
            {entry.memo}
          </span>
          <span
            className={cn(
              "block truncate text-xs",
              emphasizeReview && uncategorized
                ? "text-warning"
                : "text-muted-foreground",
            )}
          >
            {dateShortLabel(entry.entry_date)}
            <span aria-hidden="true"> · </span>
            {category}
          </span>
        </span>
        <span
          className={cn(
            "shrink-0 text-sm font-medium tabular-nums",
            p.amount > ZERO ? "text-success" : "text-foreground",
          )}
        >
          <MaskedValue value={money(p.amount)} />
        </span>
      </button>
    );
  }

  const header = (
    <AccountingPageHeader {...accountingHeader("overview", data.legal_name)} />
  );
  if (data.accounts.length === 0)
    return (
      <>
        {header}
        <div className="glass-card mx-auto max-w-xl rounded-xl px-6 py-14 text-center">
          <Landmark
            size={28}
            aria-hidden="true"
            className="mx-auto mb-4 text-teal"
          />
          <h2 className="text-lg font-semibold">Your books are empty</h2>
          <p className="mt-3 text-sm leading-relaxed text-muted-foreground">
            Connect a bank to pull activity in automatically, or add your first
            transaction by hand.
          </p>
          <div className="mt-6 flex flex-wrap justify-center gap-2">
            <Button disabled={demo} onClick={onFeeds}>
              Connect a bank
            </Button>
            <Button
              variant="outline"
              disabled={demo}
              onClick={() => onAdd("out")}
            >
              <Plus size={15} aria-hidden="true" />
              Add transaction
            </Button>
          </div>
        </div>
      </>
    );

  return (
    <div className="space-y-5 lg:space-y-6">
      {header}
      {overdueSource && (
        <div
          role="alert"
          className="flex flex-wrap items-center gap-x-3 gap-y-2 rounded-xl bg-warning/10 px-4 py-3 text-sm"
        >
          <CircleAlert
            size={16}
            aria-hidden="true"
            className="shrink-0 text-warning"
          />
          <p className="min-w-0 flex-1">
            {overdueSource.status === "auth_failed"
              ? `Invoices stopped syncing${overdueSource.last_synced_at ? ` after ${timestampLabel(overdueSource.last_synced_at)}` : ""}: the source refused its key.`
              : overdueSource.last_synced_at
                ? `Invoices last synced ${timestampLabel(overdueSource.last_synced_at)}.`
                : "Invoices have not synced yet."}{" "}
            New invoices and payments will not show until they do.
          </p>
          <Button variant="outline" size="sm" onClick={onInvoiceSources}>
            Invoice sources
            <ArrowRight size={14} aria-hidden="true" />
          </Button>
        </div>
      )}
      <div
        className={cn(
          "grid grid-cols-1 gap-3 min-[360px]:grid-cols-2 lg:gap-4",
          accrualReady ? "lg:grid-cols-5" : "lg:grid-cols-4",
        )}
      >
        <StatCard
          title="Cash in bank"
          value={metadataLoading ? 0 : Number(cash) / 100}
          loading={metadataLoading}
          icon={<Landmark className="h-5 w-5" />}
          className="stagger-1"
          subtitle={
            metadataLoading
              ? "Loading balances"
              : `${hasBankBalances ? (hasBookBalances ? "Bank + unconnected book balances" : "Latest bank balances") : "Book balances (no bank balances)"}${cardDebt > ZERO ? ` · Cards ${money(cardDebt)}` : ""}`
          }
        />
        <StatCard
          title="Income this month"
          value={cents(current?.income_cents)}
          previousValue={previous ? cents(previous.income_cents) : undefined}
          loading={reportRead.loading}
          unavailable={reportFailed}
          icon={<ArrowDownLeft className="h-5 w-5" />}
          className="stagger-2"
          subtitle={
            reportFailed ? REPORT_FAILED : monthLabel(`${thisMonth}-01`)
          }
        />
        <StatCard
          title="Expenses this month"
          value={Math.abs(cents(current?.expense_cents))}
          previousValue={
            previous ? Math.abs(cents(previous.expense_cents)) : undefined
          }
          invertTrend
          loading={reportRead.loading}
          unavailable={reportFailed}
          icon={<ArrowUpRight className="h-5 w-5" />}
          className="stagger-3"
          subtitle={
            reportFailed ? REPORT_FAILED : monthLabel(`${thisMonth}-01`)
          }
        />
        <StatCard
          title="Net profit this month"
          value={cents(current?.net_cents)}
          previousValue={previous ? cents(previous.net_cents) : undefined}
          loading={reportRead.loading}
          unavailable={reportFailed}
          icon={<TrendingUp className="h-5 w-5" />}
          className="stagger-4"
          subtitle={
            reportFailed ? REPORT_FAILED : monthLabel(`${thisMonth}-01`)
          }
        />
        {accrualReady && (
          <StatCard
            title="Earned this month"
            value={cents(earnedRead.data?.totals.income_cents)}
            loading={earnedRead.loading && !earnedRead.data}
            unavailable={!earnedRead.data && !!earnedRead.error}
            icon={<Briefcase className="h-5 w-5" />}
            className="stagger-4"
            subtitle={
              !earnedRead.data && earnedRead.error
                ? "The accrual report did not load"
                : earnedParts(earnedRead.data) ||
                  "Invoiced or not, on the accrual basis"
            }
          />
        )}
      </div>

      <div className="grid grid-cols-1 gap-4 sm:gap-6 lg:grid-cols-3">
        <PanelCard
          title="Cash flow"
          className="stagger-5 lg:col-span-2"
          right={
            <div className="flex items-center gap-3">
              <span className="hidden sm:block">
                <CashFlowLegend />
              </span>
              <RangeToggle value={range} onChange={setRange} />
            </div>
          }
        >
          {(isRevealed) =>
            reportRead.loading ? (
              <div role="status" aria-label="Loading cash flow">
                <Skeleton className="h-[220px] w-full rounded-lg" />
              </div>
            ) : reportFailed ? (
              <ReadFailed
                what="Cash flow"
                error={reportRead.error}
                onRetry={reportRead.reload}
              />
            ) : (
              <>
                <CashFlowChart data={monthly} isRevealed={isRevealed} />
                <div className="mt-3 flex flex-wrap items-center justify-between gap-2 sm:hidden">
                  <CashFlowLegend />
                </div>
              </>
            )
          }
        </PanelCard>

        <PanelCard
          title="Needs review"
          className="stagger-6"
          right={
            reviewCount + unsettledCount > 0 || uncategorized > ZERO ? (
              <span className="flex items-center gap-2">
                {uncategorized > ZERO && (
                  <span className="text-xs text-muted-foreground tabular-nums">
                    <MaskedValue value={money(uncategorized)} /> uncategorized
                  </span>
                )}
                {reviewCount + unsettledCount > 0 && (
                  <span className="rounded-full bg-copper/20 px-2 py-0.5 text-xs font-semibold tabular-nums text-copper">
                    {reviewCount + unsettledCount}
                  </span>
                )}
              </span>
            ) : undefined
          }
        >
          {() =>
            draftsFailed ? (
              <>
                {unsettledBlock}
                <ReadFailed
                  what="Transactions to review"
                  error={draftsRead.error}
                  onRetry={draftsRead.reload}
                />
              </>
            ) : drafts === null ? (
              <RowSkeleton rows={4} />
            ) : drafts.length === 0 &&
              unsettledCount === 0 &&
              !unsettledFailed ? (
              <div className="flex h-full min-h-[180px] flex-col items-center justify-center text-center">
                <CheckCircle2
                  size={26}
                  aria-hidden="true"
                  className="mb-3 text-teal-light"
                />
                <p className="text-sm font-medium">All caught up</p>
                <p className="mt-1 max-w-[220px] text-xs leading-relaxed text-muted-foreground">
                  {lastSync
                    ? `New bank activity lands here. Synced ${timestampLabel(lastSync)}.`
                    : connections.length
                      ? "New bank activity lands here once the feed accounts are mapped."
                      : "New bank activity lands here once a feed is connected."}
                </p>
              </div>
            ) : (
              <>
                {unsettledBlock}
                {drafts.length > 0 && (
                  <div className="-mx-2 space-y-0.5">
                    {drafts.map((e) => entryRow(e, true))}
                    <div className="px-2 pt-2">
                      <Button
                        variant="outline"
                        size="sm"
                        className="w-full"
                        onClick={onReview}
                        {...intent("journal")}
                      >
                        Review all
                        <ArrowRight size={14} aria-hidden="true" />
                      </Button>
                    </div>
                  </div>
                )}
              </>
            )
          }
        </PanelCard>
      </div>

      <div className="grid grid-cols-1 gap-4 sm:gap-6 lg:grid-cols-3">
        <PanelCard
          title="Recent activity"
          className="lg:col-span-2"
          right={
            <Button
              variant="ghost"
              size="sm"
              onClick={onTransactions}
              {...intent("journal")}
            >
              See all
              <ArrowRight size={14} aria-hidden="true" />
            </Button>
          }
        >
          {() =>
            recentFailed ? (
              <ReadFailed
                what="Recent activity"
                error={recentRead.error}
                onRetry={recentRead.reload}
              />
            ) : recent === null ? (
              <RowSkeleton rows={6} />
            ) : recent.length === 0 ? (
              <p className="py-8 text-center text-sm text-muted-foreground">
                Reviewed transactions show up here.
              </p>
            ) : (
              <div className="-mx-2 space-y-0.5">
                {recent.map((e) => entryRow(e))}
              </div>
            )
          }
        </PanelCard>

        <PanelCard
          title={monthLabel(`${thisMonth}-01`)}
          right={
            locked ? (
              <span className="inline-flex items-center gap-1 text-xs text-muted-foreground">
                <LockKeyhole size={12} aria-hidden="true" />
                Locked
              </span>
            ) : undefined
          }
        >
          {() =>
            closeRead.loading ? (
              <RowSkeleton rows={3} />
            ) : closeFailed ? (
              <ReadFailed
                what="The month checklist"
                error={closeRead.error}
                onRetry={closeRead.reload}
              />
            ) : (
              <div className="flex h-full flex-col">
                <ul className="space-y-3 text-sm">
                  <li className="flex items-start gap-2.5">
                    {closeDrafts === 0 ? (
                      <CheckCircle2
                        size={16}
                        aria-hidden="true"
                        className="mt-0.5 shrink-0 text-teal-light"
                      />
                    ) : (
                      <CircleAlert
                        size={16}
                        aria-hidden="true"
                        className="mt-0.5 shrink-0 text-warning"
                      />
                    )}
                    <span>
                      {closeDrafts === 0
                        ? "Nothing left to review"
                        : countLabel(closeDrafts, "transaction") + " to review"}
                    </span>
                  </li>
                  <li className="flex items-start gap-2.5">
                    {observedBanks === 0 ? (
                      <CircleDashed
                        size={16}
                        aria-hidden="true"
                        className="mt-0.5 shrink-0 text-muted-foreground"
                      />
                    ) : offBanks === 0 ? (
                      <CheckCircle2
                        size={16}
                        aria-hidden="true"
                        className="mt-0.5 shrink-0 text-teal-light"
                      />
                    ) : (
                      <CircleAlert
                        size={16}
                        aria-hidden="true"
                        className="mt-0.5 shrink-0 text-warning"
                      />
                    )}
                    <span>
                      {observedBanks === 0
                        ? "No bank balances reported yet"
                        : offBanks === 0
                          ? "Balances match the bank"
                          : countLabel(offBanks, "account") +
                            " off from the bank"}
                    </span>
                  </li>
                  <li className="flex items-start gap-2.5">
                    {locked ? (
                      <CheckCircle2
                        size={16}
                        aria-hidden="true"
                        className="mt-0.5 shrink-0 text-teal-light"
                      />
                    ) : (
                      <LockKeyhole
                        size={16}
                        aria-hidden="true"
                        className="mt-0.5 shrink-0 text-muted-foreground"
                      />
                    )}
                    <span>
                      {locked
                        ? "Month locked"
                        : close?.month_ended
                          ? "Ready to lock"
                          : "Lock after the last day of the month"}
                    </span>
                  </li>
                </ul>
                <div className="mt-auto pt-5">
                  <Button
                    variant="outline"
                    size="sm"
                    className="w-full"
                    disabled={demo}
                    onClick={onMonthEnd}
                    {...intent("close")}
                  >
                    Month end
                    <ArrowRight size={14} aria-hidden="true" />
                  </Button>
                </div>
              </div>
            )
          }
        </PanelCard>
      </div>

      <section>
        <SectionHeader
          label="Accounts"
          count={bankAccounts.length}
          description={
            demo
              ? "Book balances."
              : needsMapping
                ? `Bank feed connected. Map ${countLabel(unmappedIdentities, "discovered account")} to your accounts to start syncing.`
                : feedAttention
                  ? "A bank connection needs attention."
                  : lastSync
                    ? `Synced ${timestampLabel(lastSync)}.`
                    : connections.length
                      ? "Connected. Map the discovered accounts to start syncing."
                      : "Connect a bank to keep these in step with the bank."
          }
          dotColor={
            needsMapping || feedAttention ? "var(--warning)" : undefined
          }
          action={
            needsMapping || feedAttention ? (
              <Button variant="outline" size="sm" onClick={onFeeds}>
                {needsMapping ? "Map accounts" : "Bank connections"}
                <ArrowRight size={14} aria-hidden="true" />
              </Button>
            ) : (
              <Button
                variant="ghost"
                size="sm"
                onClick={onAccounts}
                {...intent("accounts")}
              >
                All accounts
                <ArrowRight size={14} aria-hidden="true" />
              </Button>
            )
          }
        />
        <div className="-mx-4 flex snap-x snap-mandatory gap-3 overflow-x-auto px-4 pb-1 [scrollbar-width:none] lg:mx-0 lg:grid lg:grid-cols-3 lg:overflow-visible lg:px-0 xl:grid-cols-4 [&::-webkit-scrollbar]:hidden">
          {accountCards.map((c) => (
            <button
              key={c.account.id}
              type="button"
              onClick={onAccounts}
              className="glass-card glass-card-interactive flex min-w-[240px] shrink-0 snap-start flex-col gap-3 rounded-xl p-4 text-left focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-focus-ring lg:min-w-0"
            >
              <span className="flex items-center gap-3">
                <InstitutionLogo
                  institution={c.identity?.institution}
                  name={c.account.name}
                  size={36}
                />
                <span className="min-w-0 flex-1">
                  <span className="block truncate text-sm font-medium">
                    {c.account.name}
                  </span>
                  <span className="block truncate text-xs text-muted-foreground">
                    {isCard(c.account) ? "Credit card" : "Bank account"}
                    {c.identity?.institution
                      ? ` · ${c.identity.institution}`
                      : ""}
                  </span>
                </span>
              </span>
              <span className="text-2xl font-semibold tracking-tight tabular-nums">
                {metadataLoading ? (
                  <Skeleton className="h-7 w-28" />
                ) : (
                  <MaskedValue
                    value={money(currentBalances.get(c.account.id)!.amount)}
                  />
                )}
              </span>
              <span className="text-[11px] text-muted-foreground">
                {currentBalances.get(c.account.id)?.bank !== null
                  ? "Bank-reported balance"
                  : "Book balance (no bank balance)"}
              </span>
              <span className="text-xs text-muted-foreground">
                {c.bank !== null ? (
                  c.bank === c.book ? (
                    <span className="inline-flex items-center gap-1 text-teal-light">
                      <CheckCircle2 size={12} aria-hidden="true" />
                      Matches the bank
                    </span>
                  ) : (
                    <span className="inline-flex items-center gap-1 text-warning">
                      <CircleAlert size={12} aria-hidden="true" />
                      Books: <MaskedValue value={money(c.book)} />
                    </span>
                  )
                ) : c.connection?.last_success_at ? (
                  `Synced ${timestampLabel(c.connection.last_success_at)}`
                ) : activeConnection ? (
                  <span className="inline-flex items-center gap-1 text-warning">
                    <CircleAlert size={12} aria-hidden="true" />
                    No feed linked
                  </span>
                ) : (
                  <span className="inline-flex items-center gap-1">
                    <CircleDashed size={12} aria-hidden="true" />
                    Not connected
                  </span>
                )}
              </span>
            </button>
          ))}
          {!demo && (
            <button
              type="button"
              onClick={onFeeds}
              className="flex min-w-[240px] shrink-0 snap-start flex-col items-center justify-center gap-2 rounded-xl border border-dashed border-[rgba(var(--ink),0.18)] p-4 text-center text-sm text-muted-foreground transition-colors hover:border-teal-light hover:text-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring lg:min-w-0"
            >
              <span className="flex h-9 w-9 items-center justify-center rounded-lg bg-primary/12 text-teal-light">
                <Plus size={17} aria-hidden="true" />
              </span>
              {connections.length ? "Bank connections" : "Connect a bank"}
            </button>
          )}
        </div>
      </section>
    </div>
  );
}
