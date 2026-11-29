-- Receipt books: 50 receipts per ledger, with a transaction-safe number allocator.
create table if not exists public.ledger_books (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  ledger_number integer not null check (ledger_number > 0),
  first_receipt_number bigint not null check (first_receipt_number > 0),
  last_receipt_number bigint not null check (last_receipt_number >= first_receipt_number),
  next_receipt_number bigint not null check (next_receipt_number > 0),
  capacity integer not null default 50 check (capacity = 50),
  receipts_count integer not null default 0 check (receipts_count between 0 and 50),
  status text not null default 'open' check (status in ('open','closed')),
  created_at timestamptz not null default now(),
  closed_at timestamptz,
  unique(owner_id, ledger_number)
);

alter table public.receipts add column if not exists ledger_book_id uuid references public.ledger_books(id) on delete set null;
alter table public.receipts add column if not exists ledger_number integer;
create unique index if not exists ledger_books_one_open_per_owner on public.ledger_books(owner_id) where status='open';

do $$
begin
  if not exists (select 1 from pg_constraint where conname='receipts_received_not_over_total' and conrelid='public.receipts'::regclass) then
    alter table public.receipts add constraint receipts_received_not_over_total check (amount <= total_amount);
  end if;
end $$;

alter table public.ledger_books enable row level security;
drop policy if exists "Users can read their own ledger books" on public.ledger_books;
create policy "Users can read their own ledger books" on public.ledger_books for select to authenticated using ((select auth.uid())=owner_id);
revoke all on public.ledger_books from anon, authenticated;
grant select on public.ledger_books to authenticated;
revoke insert on public.receipts from anon, authenticated;
grant select, update, delete on public.receipts to authenticated;
drop policy if exists "Users can create their own receipts" on public.receipts;
drop policy if exists "Receipt creation uses sequence allocator" on public.receipts;
create policy "Receipt creation uses sequence allocator" on public.receipts for insert to authenticated with check (false);

create or replace function public.prevent_receipt_sequence_edits()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
  if old.ledger_book_id is distinct from new.ledger_book_id or old.ledger_number is distinct from new.ledger_number then
    raise exception 'Ledger assignment is managed by the receipt sequence';
  end if;
  if old.ledger_book_id is not null and old.receipt_number is distinct from new.receipt_number then
    raise exception 'Receipt numbers in an assigned ledger cannot be changed';
  end if;
  return new;
end
$$;
revoke all on function public.prevent_receipt_sequence_edits() from public, anon, authenticated;
drop trigger if exists prevent_receipt_sequence_edits on public.receipts;
create trigger prevent_receipt_sequence_edits before update on public.receipts for each row execute function public.prevent_receipt_sequence_edits();

create or replace function public.create_receipt_with_sequence(
  p_receipt jsonb,
  p_manual_receipt_number bigint default null,
  p_initial_ledger_number integer default 1636,
  p_initial_receipt_number bigint default 80451,
  p_capacity integer default 50
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_owner uuid := auth.uid();
  v_book public.ledger_books%rowtype;
  v_prev public.ledger_books%rowtype;
  v_receipt public.receipts%rowtype;
  v_number bigint;
  v_next bigint;
  v_total numeric := coalesce((p_receipt->>'total_amount')::numeric,0);
  v_amount numeric := coalesce((p_receipt->>'amount')::numeric,0);
  v_id uuid := coalesce(nullif(p_receipt->>'id','')::uuid, gen_random_uuid());
begin
  if v_owner is null then raise exception 'Sign in is required'; end if;
  if p_capacity <> 50 or p_initial_ledger_number < 1 or p_initial_receipt_number < 1 then raise exception 'Invalid ledger sequence settings'; end if;
  if v_amount > v_total then raise exception 'Received amount exceeds receipt total'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_owner::text,0));
  select * into v_book from public.ledger_books where owner_id=v_owner and status='open' for update;
  if not found then
    select * into v_prev from public.ledger_books where owner_id=v_owner order by ledger_number desc limit 1 for update;
    if found then
      insert into public.ledger_books(owner_id,ledger_number,first_receipt_number,last_receipt_number,next_receipt_number,capacity,status)
      values(v_owner,v_prev.ledger_number+1,v_prev.last_receipt_number+1,v_prev.last_receipt_number+50,v_prev.last_receipt_number+1,50,'open')
      returning * into v_book;
    else
      insert into public.ledger_books(owner_id,ledger_number,first_receipt_number,last_receipt_number,next_receipt_number,capacity,status)
      values(v_owner,p_initial_ledger_number,p_initial_receipt_number,p_initial_receipt_number+49,p_initial_receipt_number,50,'open')
      returning * into v_book;
    end if;
  end if;
  v_number := coalesce(p_manual_receipt_number,v_book.next_receipt_number);
  if v_number < v_book.first_receipt_number or v_number > v_book.last_receipt_number then
    raise exception 'Receipt number must be between % and %',v_book.first_receipt_number,v_book.last_receipt_number;
  end if;
  if exists(select 1 from public.receipts where owner_id=v_owner and receipt_number=v_number::text) then raise exception 'Receipt number already used'; end if;
  insert into public.receipts(id,owner_id,receipt_number,receipt_date,customer_name,phone,item_name,quantity,total_amount,amount,payment_method,notes,archived,ledger_book_id,ledger_number,updated_at)
  values(v_id,v_owner,v_number::text,(p_receipt->>'receipt_date')::date,p_receipt->>'customer_name',coalesce(p_receipt->>'phone',''),p_receipt->>'item_name',coalesce((p_receipt->>'quantity')::integer,1),v_total,v_amount,coalesce(p_receipt->>'payment_method',''),coalesce(p_receipt->>'notes',''),false,v_book.id,v_book.ledger_number,now())
  returning * into v_receipt;
  select coalesce(min(candidate),v_book.last_receipt_number+1) into v_next
  from generate_series(v_book.first_receipt_number,v_book.last_receipt_number) candidate
  where not exists(select 1 from public.receipts where owner_id=v_owner and ledger_book_id=v_book.id and receipt_number=candidate::text);
  update public.ledger_books set receipts_count=receipts_count+1,next_receipt_number=v_next,status=case when receipts_count+1>=capacity then 'closed' else 'open' end,closed_at=case when receipts_count+1>=capacity then now() else null end where id=v_book.id returning * into v_book;
  if v_book.status='closed' then
    insert into public.ledger_books(owner_id,ledger_number,first_receipt_number,last_receipt_number,next_receipt_number,capacity,status)
    values(v_owner,v_book.ledger_number+1,v_book.last_receipt_number+1,v_book.last_receipt_number+50,v_book.last_receipt_number+1,50,'open');
  end if;
  return jsonb_build_object('receipt',to_jsonb(v_receipt),'book',to_jsonb(v_book));
end
$$;

revoke all on function public.create_receipt_with_sequence(jsonb,bigint,integer,bigint,integer) from public, anon;
grant execute on function public.create_receipt_with_sequence(jsonb,bigint,integer,bigint,integer) to authenticated;
