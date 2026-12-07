import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { accountingTestDb } from "./accounting-test-db";
import {
  fixtureAccounts,
  fixtureAccountId as account,
} from "../src/lib/accounting/fixtures";

type Candidate = {
  reason: string;
  auto: boolean;
  ambiguous: boolean;
  remaining_cents: string;
  invoices: {
    invoice_id: string;
    number: string;
    amount_cents: string;
    outstanding_cents: string;
  }[];
};

async function main() {
  const db = await accountingTestDb();
  let checks = 0;
  const check = (actual: unknown, expected: unknown) => {
    assert.deepEqual(actual, expected);
    checks++;
  };
  const rejects = async (p: Promise<unknown>, code: RegExp) => {
    await assert.rejects(p, code);
    checks++;
  };
  const cmd = async (c: object, key = randomUUID()) =>
    (
      await db
        .query<{
          r: any;
        }>(
          "SELECT accounting.operate(jsonb_build_object('key',$1::text,'command',$2::jsonb)) r",
          [key, JSON.stringify(c)],
        )
        .catch((e) => {
          throw new Error(`${JSON.stringify(c)}: ${e.message}`);
        })
    ).rows[0].r;
  const one = async <T>(sql: string, params: unknown[] = []) =>
    (await db.query<{ r: T }>(sql, params)).rows[0].r;
  const asSystem = async <T>(fn: () => Promise<T>) => {
    await db.exec("RESET ROLE");
    try {
      return await fn();
    } finally {
      await db.exec("SET ROLE authenticated");
    }
  };
  const revision = () =>
    asSystem(() =>
      one<string>("SELECT financial_revision::text r FROM accounting.settings"),
    );
  // The mirror is the source's word: only a sync may write it, so the suite writes it the way a sync would.
  const mirror = (source: string, rows: Record<string, unknown>[]) =>
    asSystem(async () => {
      await db.exec("BEGIN");
      await db.query(
        "SELECT set_config('accounting.action','invoice_source.sync',true)",
      );
      for (const row of rows)
        await db.query(
          `INSERT INTO accounting.invoices(id,source_id,external_id,number,project_ref,project_name,issue_date,status,total_cents,lines,payments)
           VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)`,
          [
            row.id,
            source,
            row.id,
            row.number,
            row.project,
            `Project ${row.project}`,
            row.issued,
            row.status ?? "issued",
            row.total,
            JSON.stringify(row.lines ?? []),
            JSON.stringify(row.payments ?? []),
          ],
        );
      await db.exec("COMMIT");
    });
  const deposit = async (
    date: string,
    cents: string,
    payee?: string,
    category?: string,
  ) =>
    cmd({
      type: "draft.save",
      id: randomUUID(),
      expected_version: 0,
      entry_date: date,
      memo: `Deposit ${cents}`,
      payee_id: payee,
      lines: [
        { account_id: account(1), amount_cents: cents, memo: "" },
        {
          account_id: category ?? incomeSuspense,
          amount_cents: `-${cents}`,
          memo: "",
        },
      ],
    });
  const candidate = (entry: string) =>
    one<Candidate | null>(
      "SELECT accounting.entry_detail($1)->'invoice_suggestion' r",
      [entry],
    );
  const detail = (entry: string) =>
    one<any>("SELECT accounting.entry_detail($1) r", [entry]);
  const receivables = (view: object = {}) =>
    one<any>("SELECT accounting.receivables($1) r", [JSON.stringify(view)]);
  let incomeSuspense = "";

  try {
    await cmd({
      type: "chart.seed",
      id: randomUUID(),
      accounts: fixtureAccounts.map((a) => ({
        ...a,
        cash_kind: [1, 9].some((n) => account(n) === a.id)
          ? "bank"
          : a.id === account(3)
            ? "card"
            : "none",
      })),
    });
    incomeSuspense = await asSystem(() =>
      one<string>(
        "SELECT id r FROM accounting.accounts WHERE system_purpose='uncategorized_income'",
      ),
    );
    const clientA = randomUUID(),
      vendor = randomUUID();
    await cmd({
      type: "party.save",
      id: clientA,
      expected_version: 0,
      name: "Acme Estates",
      roles: ["client"],
    });
    await cmd({
      type: "party.save",
      id: vendor,
      expected_version: 0,
      name: "Paper Supply",
      roles: ["vendor"],
    });

    // ---- Connection --------------------------------------------------------
    const source = randomUUID();
    const base = {
      type: "invoice_source.save",
      id: source,
      expected_version: 0,
      name: "PM app",
      base_url: "https://pm.example.com/",
      api_key_encrypted: "v1:iv:tag:cipher",
      account_map: {
        hourly: account(5),
        fixed: account(5),
        recurring: account(5),
      },
      party_map: { "proj-a": clientA },
    };
    await rejects(
      cmd({ ...base, base_url: "http://pm.example.com" }),
      /ACCT_INVALID_SOURCE_URL/,
    );
    await rejects(
      cmd({ ...base, api_key_encrypted: "" }),
      /ACCT_SOURCE_KEY_REQUIRED/,
    );
    await rejects(
      cmd({ ...base, account_map: { hourly: account(6) } }),
      /ACCT_INVALID_ACCOUNT_MAP/,
    );
    await rejects(
      cmd({ ...base, account_map: { tips: account(5) } }),
      /ACCT_INVALID_ACCOUNT_MAP/,
    );
    await rejects(
      cmd({ ...base, account_map: { hourly: incomeSuspense } }),
      /ACCT_INVALID_ACCOUNT_MAP/,
    );
    await rejects(
      cmd({ ...base, party_map: { "proj-a": vendor } }),
      /ACCT_INVALID_PARTY_MAP/,
    );
    const saved = await cmd(base);
    check(saved.version, 1);
    check(Object.keys(saved.accounts).sort(), [
      "accounts_receivable",
      "deferred_revenue",
      "opening_retained_earnings",
      "unbilled_revenue",
      "uncategorized_income",
    ]);
    // The first connection starts the accrual view on the first of a year, and creates its accounts once.
    check(
      await asSystem(() =>
        one<string>(
          "SELECT to_char(accrual_start,'MM-DD') r FROM accounting.settings",
        ),
      ),
      "01-01",
    );
    await rejects(cmd({ ...base, expected_version: 0 }), /ACCT_STALE_VERSION/);
    const resaved = await cmd({
      type: "invoice_source.save",
      id: source,
      expected_version: 1,
      auto_link: true,
    });
    check(resaved.version, 2);
    check(resaved.accounts, saved.accounts);
    check(
      await asSystem(() =>
        one<number>(
          "SELECT count(*)::int r FROM accounting.accounts WHERE system_purpose IN ('accounts_receivable','unbilled_revenue','deferred_revenue')",
        ),
      ),
      3,
    );
    // The trailing slash is dropped, and the key never leaves the database or reaches the audit log.
    const read = await receivables();
    check(read.sources[0].base_url, "https://pm.example.com");
    check("api_key_encrypted" in read.sources[0], false);
    check(
      await asSystem(() =>
        one<number>(
          "SELECT count(*)::int r FROM accounting.audit_log WHERE table_name='invoice_sources' AND (after ? 'api_key_encrypted' OR before ? 'api_key_encrypted')",
        ),
      ),
      0,
    );
    const second = randomUUID();
    await rejects(
      cmd({ ...base, id: second, base_url: "https://pm.example.com" }),
      /ACCT_SOURCE_EXISTS/,
    );

    // ---- The accrual lines are never posted to ------------------------------
    await rejects(
      cmd({
        type: "draft.save",
        id: randomUUID(),
        expected_version: 0,
        entry_date: "2026-05-01",
        memo: "Manual receivable",
        lines: [
          {
            account_id: saved.accounts.accounts_receivable,
            amount_cents: "1000",
            memo: "",
          },
          { account_id: account(5), amount_cents: "-1000", memo: "" },
        ],
      }),
      /ACCT_ACCRUAL_ACCOUNT/,
    );

    // ---- The mirror is source-only ------------------------------------------
    await rejects(
      asSystem(() =>
        db.query(
          "INSERT INTO accounting.invoices(source_id,external_id,project_ref,issue_date,status,total_cents) VALUES($1,'x','proj-a','2026-01-01','issued',1)",
          [source],
        ),
      ),
      /ACCT_SOURCE_ONLY/,
    );
    const inv = {
      one: randomUUID(),
      two: randomUUID(),
      three: randomUUID(),
      other: randomUUID(),
      voided: randomUUID(),
      draft: randomUUID(),
      small: randomUUID(),
    };
    await mirror(source, [
      {
        id: inv.one,
        number: "INV-1",
        project: "proj-a",
        issued: "2026-03-01",
        total: "500000",
      },
      {
        id: inv.two,
        number: "INV-2",
        project: "proj-a",
        issued: "2026-03-15",
        total: "200000",
      },
      {
        id: inv.three,
        number: "INV-3",
        project: "proj-a",
        issued: "2026-04-01",
        total: "300000",
      },
      {
        id: inv.other,
        number: "INV-4",
        project: "proj-b",
        issued: "2026-03-01",
        total: "123400",
      },
      {
        id: inv.voided,
        number: "INV-5",
        project: "proj-a",
        issued: "2026-03-01",
        total: "500000",
        status: "void",
      },
      {
        id: inv.draft,
        number: "INV-6",
        project: "proj-a",
        issued: "2026-03-01",
        total: "777700",
        status: "draft",
      },
      {
        id: inv.small,
        number: "INV-7",
        project: "proj-b",
        issued: "2026-03-01",
        total: "100000",
      },
    ]);
    check((await receivables()).total, 5);

    // ---- Matching -------------------------------------------------------------
    const d1 = await deposit("2026-03-10", "500000", clientA);
    const d2 = await deposit("2026-04-05", "500000", clientA);
    const d3 = await deposit("2026-03-20", "123400");
    const expense = await cmd({
      type: "draft.save",
      id: randomUUID(),
      expected_version: 0,
      entry_date: "2026-03-11",
      memo: "Paper",
      lines: [
        { account_id: account(1), amount_cents: "-5000", memo: "" },
        { account_id: account(6), amount_cents: "5000", memo: "" },
      ],
    });
    const first = await candidate(d1.id);
    // One open invoice for the client at exactly the amount (the voided one never counts): links on its own.
    check(
      [
        first?.reason,
        first?.auto,
        first?.ambiguous,
        first?.invoices.map((i) => i.number),
      ],
      ["exact_client", true, false, ["INV-1"]],
    );
    // An unknown payer: a unique amount anywhere is only a suggestion.
    const third = await candidate(d3.id);
    check(
      [third?.reason, third?.auto, third?.invoices.map((i) => i.number)],
      ["exact_amount", false, ["INV-4"]],
    );
    check(await candidate(expense.id), null);

    const before = await revision();
    const auto = await cmd({ type: "invoice.auto_link", id: randomUUID() });
    check(auto.count, 1);
    check(auto.links[0].entry_id, d1.id);
    check(BigInt(await revision()) > BigInt(before), true);
    check(
      (await cmd({ type: "invoice.auto_link", id: randomUUID() })).count,
      0,
    );
    const linked = (await detail(d1.id)).invoice_links;
    check(
      [
        linked.length,
        linked[0].number,
        linked[0].matched_by,
        linked[0].sync_state,
        linked[0].live,
      ],
      [1, "INV-1", "rule", "pending", true],
    );
    check(await candidate(d1.id), null);

    // Two of the client's invoices come to exactly the second deposit: suggested, never linked on its own.
    const pair = await candidate(d2.id);
    check(
      [pair?.reason, pair?.auto, pair?.invoices.map((i) => i.number)],
      ["sum_client", false, ["INV-2", "INV-3"]],
    );

    // ---- Linking ---------------------------------------------------------------
    await rejects(
      cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: expense.id,
        allocations: [{ invoice_id: inv.other, amount_cents: "5000" }],
      }),
      /ACCT_LINK_DEPOSIT_REQUIRED/,
    );
    await rejects(
      cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: d3.id,
        allocations: [{ invoice_id: inv.other, amount_cents: "200000" }],
      }),
      /ACCT_LINK_EXCEEDS_INVOICE/,
    );
    await rejects(
      cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: d3.id,
        allocations: [{ invoice_id: inv.one, amount_cents: "1000" }],
      }),
      /ACCT_LINK_INVOICE_NOT_OPEN/,
    );
    await rejects(
      cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: d3.id,
        allocations: [{ invoice_id: inv.draft, amount_cents: "1000" }],
      }),
      /ACCT_LINK_INVOICE_NOT_OPEN/,
    );
    await rejects(
      cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: d3.id,
        allocations: [
          { invoice_id: inv.other, amount_cents: "123400" },
          { invoice_id: inv.small, amount_cents: "1" },
        ],
      }),
      /ACCT_LINK_EXCEEDS_DEPOSIT/,
    );
    await rejects(
      cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: d3.id,
        allocations: [{ invoice_id: inv.other, amount_cents: "-5" }],
      }),
      /ACCT_INVALID_COMMAND/,
    );
    const both = await cmd({
      type: "invoice.link",
      id: randomUUID(),
      entry_id: d2.id,
      expected_version: d2.version,
      allocations: [
        { invoice_id: inv.two, amount_cents: "200000" },
        { invoice_id: inv.three, amount_cents: "300000" },
      ],
    });
    check(both.links.length, 2);
    // A partial payment leaves the rest of the invoice open.
    await cmd({
      type: "invoice.link",
      id: randomUUID(),
      entry_id: d3.id,
      allocations: [{ invoice_id: inv.small, amount_cents: "60000" }],
    });
    const open = await receivables({ status: "open" });
    const small = open.invoices.find((i: any) => i.number === "INV-7");
    check([small.linked_cents, small.outstanding_cents], ["60000", "40000"]);
    check(open.invoices.map((i: any) => i.number).sort(), ["INV-4", "INV-7"]);
    // The deposit had 123,400 and applied 60,000: the rest no longer matches INV-4 exactly.
    check(await candidate(d3.id), null);

    // ---- A link is fixed; it only ends ------------------------------------------
    const link = (await detail(d1.id)).invoice_links[0];
    await rejects(
      asSystem(() =>
        db.query(
          "UPDATE accounting.invoice_payments SET amount_cents=1 WHERE id=$1",
          [link.id],
        ),
      ),
      /ACCT_LINK_IMMUTABLE/,
    );
    await rejects(
      asSystem(() =>
        db.query("DELETE FROM accounting.invoice_payments WHERE id=$1", [
          link.id,
        ]),
      ),
      /ACCT_NO_HARD_DELETE/,
    );
    // Push bookkeeping never moves the books revision.
    const quiet = await revision();
    await asSystem(() =>
      db.query(
        "UPDATE accounting.invoice_payments SET attempts=1 WHERE id=$1",
        [link.id],
      ),
    );
    check(await revision(), quiet);
    const bumped = await asSystem(() =>
      one<number>(
        "SELECT version r FROM accounting.invoice_payments WHERE id=$1",
        [link.id],
      ),
    );
    await rejects(
      cmd({ type: "invoice.unlink", id: link.id, expected_version: bumped }),
      /ACCT_REASON_REQUIRED/,
    );
    await rejects(
      cmd({
        type: "invoice.unlink",
        id: link.id,
        expected_version: bumped - 1,
        reason: "Wrong invoice",
      }),
      /ACCT_STALE_VERSION/,
    );
    await cmd({
      type: "invoice.unlink",
      id: link.id,
      expected_version: bumped,
      reason: "Wrong invoice",
    });
    check(
      await asSystem(() =>
        one<string>(
          "SELECT sync_state r FROM accounting.invoice_payments WHERE id=$1",
          [link.id],
        ),
      ),
      "removed",
    );
    check((await detail(d1.id)).invoice_links, []);
    // An ended link is never redone by the matcher, though the owner can still link it by hand.
    check(
      (await cmd({ type: "invoice.auto_link", id: randomUUID() })).count,
      0,
    );
    check((await candidate(d1.id))?.reason, "exact_client");

    // ---- Links stop counting when their deposit goes away ------------------------
    const d2now = await detail(d2.id);
    await cmd({
      type: "draft.discard",
      id: d2.id,
      expected_version: d2now.version,
      reason: "Duplicate import",
    });
    const after = await receivables({ status: "open" });
    check(after.invoices.map((i: any) => i.number).sort(), [
      "INV-1",
      "INV-2",
      "INV-3",
      "INV-4",
      "INV-7",
    ]);
    const two = (await receivables({ status: "all" })).invoices.find(
      (i: any) => i.number === "INV-2",
    );
    check(
      [two.links.length, two.links[0].live, two.outstanding_cents],
      [1, false, "200000"],
    );

    // ---- Locked months -------------------------------------------------------------
    const january = await deposit("2026-01-12", "100000", clientA, account(5));
    const posted = await detail(january.id);
    await cmd({
      type: "entry.post",
      id: january.id,
      expected_version: posted.version,
    });
    await cmd({ type: "period.lock", month: "2026-01-01" });
    await rejects(
      cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: january.id,
        allocations: [{ invoice_id: inv.small, amount_cents: "1000" }],
      }),
      /ACCT_PERIOD_LOCKED/,
    );

    // ---- The accrual start is the first of a month ---------------------------------
    const prefs = await one<any>("SELECT accounting.context('manage') r");
    await rejects(
      cmd({
        type: "settings.save",
        id: randomUUID(),
        expected_version: prefs.preferences.version,
        accrual_start: "2026-02-15",
      }),
      /ACCT_INVALID_ACCRUAL_START/,
    );
    const moved = await revision();
    await cmd({
      type: "settings.save",
      id: randomUUID(),
      expected_version: prefs.preferences.version,
      accrual_start: "2026-02-01",
    });
    check((await receivables()).accrual_start, "2026-02-01");
    check(BigInt(await revision()) > BigInt(moved), true);

    // ---- Paid at the source with no deposit: the owner settles it ------------------
    // Money the client paid the owner personally, or a deposit a few cents short, is
    // explained by one posted entry the books make themselves and link to the invoice.
    const projectRevenue = randomUUID();
    await cmd({
      type: "account.create",
      id: projectRevenue,
      name: "Project revenue",
      account_type: "income",
      subtype: "revenue",
    });
    const sourceNow = (await receivables()).sources[0];
    await cmd({
      type: "invoice_source.save",
      id: source,
      expected_version: sourceNow.version,
      account_map: {
        hourly: account(5),
        fixed: projectRevenue,
        recurring: account(5),
      },
    });
    const distributions = await asSystem(() =>
      one<string>(
        "SELECT id r FROM accounting.accounts WHERE system_purpose='distributions'",
      ),
    );
    const daysAgo = (n: number) =>
      new Date(Date.now() - n * 86400000).toISOString().slice(0, 10);
    const settleInv = {
      personal: randomUUID(),
      recent: randomUUID(),
      partial: randomUUID(),
      short: randomUUID(),
      over: randomUUID(),
      bare: randomUUID(),
      january: randomUUID(),
    };
    const paid = (total: string, date: string) => ({
      status: "paid",
      total,
      payments: [{ amount_cents: total, paid_date: date }],
    });
    await mirror(source, [
      {
        id: settleInv.personal,
        number: "INV-8",
        project: "proj-a",
        issued: "2026-03-10",
        ...paid("160000", "2026-03-12"),
        lines: [
          { type: "hourly", amount_cents: "100000" },
          { type: "fixed", amount_cents: "60000" },
        ],
      },
      {
        id: settleInv.recent,
        number: "INV-9",
        project: "proj-a",
        issued: daysAgo(10),
        ...paid("20000", daysAgo(3)),
        lines: [{ type: "hourly", amount_cents: "20000" }],
      },
      {
        id: settleInv.partial,
        number: "INV-10",
        project: "proj-a",
        issued: "2026-03-10",
        status: "paid",
        total: "50000",
        payments: [{ amount_cents: "20000", paid_date: "2026-03-20" }],
        lines: [{ type: "hourly", amount_cents: "50000" }],
      },
      {
        id: settleInv.short,
        number: "INV-11",
        project: "proj-a",
        issued: "2026-04-01",
        ...paid("100000", "2026-04-03"),
        lines: [
          { type: "hourly", amount_cents: "70000" },
          { type: "fixed", amount_cents: "30000" },
        ],
      },
      {
        id: settleInv.over,
        number: "INV-12",
        project: "proj-a",
        issued: "2026-04-01",
        ...paid("100000", "2026-04-05"),
        lines: [{ type: "hourly", amount_cents: "100000" }],
      },
      {
        id: settleInv.bare,
        number: "INV-13",
        project: "proj-a",
        issued: "2026-04-01",
        ...paid("30000", "2026-04-06"),
        lines: [{ type: "hourly", amount_cents: "30000" }],
      },
      {
        id: settleInv.january,
        number: "INV-14",
        project: "proj-a",
        issued: "2025-12-20",
        ...paid("50000", "2026-01-20"),
        lines: [{ type: "hourly", amount_cents: "50000" }],
      },
    ]);
    const unsettled = async () =>
      (await receivables({ unsettled: "true", limit: 1 })) as any;
    const row = async (invoice: string) =>
      (await unsettled()).unsettled.find((u: any) => u.invoice_id === invoice);
    const version = async (invoice: string) =>
      (await receivables({ status: "all", limit: 200 })).invoices.find(
        (i: any) => i.id === invoice,
      ).version;
    const settle = async (
      invoice: string,
      mode: "owner" | "shortfall",
      extra: object = {},
    ) =>
      cmd({
        type: "invoice.settle",
        id: randomUUID(),
        invoice_id: invoice,
        expected_version: await version(invoice),
        mode,
        ...extra,
      });
    const entryLines = (entry: string) =>
      asSystem(() =>
        one<any>(
          "SELECT jsonb_agg(jsonb_build_array(account_id,amount_cents::text) ORDER BY amount_cents DESC,account_id) r FROM accounting.journal_lines WHERE entry_id=$1",
          [entry],
        ),
      );
    const linkRow = (link: string) =>
      asSystem(() =>
        one<any>(
          "SELECT jsonb_build_object('matched_by',matched_by,'sync_state',sync_state,'removed',removed_at IS NOT NULL,'version',version) r FROM accounting.invoice_payments WHERE id=$1",
          [link],
        ),
      );
    const pushPlan = () =>
      asSystem(() =>
        one<any[]>("SELECT accounting.invoice_push_plan($1) r", [source]),
      );

    // The review lists invoices whose payment at the source, a week old or more, the books cannot explain:
    // paid in full, or only part paid so far.
    const listed = await unsettled();
    check(listed.owner_account?.id, distributions);
    check(
      listed.unsettled
        .map((u: any) => u.number)
        .filter((n: string) => ["INV-8", "INV-9", "INV-10"].includes(n)),
      ["INV-8", "INV-10"],
    );
    check(
      [
        (await row(settleInv.partial)).paid_in_full,
        (await row(settleInv.partial)).unexplained_cents,
        (await row(settleInv.partial)).outstanding_cents,
        (await row(settleInv.partial)).writeoff_cents,
      ],
      [false, "20000", "50000", null],
    );
    check(
      [
        (await row(settleInv.personal)).paid_in_full,
        (await row(settleInv.personal)).unexplained_cents,
      ],
      [true, "160000"],
    );
    check(
      [
        (await row(settleInv.personal)).outstanding_cents,
        (await row(settleInv.personal)).paid_date,
      ],
      ["160000", "2026-03-12"],
    );
    // Nothing paid at the source, nothing to settle; a write-off only finishes an invoice paid in full.
    await rejects(settle(inv.three, "owner"), /ACCT_SETTLE_NOT_PAID/);
    await rejects(
      settle(settleInv.partial, "shortfall"),
      /ACCT_SETTLE_NOT_PAID/,
    );
    await rejects(
      settle(settleInv.personal, "owner", { account_id: account(5) }),
      /ACCT_OWNER_ACCOUNT_INVALID/,
    );

    // Paid to the owner personally: income by line type, the draw on owner equity, linked and never pushed.
    const personal = await settle(settleInv.personal, "owner");
    const personalEntry = await detail(personal.entry_id);
    check(
      [
        personalEntry.status,
        personalEntry.entry_date,
        personalEntry.payee_id,
        personalEntry.memo,
      ],
      ["posted", "2026-03-12", clientA, "INV-8 paid to the owner personally"],
    );
    check(
      await entryLines(personal.entry_id),
      [
        [distributions, "160000"],
        [projectRevenue, "-60000"],
        [account(5), "-100000"],
      ].sort((a, b) => Number(b[1]) - Number(a[1])),
    );
    check(await linkRow(personal.link_id), {
      matched_by: "settle",
      sync_state: "synced",
      removed: false,
      version: 1,
    });
    check(await row(settleInv.personal), undefined);
    const pushes = async (link: string) =>
      (await pushPlan()).some((p: any) => p.link_id === link);
    check(await pushes(personal.link_id), false);
    await rejects(
      settle(settleInv.personal, "owner"),
      /ACCT_SETTLE_NOTHING_OWED/,
    );
    // A settle link is undone with its entry, never unlinked on its own.
    await rejects(
      cmd({
        type: "invoice.unlink",
        id: personal.link_id,
        expected_version: 1,
        reason: "Wrong",
      }),
      /ACCT_SETTLE_UNDO_REQUIRED/,
    );

    // Undo reverses the entry and ends its link at once; settling again books the income once.
    await cmd({
      type: "invoice.unsettle",
      id: personal.link_id,
      expected_version: 1,
    });
    check(await linkRow(personal.link_id), {
      matched_by: "settle",
      sync_state: "removed",
      removed: true,
      version: 2,
    });
    check((await row(settleInv.personal)).outstanding_cents, "160000");
    check(await pushes(personal.link_id), false);
    const again = await settle(settleInv.personal, "owner");
    const income = () =>
      asSystem(() =>
        one<string>(
          `SELECT coalesce(sum(l.amount_cents),0)::text r FROM accounting.journal_lines l JOIN accounting.journal_entries e ON e.id=l.entry_id
           WHERE e.status='posted' AND l.account_id IN ($1,$2) AND (e.id IN ($3,$4) OR e.reverses_entry_id IN ($3,$4))`,
          [account(5), projectRevenue, personal.entry_id, again.entry_id],
        ),
      );
    check(await income(), "-160000");
    // Editing a settle entry would leave its income unlinked beside the invoice's: the edit is refused, Undo is the way.
    const againEntry = await detail(again.entry_id);
    await rejects(
      cmd({
        type: "entry.correct",
        id: again.entry_id,
        expected_version: againEntry.version,
        entry_date: "2026-03-13",
        memo: againEntry.memo,
        reason: "Wrong day",
        lines: againEntry.lines.map((l: any) => ({
          account_id: l.account_id,
          amount_cents: l.amount_cents,
          memo: "",
        })),
      }),
      /ACCT_SETTLE_UNDO_REQUIRED/,
    );
    // A settle entry reversed from the ledger ends its link the same way, without telling the source anything.
    await cmd({
      type: "entry.reverse",
      id: again.entry_id,
      expected_version: againEntry.version,
      reversal_date: againEntry.entry_date,
      reason: "Booked by mistake",
    });
    await asSystem(() =>
      one<number>("SELECT accounting.invoice_retire_dead($1) r", [source]),
    );
    check((await linkRow(again.link_id)).sync_state, "removed");
    check(await pushes(again.link_id), false);
    check(await income(), "0");

    // A deposit a few cents short: link it and write the difference off, split like the invoice.
    const shortDeposit = await deposit(
      "2026-04-03",
      "99941",
      clientA,
      account(5),
    );
    check((await row(settleInv.short)).deposit?.entry_id, shortDeposit.id);
    check((await row(settleInv.short)).writeoff_cents, "59");
    const short = await settle(settleInv.short, "shortfall", {
      entry_id: shortDeposit.id,
    });
    const adjustments = await asSystem(() =>
      one<any>(
        "SELECT jsonb_build_object('id',id,'type',type,'contra',is_contra) r FROM accounting.accounts WHERE system_purpose='invoice_adjustments'",
      ),
    );
    check([adjustments.type, adjustments.contra], ["income", true]);
    check((await detail(short.entry_id)).entry_date, "2026-04-03");
    check(await entryLines(short.entry_id), [
      [adjustments.id, "59"],
      [projectRevenue, "-18"],
      [account(5), "-41"],
    ]);
    check(
      (await receivables({ status: "all", limit: 200 })).invoices.find(
        (i: any) => i.id === settleInv.short,
      ).outstanding_cents,
      "0",
    );
    check(await pushes(short.link_id), false);
    // Beyond the smaller of $5 or 1% of the invoice it is not a short payment: nothing is linked.
    const overDeposit = await deposit(
      "2026-04-05",
      "99000",
      clientA,
      account(5),
    );
    check((await row(settleInv.over)).writeoff_cents, null);
    await rejects(
      settle(settleInv.over, "shortfall", { entry_id: overDeposit.id }),
      /ACCT_SETTLE_OVER_CAP/,
    );
    check((await detail(overDeposit.id)).invoice_links, []);
    await rejects(
      settle(settleInv.bare, "shortfall"),
      /ACCT_SETTLE_DEPOSIT_REQUIRED/,
    );

    // A payment in a locked month is booked on the first open day, its real date in the memo.
    const januarySettle = await settle(settleInv.january, "owner");
    const januaryEntry = await detail(januarySettle.entry_id);
    check(
      [januaryEntry.entry_date, januaryEntry.memo],
      ["2026-02-01", "INV-14 paid to the owner personally on Jan 20, 2026"],
    );

    // ---- Partial payments ------------------------------------------------------
    // A second client with invoices of its own, so its deposits are judged on them alone.
    const clientB = randomUUID();
    await cmd({
      type: "party.save",
      id: clientB,
      expected_version: 0,
      name: "Birch Homes",
      roles: ["client"],
    });
    await cmd({
      type: "invoice_source.save",
      id: source,
      expected_version: (await receivables()).sources[0].version,
      party_map: { "proj-a": clientA, "proj-part": clientB },
    });
    const partInv = {
      deposit: randomUUID(),
      hand: randomUUID(),
      owner: randomUUID(),
    };
    await mirror(source, [
      {
        id: partInv.deposit,
        number: "INV-20",
        project: "proj-part",
        issued: "2026-05-01",
        total: "60000",
        lines: [{ type: "hourly", amount_cents: "60000" }],
      },
    ]);
    // Less than the client's only open invoice: suggested as part of it, for what the deposit has, never linked on its own.
    const partDeposit = await deposit(
      "2026-05-05",
      "20000",
      clientB,
      account(5),
    );
    const part = await candidate(partDeposit.id);
    check(
      [
        part?.reason,
        part?.auto,
        part?.ambiguous,
        part?.remaining_cents,
        part?.invoices.map((i) => [
          i.number,
          i.amount_cents,
          i.outstanding_cents,
        ]),
      ],
      ["partial_client", false, false, "20000", [["INV-20", "20000", "60000"]]],
    );
    const autoBefore = (await detail(partDeposit.id)).invoice_links.length;
    await cmd({ type: "invoice.auto_link", id: randomUUID() });
    check(
      [autoBefore, (await detail(partDeposit.id)).invoice_links.length],
      [0, 0],
    );
    const partLink = (
      await cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: partDeposit.id,
        allocations: part!.invoices.map((i) => ({
          invoice_id: i.invoice_id,
          amount_cents: i.amount_cents,
        })),
      })
    ).links[0];
    const planFor = async (link: string) =>
      (await pushPlan()).find((p: any) => p.link_id === link);
    // Nothing recorded at the source by hand: the link's whole amount is recorded there.
    check(
      [
        (await planFor(partLink.id)).amount_cents,
        (await planFor(partLink.id)).source_outstanding_cents,
      ],
      ["20000", "60000"],
    );
    check(
      (await receivables({ status: "all", limit: 200 })).invoices.find(
        (i: any) => i.id === partInv.deposit,
      ).outstanding_cents,
      "40000",
    );
    // With money left on the deposit, an invoice bigger than the rest is no part payment of it.
    check(await candidate(partDeposit.id), null);

    // Paid in part at the source by hand: flagged once a week old, and the deposit for it is offered.
    await mirror(source, [
      {
        id: partInv.hand,
        number: "INV-21",
        project: "proj-part",
        issued: "2026-05-01",
        total: "50000",
        payments: [
          { id: "pay-hand-1", amount_cents: "30000", paid_date: "2026-05-10" },
        ],
        lines: [{ type: "hourly", amount_cents: "50000" }],
      },
    ]);
    check(
      [
        (await row(partInv.hand)).paid_in_full,
        (await row(partInv.hand)).unexplained_cents,
        (await row(partInv.hand)).deposit,
      ],
      [false, "30000", null],
    );
    const handDeposit = await deposit(
      "2026-05-11",
      "30000",
      clientB,
      account(5),
    );
    check(
      [
        (await row(partInv.hand)).deposit?.entry_id,
        (await row(partInv.hand)).deposit?.amount_cents,
        (await row(partInv.hand)).writeoff_cents,
      ],
      [handDeposit.id, "30000", null],
    );
    const handLink = (
      await cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: handDeposit.id,
        expected_version: (await detail(handDeposit.id)).version,
        allocations: [{ invoice_id: partInv.hand, amount_cents: "30000" }],
      })
    ).links[0];
    check(await row(partInv.hand), undefined);
    // The source already holds that money: the link records nothing, so the invoice is never paid twice.
    check(
      [
        (await planFor(handLink.id)).amount_cents,
        (await planFor(handLink.id)).source_outstanding_cents,
      ],
      ["0", "0"],
    );
    // A later deposit past what was recorded by hand records only the difference, here all of it.
    const restDeposit = await deposit(
      "2026-05-20",
      "20000",
      clientB,
      account(5),
    );
    const restLink = (
      await cmd({
        type: "invoice.link",
        id: randomUUID(),
        entry_id: restDeposit.id,
        allocations: [{ invoice_id: partInv.hand, amount_cents: "20000" }],
      })
    ).links[0];
    check((await planFor(restLink.id)).amount_cents, "20000");

    // A link's share never depends on whether the links before or after it were sent yet, so a retry asks for the same amount.
    const orderInv = randomUUID();
    await mirror(source, [
      {
        id: orderInv,
        number: "INV-23",
        project: "proj-order",
        issued: "2026-05-01",
        total: "100000",
        payments: [
          { id: "pay-order-1", amount_cents: "30000", paid_date: "2026-05-10" },
        ],
        lines: [{ type: "hourly", amount_cents: "100000" }],
      },
    ]);
    const orderLink = async (date: string) => {
      const dep = await deposit(date, "50000", undefined, account(5));
      return (
        await cmd({
          type: "invoice.link",
          id: randomUUID(),
          entry_id: dep.id,
          allocations: [{ invoice_id: orderInv, amount_cents: "50000" }],
        })
      ).links[0];
    };
    const linkA = await orderLink("2026-05-11");
    const linkB = await orderLink("2026-05-12");
    check(
      [
        (await planFor(linkA.id)).amount_cents,
        (await planFor(linkB.id)).amount_cents,
      ],
      ["20000", "50000"],
    );
    // B is sent while A waits for a retry: A still asks for 200.00, never another 500.00.
    await asSystem(async () => {
      await db.exec("BEGIN");
      await db.query(
        "SELECT set_config('accounting.action','invoice_source.sync',true)",
      );
      await db.query(
        "UPDATE accounting.invoice_payments SET sync_state='synced',external_payment_id='pm-pay-b' WHERE id=$1",
        [linkB.id],
      );
      await db.exec("COMMIT");
    });
    check((await planFor(linkA.id)).amount_cents, "20000");

    // Part paid to the owner personally: booked for what the source shows paid, and again when the rest arrives.
    const ownerRow = (payments: object[], status = "issued") => ({
      id: partInv.owner,
      number: "INV-22",
      project: "proj-part",
      issued: "2026-05-01",
      status,
      total: "40000",
      payments,
      lines: [{ type: "hourly", amount_cents: "40000" }],
    });
    await mirror(source, [
      ownerRow([
        { id: "pay-own-1", amount_cents: "15000", paid_date: "2026-05-12" },
      ]),
    ]);
    check((await row(partInv.owner)).unexplained_cents, "15000");
    await rejects(settle(partInv.owner, "shortfall"), /ACCT_SETTLE_NOT_PAID/);
    const ownerPart = await settle(partInv.owner, "owner");
    const ownerPartEntry = await detail(ownerPart.entry_id);
    check(
      [
        ownerPartEntry.status,
        ownerPartEntry.entry_date,
        ownerPartEntry.memo,
        ownerPart.amount_cents,
      ],
      [
        "posted",
        "2026-05-12",
        "INV-22 part paid ($150.00) to the owner personally",
        "15000",
      ],
    );
    check(await entryLines(ownerPart.entry_id), [
      [distributions, "15000"],
      [account(5), "-15000"],
    ]);
    check(await pushes(ownerPart.link_id), false);
    check(await row(partInv.owner), undefined);
    await rejects(settle(partInv.owner, "owner"), /ACCT_SETTLE_NOT_PAID/);
    // The client pays the rest to the owner too: the second payment is booked on its own, once.
    await asSystem(async () => {
      await db.exec("BEGIN");
      await db.query(
        "SELECT set_config('accounting.action','invoice_source.sync',true)",
      );
      await db.query(
        "UPDATE accounting.invoices SET status='paid',payments=$2 WHERE id=$1",
        [
          partInv.owner,
          JSON.stringify([
            { id: "pay-own-1", amount_cents: "15000", paid_date: "2026-05-12" },
            { id: "pay-own-2", amount_cents: "25000", paid_date: "2026-05-15" },
          ]),
        ],
      );
      await db.exec("COMMIT");
    });
    check(
      [
        (await row(partInv.owner)).paid_in_full,
        (await row(partInv.owner)).unexplained_cents,
      ],
      [true, "25000"],
    );
    const ownerRest = await settle(partInv.owner, "owner");
    check(
      [(await detail(ownerRest.entry_id)).memo, ownerRest.amount_cents],
      ["INV-22 paid to the owner personally", "25000"],
    );
    check(await row(partInv.owner), undefined);
    await rejects(settle(partInv.owner, "owner"), /ACCT_SETTLE_NOTHING_OWED/);

    // Alex's digest carries the backlog as one info item.
    const attention = await one<any>("SELECT accounting.attention('{}') r");
    const unexplained = attention.items.filter(
      (i: any) => i.kind === "invoice_paid_unexplained",
    );
    check([unexplained.length, unexplained[0]?.severity], [1, "info"]);
    // Its amount is what the source shows paid beyond the links, part paid invoices included.
    const listedNow = (await unsettled()).unsettled;
    check(
      unexplained[0]?.amount_cents,
      String(
        listedNow.reduce(
          (sum: number, u: any) => sum + Number(u.unexplained_cents),
          0,
        ),
      ),
    );

    console.log(`Invoice sources and deposit links: ${checks} checks passed.`);
  } finally {
    await db.close();
  }
}

main().catch((e) => {
  console.error(e instanceof Error ? e.message : e);
  process.exitCode = 1;
});
