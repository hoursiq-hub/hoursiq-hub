-- Run this in Supabase SQL Editor for the receipt ledger.
create table if not exists public.receipts (
  id uuid primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  receipt_number text not null,
  receipt_date date not null,
  customer_name text not null,
  phone text not null default '',
  item_name text not null,
  quantity integer not null default 1 check (quantity > 0),
  amount numeric(14,0) not null check (amount >= 0),
  payment_method text not null default '',
  notes text not null default '',
  archived boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(owner_id, receipt_number)
);

alter table public.receipts enable row level security;

drop policy if exists "Users can read their own receipts" on public.receipts;
create policy "Users can read their own receipts" on public.receipts
  for select to authenticated using ((select auth.uid()) = owner_id);

drop policy if exists "Users can create their own receipts" on public.receipts;
create policy "Users can create their own receipts" on public.receipts
  for insert to authenticated with check ((select auth.uid()) = owner_id);

drop policy if exists "Users can update their own receipts" on public.receipts;
create policy "Users can update their own receipts" on public.receipts
  for update to authenticated using ((select auth.uid()) = owner_id)
  with check ((select auth.uid()) = owner_id);

drop policy if exists "Users can delete their own receipts" on public.receipts;
create policy "Users can delete their own receipts" on public.receipts
  for delete to authenticated using ((select auth.uid()) = owner_id);

create index if not exists receipts_owner_date_idx on public.receipts(owner_id, receipt_date desc);

