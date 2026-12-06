import {
  accountingMigrations,
  accountingCanonicalSql,
  accountingTaxDependencySql,
} from "./accounting-schema";
import { PGlite } from "@electric-sql/pglite";
import { fixtureOwner } from "../src/lib/accounting/fixtures";

export async function accountingTestDb(
  source: "migrations" | "canonical" = "migrations",
  options: { withoutRoles?: string[] } = {},
) {
  const db = new PGlite();
  try {
    await db.exec(`CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role BYPASSRLS;
    CREATE SCHEMA auth; CREATE TABLE auth.users(id uuid PRIMARY KEY);
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
    GRANT USAGE ON SCHEMA auth TO authenticated,anon,service_role;
    GRANT EXECUTE ON FUNCTION auth.uid() TO authenticated,anon,service_role;`);
    await db.exec(`CREATE SCHEMA storage;
    CREATE TABLE storage.buckets(id text PRIMARY KEY,name text,public boolean DEFAULT false,file_size_limit bigint,allowed_mime_types text[]);
    CREATE TABLE storage.objects(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),bucket_id text REFERENCES storage.buckets(id),name text,metadata jsonb DEFAULT '{}');
    ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
    GRANT USAGE ON SCHEMA storage TO authenticated,anon;GRANT SELECT,INSERT,UPDATE,DELETE ON storage.objects TO authenticated,anon;`);
    await db.exec(await accountingTaxDependencySql());
    if (source === "canonical") await db.exec(await accountingCanonicalSql());
    else
      for (const migration of await accountingMigrations())
        await db.exec(migration.sql);
    await db.exec(
      "INSERT INTO public.business_profile(legal_name,entity_type,tax_classification) VALUES('Valiance Media LLC','llc','s_corp') ON CONFLICT DO NOTHING",
    );
    // Production seeds no accounts; the suites expect the system roles an
    // owner assigns on the Accounts screen, so the fixture creates them here.
    // A suite can leave roles out to stand for books that never assigned them.
    const roles = [
      [
        "Uncategorized income",
        "income",
        "uncategorized",
        "uncategorized_income",
      ],
      [
        "Uncategorized expense",
        "expense",
        "uncategorized",
        "uncategorized_expense",
      ],
      [
        "Opening retained earnings",
        "equity",
        "retained_earnings",
        "opening_retained_earnings",
      ],
      ["Transfers in transit", "asset", "transit", "transfers_in_transit"],
      ["Undeposited funds", "asset", "undeposited", "undeposited_funds"],
      ["Due to shareholder", "liability", "loan", "due_to_shareholder"],
      ["Owner distributions", "equity", "owner_equity", "distributions"],
      ["Owner contributions", "equity", "owner_equity", "contributions"],
      ["Officer wages", "expense", "payroll_expense", "officer_wages"],
      [
        "Employer payroll taxes",
        "expense",
        "payroll_expense",
        "employer_payroll_taxes",
      ],
      ["Merchant fees", "expense", "operating_expense", "merchant_fees"],
    ].filter((role) => !options.withoutRoles?.includes(role[3]));
    await db.exec(`INSERT INTO accounting.accounts(name,type,subtype,system_purpose) VALUES
      ${roles.map((role) => `(${role.map((value) => `'${value}'`).join(",")})`).join(",\n      ")};
      INSERT INTO accounting.accounts(name,type,subtype) VALUES
      ('Cash on hand','asset','cash'),('Business checking','asset','bank'),('Business credit card','liability','card'),
      ('Service revenue','income','revenue'),('Software','expense','operating_expense'),('Office expenses','expense','operating_expense');`);
    await db.query("INSERT INTO auth.users(id) VALUES($1)", [fixtureOwner]);
    await db.query(
      "INSERT INTO accounting.settings(owner_user_id) VALUES($1)",
      [fixtureOwner],
    );
    await db.query(
      "INSERT INTO public.team_members(auth_user_id,name,email,role) VALUES($1,'Fixture Owner','owner@fixture.test','owner')",
      [fixtureOwner],
    );
    await db.exec("SET ROLE authenticated;");
    await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)", [
      fixtureOwner,
    ]);
    return db;
  } catch (error) {
    // Failed setup must release the WASM worker even before a suite receives the database.
    await db.close();
    throw error;
  }
}
