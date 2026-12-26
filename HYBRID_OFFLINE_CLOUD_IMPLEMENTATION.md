# Offline / online implementation foundation

This branch is deliberately additive. It does not modify the existing Android UI or local data.

## What this migration provides
- Branch-scoped authenticated profiles.
- Central remittance records with a unique (source branch, client operation ID) idempotency key.
- Read access limited to the sender or destination branch.
- No direct client-side UPDATE/DELETE of financial records.
- Atomic payout RPC: row lock + unique payout per remittance + destination-branch and cashier authorization checks.
- SMS outbox table reserved for trusted server-side processing.

## Required production work before live money movement
1. Create a Supabase project and apply `supabase/migrations/202612270001_exchange_core.sql`.
2. Provision branches and map each Supabase Auth user to exactly one active branch and role. Do not allow public self-registration to assign roles.
3. Implement authenticated Edge Functions for idempotent submission, inbound sync, SMS enqueue-after-confirmation, and retry processing. Keep service-role and SMS provider secrets in Supabase secrets only.
4. Add Room encrypted local storage and a durable WorkManager outbox in Android. Existing WebView localStorage must be migrated without deleting the source until verification succeeds.
5. Add Google OAuth 2.0 Drive appDataFolder backup. Encrypt backup payload locally with a key protected by Android Keystore; never upload plaintext customer data or embed OAuth client secrets/service-role keys in the APK.
6. Build and run device tests for offline creation, process death, reconnect, duplicate retries, cross-branch inbound sync, simultaneous payout, backup/restore, and SMS retry.

## Financial safety rules
- Local/offline-created records are pending submissions, not centrally confirmed remittances.
- A branch must not pay a locally queued or unconfirmed incoming remittance.
- Only the central server's successful atomic payout transition is proof of payout.
- SMS must be queued only after central confirmation; never claim delivery before the provider confirms it.

## Configuration that cannot be fabricated
A real Supabase project, Google OAuth consent/client configuration, and SMS provider credentials must be created/authorized by their owners. No secrets belong in source control or the APK. Until these are configured and tested, this branch is not a production remittance system and no APK should be represented as such.
