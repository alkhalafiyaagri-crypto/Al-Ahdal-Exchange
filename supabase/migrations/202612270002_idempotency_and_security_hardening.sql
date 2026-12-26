-- Hardening patch for the initial remittance foundation.
-- Apply after 202612270001_exchange_core.sql. This migration is additive and
-- makes client retries payload-safe and sync-event creation idempotent.

-- Prevent duplicate logical events caused by a retried submission/payout.
delete from public.remittance_sync_events a
using public.remittance_sync_events b
where a.remittance_id = b.remittance_id
  and a.event_type = b.event_type
  and a.remittance_id is not null
  and a.ctid > b.ctid;

create unique index if not exists remittance_sync_events_once_per_type
  on public.remittance_sync_events(remittance_id, event_type)
  where remittance_id is not null;

create or replace function public.current_user_branch()
returns uuid
language sql
stable
security definer
set search_path = pg_catalog, public, auth
as $$
  select p.branch_id
  from public.exchange_profiles as p
  where p.user_id = auth.uid() and p.active = true
$$;

create or replace function public.current_user_role()
returns text
language sql
stable
security definer
set search_path = pg_catalog, public, auth
as $$
  select p.role
  from public.exchange_profiles as p
  where p.user_id = auth.uid() and p.active = true
$$;

revoke all on function public.current_user_branch() from public;
revoke all on function public.current_user_role() from public;
grant execute on function public.current_user_branch() to authenticated;
grant execute on function public.current_user_role() to authenticated;

create or replace function public.submit_remittance(
  p_client_operation_id uuid,
  p_destination_branch_id uuid,
  p_sender_name text,
  p_sender_phone text,
  p_beneficiary_name text,
  p_beneficiary_phone text,
  p_amount numeric,
  p_currency text,
  p_fee numeric default 0,
  p_notes text default null
)
returns public.remittances
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_branch uuid;
  v_row public.remittances%rowtype;
  v_sender text;
  v_beneficiary text;
  v_currency text;
begin
  if auth.uid() is null then
    raise exception 'authentication_required' using errcode = '28000';
  end if;

  if p_client_operation_id is null then
    raise exception 'client_operation_id_required' using errcode = '22023';
  end if;

  v_branch := public.current_user_branch();
  if v_branch is null or public.current_user_role() not in ('admin','operator') then
    raise exception 'not_authorized' using errcode = '42501';
  end if;

  v_sender := nullif(btrim(p_sender_name), '');
  v_beneficiary := nullif(btrim(p_beneficiary_name), '');
  v_currency := upper(btrim(coalesce(p_currency, '')));

  if p_amount is null or p_amount <= 0 or p_fee is null or p_fee < 0 then
    raise exception 'invalid_amount_or_fee' using errcode = '22023';
  end if;
  if v_sender is null or v_beneficiary is null then
    raise exception 'sender_and_beneficiary_required' using errcode = '22023';
  end if;
  if v_currency !~ '^[A-Z]{3,8}$' then
    raise exception 'invalid_currency' using errcode = '22023';
  end if;
  if p_destination_branch_id is null or p_destination_branch_id = v_branch
     or not exists (
       select 1 from public.exchange_branches
       where id = p_destination_branch_id and active = true
     ) then
    raise exception 'destination_branch_unavailable' using errcode = '22023';
  end if;

  -- First request creates the central record. A retry never rewrites its payload.
  insert into public.remittances (
    client_operation_id, source_branch_id, destination_branch_id, created_by,
    sender_name, sender_phone, beneficiary_name, beneficiary_phone,
    amount, currency, fee, notes, status, confirmed_at
  ) values (
    p_client_operation_id, v_branch, p_destination_branch_id, auth.uid(),
    v_sender, p_sender_phone, v_beneficiary, p_beneficiary_phone,
    p_amount, v_currency, p_fee, p_notes, 'server_confirmed', now()
  )
  on conflict (source_branch_id, client_operation_id) do nothing;

  select r.* into v_row
  from public.remittances as r
  where r.source_branch_id = v_branch
    and r.client_operation_id = p_client_operation_id
  for update;

  if not found then
    raise exception 'submission_not_persisted' using errcode = '40001';
  end if;

  -- Reusing an operation ID with different content is a hard error, not an update.
  if v_row.created_by is distinct from auth.uid()
     or v_row.destination_branch_id is distinct from p_destination_branch_id
     or v_row.sender_name is distinct from v_sender
     or v_row.sender_phone is distinct from p_sender_phone
     or v_row.beneficiary_name is distinct from v_beneficiary
     or v_row.beneficiary_phone is distinct from p_beneficiary_phone
     or v_row.amount is distinct from p_amount
     or v_row.currency is distinct from v_currency
     or v_row.fee is distinct from p_fee
     or v_row.notes is distinct from p_notes then
    raise exception 'idempotency_key_payload_mismatch' using errcode = '22023';
  end if;

  insert into public.remittance_sync_events
    (remittance_id, branch_id, client_operation_id, event_type)
  values (v_row.id, v_branch, v_row.client_operation_id, 'confirmed')
  on conflict do nothing;

  return v_row;
end;
$$;

revoke all on function public.submit_remittance(uuid,uuid,text,text,text,text,numeric,text,numeric,text) from public;
grant execute on function public.submit_remittance(uuid,uuid,text,text,text,text,numeric,text,numeric,text) to authenticated;

create or replace function public.pay_remittance(
  p_remittance_id uuid,
  p_payout_reference text
)
returns public.remittance_payouts
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_branch uuid;
  v_remittance public.remittances%rowtype;
  v_payout public.remittance_payouts%rowtype;
  v_reference text;
begin
  if auth.uid() is null then
    raise exception 'authentication_required' using errcode = '28000';
  end if;

  v_reference := nullif(btrim(p_payout_reference), '');
  if p_remittance_id is null or v_reference is null then
    raise exception 'remittance_and_payout_reference_required' using errcode = '22023';
  end if;

  v_branch := public.current_user_branch();
  if v_branch is null or public.current_user_role() not in ('admin','cashier') then
    raise exception 'not_authorized' using errcode = '42501';
  end if;

  select r.* into v_remittance
  from public.remittances as r
  where r.id = p_remittance_id
  for update;

  if not found then
    raise exception 'remittance_not_found' using errcode = 'P0002';
  end if;
  if v_remittance.destination_branch_id <> v_branch then
    raise exception 'wrong_destination_branch' using errcode = '42501';
  end if;
  if v_remittance.status not in ('server_confirmed','ready_for_payout') then
    raise exception 'remittance_not_payable' using errcode = 'P0001';
  end if;

  -- Row lock serializes concurrent payout attempts; unique remittance_id is a second guard.
  insert into public.remittance_payouts
    (remittance_id, paid_by, paying_branch_id, payout_reference)
  values
    (p_remittance_id, auth.uid(), v_branch, v_reference)
  returning * into v_payout;

  update public.remittances
  set status = 'paid', paid_at = now(), version = version + 1
  where id = p_remittance_id;

  insert into public.remittance_sync_events
    (remittance_id, branch_id, client_operation_id, event_type)
  values
    (p_remittance_id, v_branch, v_remittance.client_operation_id, 'payout')
  on conflict do nothing;

  return v_payout;
exception
  when unique_violation then
    raise exception 'already_paid_or_duplicate_reference' using errcode = '23505';
end;
$$;

revoke all on function public.pay_remittance(uuid,text) from public;
grant execute on function public.pay_remittance(uuid,text) to authenticated;
