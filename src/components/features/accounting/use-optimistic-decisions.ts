"use client";
import { useCallback, useEffect, useRef, useState } from "react";
import type { AccountingQuery } from "@/lib/accounting/read-cache";
import type { WorkflowCommand } from "@/lib/accounting/workflows";
import { useAccountingCache } from "./accounting-cache";
import { postAccountingCommand } from "./use-accounting-command";

type Versioned = { id: string; version: number };

/** Several decisions in a row share one refresh of the reads they touch. */
const REFRESH_DELAY_MS = 300;

/**
 * Approve, dismiss and similar one-click decisions, shown the moment they are
 * made. Each decision is remembered against the version it was made on, so a
 * read that lands before the save still shows it, and a read after the save
 * (a newer version) replaces it. The save runs behind the screen; a failure
 * puts the record back and returns the reason. Afterwards only the reads the
 * decision touches are refreshed, kept on screen while they load. Pass
 * `touches` as a module-level function so its identity never changes.
 */
export function useOptimisticDecisions<T extends Versioned>(
  touches: (query: AccountingQuery) => boolean,
) {
  const cache = useAccountingCache();
  const [decided, setDecided] = useState<
    Record<string, { version: number; patch: Partial<T> | null }>
  >({});
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const queue = useRef<Promise<unknown>>(Promise.resolve());
  const refresh = useCallback(() => {
    timer.current = null;
    cache.dropWhere(touches);
  }, [cache, touches]);
  // Leaving the screen still refreshes what a decision changed.
  useEffect(
    () => () => {
      if (timer.current) {
        clearTimeout(timer.current);
        refresh();
      }
    },
    [refresh],
  );

  /** The records as the owner decided them: patched, or gone when the patch is null. */
  function apply(rows: T[]): T[] {
    return rows.flatMap((row) => {
      const decision = decided[row.id];
      if (!decision || decision.version !== row.version) return [row];
      return decision.patch ? [{ ...row, ...decision.patch }] : [];
    });
  }

  /**
   * A decided record still carries the version it was decided on until its
   * fresh read lands, so any other save to it now would be refused as stale.
   */
  function settling(row: T): boolean {
    return decided[row.id]?.version === row.version;
  }

  /**
   * Show the decision now and save it; resolves to the error, or "" once
   * saved. Saves run one at a time, in the order decided, and a command given
   * as a function is built just before its own save, after the ones ahead of
   * it have landed (a command that names the books' revision reads it there).
   */
  function decide(
    rows: T[],
    patch: Partial<T> | null,
    command: WorkflowCommand | (() => Promise<WorkflowCommand>),
  ): Promise<string> {
    setDecided((previous) => ({
      ...previous,
      ...Object.fromEntries(
        rows.map((row) => [row.id, { version: row.version, patch }]),
      ),
    }));
    const saved = queue.current.then(async () => {
      let failure = "";
      try {
        await postAccountingCommand(
          crypto.randomUUID(),
          typeof command === "function" ? await command() : command,
        );
      } catch (e) {
        failure =
          e instanceof Error ? e.message : "Unable to save. Try that again.";
        setDecided((previous) => {
          const next = { ...previous };
          for (const row of rows) delete next[row.id];
          return next;
        });
      }
      // A failure may mean the record changed elsewhere: read it again either way.
      if (timer.current) clearTimeout(timer.current);
      timer.current = setTimeout(refresh, REFRESH_DELAY_MS);
      return failure;
    });
    queue.current = saved;
    return saved;
  }

  return { apply, settling, decide };
}
