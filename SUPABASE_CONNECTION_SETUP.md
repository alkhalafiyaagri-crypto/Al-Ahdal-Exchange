# Cloud connection preparation — Al-Ahdal Exchange

## Current behavior
- Existing financial data remains in the app's local browser storage. This branch does not migrate or delete it.
- The Settings screen includes a deferred Supabase connection panel.
- Project URL and the Supabase anon/publishable key can be saved locally on this device and the Auth health endpoint can be checked later.
- No financial records are uploaded or synchronized by this preparation change. The status text explicitly says so.

## When the owner is ready to connect
1. Create a Supabase project under the owner's control.
2. Provide its Project URL and anon/publishable key in Settings. Never use the service_role key in the Android app.
3. Configure Supabase Auth, organization/branch membership, database schema, and strict Row Level Security policies.
4. Implement authenticated, idempotent synchronization with a durable local outbox and conflict handling.
5. Test two devices, offline edits, reconnect, duplicate submissions, backup/restore, and access isolation before enabling production sync.

## Financial data safety
Do not expose financial tables to unauthenticated anon access. Do not treat a successful Auth health check as proof that database access or synchronization works. A service_role key must remain server-side only. Keep a verified backup before any future data migration.
