# BiasharaOS deployment and database setup

## Current status

- Frontend preview: deployed separately on Vercel.
- Git source: `sirniceofficial/BiasharaOs`, branch `main`.
- Current app data: browser-local preview data. It is not yet a production multi-user system.
- Database migration: `supabase/migrations/202612230001_biasharaos_multi_tenant_core.sql`.
- The migration has **not** been applied to a live database.

## Non-negotiable project isolation

Do not apply the BiasharaOS migration to any Supabase project that is used by another product.

In particular, keep the existing SIR NICE Filling Stations project untouched. Do not run SQL, migrations, seed scripts, resets, or schema changes against it.

The inactive `Eccomerce001` project is not approved for reuse or modification. Inspecting it would require it to become accessible, and any reuse requires a separate explicit decision after a read-only inventory.

## Current Free-tier constraint

The Supabase organization currently lists two projects:
- `Eccomerce001` — inactive.
- `sirniceofficial's Project` — active and reserved for the separate Filling Stations project.

Creating/restoring another project was previously blocked by the Free-tier project quota. Do not upgrade, delete, pause, or repurpose a project without the owner's explicit approval.

## Safe provisioning sequence

1. Confirm an isolated project named for BiasharaOS is available in the intended Supabase organization and is active.
2. Confirm the project is dedicated to BiasharaOS and contains no data that must be preserved.
3. Review the complete migration and validate it in a disposable/test database first.
4. Apply the migration only to the dedicated BiasharaOS project.
5. Verify RLS is enabled and test cross-business access denial using two separate test businesses and users.
6. Test stock deduction, goods receiving, credit repayments, duplicate sale transaction IDs, and daily closing.
7. Only after those tests, configure the frontend with the project URL and publishable/anon key.
8. Never put a Supabase service-role key in browser code, Vite variables, or any public Vercel environment variable.

## Frontend environment variables

When the dedicated project is ready, configure:

```env
VITE_SUPABASE_URL=https://YOUR-DEDICATED-PROJECT.supabase.co
VITE_SUPABASE_ANON_KEY=YOUR_PROJECT_PUBLISHABLE_OR_ANON_KEY
```

These are public client configuration values; database security must come from correctly tested Row Level Security policies. Do not use a service-role key in the browser.

## Before real customer data

The current browser-local preview and JSON backup are useful for demonstrations only. They do not provide cloud synchronization, secure employee login, tenant isolation, or reliable multi-device backups. Do not enter real customer debts or rely on the preview for financial closing until the cloud implementation and security tests are complete.
