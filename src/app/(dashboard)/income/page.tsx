import { createClient } from "@/lib/supabase/server";
import { readRows } from "@/lib/supabase/read";
import { IncomeListContent } from "@/components/features/income/income-list-content";
import { isDemoMode } from "@/lib/demo";
import {
  demoIncomeEntries,
  demoIncomeSources,
  demoIncomeAmountsPlain,
} from "@/lib/demo/data";
import { AccessDenied } from "@/components/features/access-denied";
import { canAccess } from "@/lib/team/access";

export const metadata = {
  title: "Income",
};

export default async function IncomePage() {
  if (!(await canAccess("income.read"))) return <AccessDenied area="Income" />;
  // Return demo data if in demo mode
  if (isDemoMode()) {
    return (
      <IncomeListContent
        entries={demoIncomeEntries}
        sources={demoIncomeSources}
        amounts={demoIncomeAmountsPlain}
      />
    );
  }

  const supabase = await createClient();

  const [entriesRead, sourcesRead, amountsRead] = await Promise.all([
    supabase
      .from("income_entries")
      .select("*")
      .is("deleted_at", null)
      .order("month", { ascending: false }),
    supabase
      .from("income_sources")
      .select("*")
      .is("deleted_at", null)
      .order("name"),
    supabase.from("income_amounts").select("*"),
  ]);

  return (
    <IncomeListContent
      entries={readRows("Income entries", entriesRead)}
      sources={readRows("Income sources", sourcesRead)}
      amounts={readRows("Income amounts", amountsRead)}
    />
  );
}
