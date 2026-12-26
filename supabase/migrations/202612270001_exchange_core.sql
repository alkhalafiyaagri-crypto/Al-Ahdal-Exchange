-- Al-Ahdal Exchange: additive central remittance foundation
-- Apply only to a NEW Supabase project after reviewing branch/user provisioning.
-- Never expose service_role keys in the Android app.

create extension if not exists pgcrypto;

create table if not exists public.exchange_branches (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.exchange_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  branch_id uuid not null references public.exchange_branches(id),
  role text not null check (role in ('admin','operator','cashier','auditor')),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.remittances (
  id uuid primary key default gen_random_uuid(),
  client_operation_id uuid not null,
  source_branch_id uuid not null references public.exchange_branches(id),
  destination_branch_id uuid not null references public.exchange_branches(id),
  created_by uuid not null references auth.users(id),
  sender_name text not null,
  sender_phone text,
  beneficiary_name text not null,
  beneficiary_phone text,
  amount numeric(20,4) not null check (amount > 0),
  currency text not null check (currency ~ '^[A-Z]{3,8}$'),
  fee numeric(20,4) not null default 0 check (fee >= 0),
  notes text,
  status text not null default 'server_confirmed'
    check (status in ('server_confirmed','ready_for_payout','paid','cancelled','rejected')),
  created_at timestamptz not null default now(),
  confirmed_at timestamptz not null default now(),
  paid_at timestamptz,
  version bigint not null default 1,
  unique (source_branch_id, client_operation_id)
);

create index if not exists remittances_destination_status_idx
  on public.remittances(destination_branch_id, status, created_at desc);
create index if not exists remittances_source_created_idx
  on public.remittances(source_branch_id, created_at desc);

create table if not exists public.remittance_payouts (
  id uuid primary key default gen_random_uuid(),
  remittance_id uuid not null unique references public.remittances(id),
  paid_by uuid not null references auth.users(id),
  paying_branch_id uuid not null references public.exchange_branches(id),
  payout_reference text not null unique,
  paid_at timestamptz not null default now()
);

create table if not exists public.remittance_sync_events (
  id uuid primary key default gen_random_uuid(),
  remittance_id uuid references public.remittances(id),
  branch_id uuid not null references public.exchange_branches(id),
  client_operation_id uuid not null,
  event_type text not null check (event_type in ('submitted','confirmed','rejected','payout','sync_error')),
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create table if not exists public.sms_outbox (
  id uuid primary key default gen_random_uuid(),
  remittance_id uuid not null references public.remittances(id),
  recipient_phone text not null,
  message text not null,
  status text not null default 'pending'
    check (status in ('pending','sending','sent','failed')),
  attempts integer not null default 0 check (attempts >= 0),
  provider_message_id text,
  last_error text,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  unique (remittance_id, recipient_phone)
);

create or replace function public.current_user_branch()
returns uuid
language sql stable security definer
set search_path = public
as $$
  select branch_id from public.exchange_profiles
  where user_id = auth.uid() and active = true
$$;

create or replace function public.current_user_role()
returns text
language sql stable security definer
set search_path = public
as $$
  select role from public.exchange_profiles
  where user_id = auth.uid() and active = true
$$;

alter table public.exchange_branches enable row level security;
alter table public.exchange_profiles enable row level security;
alter table public.remittances enable row level security;
alter table public.remittance_payouts enable row level security;
alter table public.remittance_sync_events enable row level security;
alter table public.sms_outbox enable row level security;

drop policy if exists branches_read_authenticated on public.exchange_branches;
create policy branches_read_authenticated on public.exchange_branches
  for select to authenticated using (active = true);

drop policy if exists profile_read_self on public.exchange_profiles;
create policy profile_read_self on public.exchange_profiles
  for select to authenticated using (user_id = auth.uid());

drop policy if exists remittances_read_involved_branches on public.remittances;
create policy remittances_read_involved_branches on public.remittances
  for select to authenticated
  using (source_branch_id = public.current_user_branch()
      or destination_branch_id = public.current_user_branch());

-- Clients cannot insert records directly as confirmed. Submission must pass through
-- this authenticated, idempotent RPC so the central server owns confirmation.
drop policy if exists remittances_insert_source_branch on public.remittances;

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
set search_path = public
as $$
declare
  v_branch uuid;
  v_row public.remittances%rowtype;
begin
  if auth.uid() is null then
    raise exception 'authentication_required' using errcode = '28000';
  end if;
  v_branch := public.current_user_branch();
  if v_branch is null or public.current_user_role() not in ('admin','operator') then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 or p_fee is null or p_fee < 0 then
    raise exception 'invalid_amount_or_fee' using errcode = '22023';
  end if;
  if p_sender_name is null or btrim(p_sender_name) = ''
     or p_beneficiary_name is null or btrim(p_beneficiary_name) = '' then
    raise exception 'sender_and_beneficiary_required' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.exchange_branches
    where id = p_destination_branch_id and active = true
  ) then
    raise exception 'destination_branch_unavailable' using errcode = '22023';
  end if;

  insert into public.remittances (
    client_operation_id, source_branch_id, destination_branch_id, created_by,
    sender_name, sender_phone, beneficiary_name, beneficiary_phone,
    amount, currency, fee, notes, status, confirmed_at
  ) values (
    p_client_operation_id, v_branch, p_destination_branch_id, auth.uid(),
    btrim(p_sender_name), p_sender_phone, btrim(p_beneficiary_name), p_beneficiary_phone,
    p_amount, upper(p_currency), p_fee, p_notes, 'server_confirmed', now()
  )
  on conflict (source_branch_id, client_operation_id)
  do update set client_operation_id = excluded.client_operation_id
  returning * into v_row;

  insert into public.remittance_sync_events
    (remittance_id, branch_id, client_operation_id, event_type)
  values (v_row.id, v_branch, v_row.client_operation_id, 'confirmed');

  return v_row;
end;
$$;

revoke all on function public.submit_remittance(uuid,uuid,text,text,text,text,numeric,text,numeric,text) from public;
grant execute on function public.submit_remittance(uuid,uuid,text,text,text,text,numeric,text,numeric,text) to authenticated;

drop policy if exists payouts_read_involved_branch on public.remittance_payouts;
create policy payouts_read_involved_branch on public.remittance_payouts
  for select to authenticated
  using (paying_branch_id = public.current_user_branch());

drop policy if exists sync_events_read_own_branch on public.remittance_sync_events;
create policy sync_events_read_own_branch on public.remittance_sync_events
  for select to authenticated using (branch_id = public.current_user_branch());

-- No client-side UPDATE/DELETE policies are intentionally provided.
-- All state transitions must go through trusted server-side functions.

create or replace function public.pay_remittance(
  p_remittance_id uuid,
  p_payout_reference text
)
returns public.remittance_payouts
language plpgsql
security definer
set search_path = public
as $$
declare
  v_branch uuid;
  v_remittance public.remittances%rowtype;
  v_payout public.remittance_payouts%rowtype;
begin
  if auth.uid() is null then
    raise exception 'authentication_required' using errcode = '28000';
  end if;

  v_branch := public.current_user_branch();
  if v_branch is null or public.current_user_role() not in ('admin','cashier') then
    raise exception 'not_authorized' using errcode = '42501';
  end if;

  select * into v_remittance
  from public.remittances
  where id = p_remittance_id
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

  insert into public.remittance_payouts
    (remittance_id, paid_by, paying_branch_id, payout_reference)
  values
    (p_remittance_id, auth.uid(), v_branch, p_payout_reference)
  returning * into v_payout;

  update public.remittances
    set status = 'paid', paid_at = now(), version = version + 1
    where id = p_remittance_id;

  insert into public.remittance_sync_events
    (remittance_id, branch_id, client_operation_id, event_type)
  values
    (p_remittance_id, v_branch, v_remittance.client_operation_id, 'payout');

  return v_payout;
exception
  when unique_violation then
    raise exception 'already_paid_or_duplicate_reference' using errcode = '23505';
end;
$$;

revoke all on function public.pay_remittance(uuid,text) from public;
grant execute on function public.pay_remittance(uuid,text) to authenticated;

-- Keep sms_outbox inaccessible to client roles. A trusted Edge Function/service worker
-- inserts and processes rows only after a server-confirmed remittance is committed.
revoke all on public.sms_outbox from anon, authenticated;
revoke all on public.remittance_sync_events from anon, authenticated;
