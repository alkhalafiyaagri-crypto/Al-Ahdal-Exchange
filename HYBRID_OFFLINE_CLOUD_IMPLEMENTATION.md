# Offline / online implementation foundation

This branch is deliberately additive. It does not modify the existing Android UI or local data.

## Database work committed on this branch
- `202612270001_exchange_core.sql` establishes the initial branch-scoped remittance schema and atomic payout RPC.
- `202612270002_idempotency_and_security_hardening.sql` hardens retries: the same client operation ID returns the original record only when the complete payload and creator match; changed-payload replays are rejected. Confirmation/payout sync events are idempotent, and the security-definer functions use a constrained search path.
- The payout RPC locks the remittance row and enforces a unique payout record. This is a database design safeguard, not proof of production behavior until applied and concurrency-tested on the actual Supabase project.

## Current implementation status (do not interpret as production-ready)
- Android shell/UI: existing WebView app retained.
- Encrypted Room database + Android Keystore: NOT IMPLEMENTED.
- Durable WorkManager submission/sync queue: NOT IMPLEMENTED.
- Existing localStorage-to-database migration: NOT IMPLEMENTED.
- Supabase project deployment, branch provisioning, Auth users and RLS verification: NOT CONFIGURED / NOT VERIFIED.
- Edge Functions for inbound sync, SMS enqueue/dispatch and retries: NOT IMPLEMENTED.
- Google OAuth + encrypted Drive appDataFolder backup/restore: NOT IMPLEMENTED.
- Real-device and two-branch concurrency tests: NOT RUN.
- Release signing: NOT CONFIGURED. A debug APK is not a production release.

## Required production work before live money movement
1. Create a Supabase project and apply both migrations in filename order.
2. Provision branches and map each Supabase Auth user to exactly one active branch and role. Do not allow public self-registration to assign roles.
3. Implement authenticated Edge Functions for inbound sync, SMS enqueue-after-confirmation, and retry processing. Keep service-role and SMS provider secrets in Supabase secrets only.
4. Add Room encrypted local storage and a durable WorkManager outbox in Android. Existing WebView localStorage must be migrated without deleting the source until verification succeeds.
5. Add Google OAuth 2.0 Drive appDataFolder backup. Encrypt backup payload locally with a key protected by Android Keystore; never upload plaintext customer data or embed OAuth client secrets/service-role keys in the APK.
6. Build and run device tests for offline creation, process death, reconnect, duplicate retries, cross-branch inbound sync, simultaneous payout, backup/restore, and SMS retry.
7. Configure a release signing key securely and produce a signed release APK only after the above checks pass.

## Financial safety rules
- Local/offline-created records are pending submissions, not centrally confirmed remittances.
- A branch must not pay a locally queued or unconfirmed incoming remittance.
- Only the central server's successful atomic payout transition is proof of payout.
- SMS must be queued only after central confirmation; never claim delivery before the provider confirms it.

## Configuration that cannot be fabricated
A real Supabase project, Google OAuth consent/client configuration, SMS provider credentials, and release signing credentials must be created/authorized by their owners. No secrets belong in source control or the APK. Until these are configured and tested, this branch is not a production remittance system and no APK should be represented as such.
