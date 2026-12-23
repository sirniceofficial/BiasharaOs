-- BiasharaOS initial multi-tenant commerce schema
-- Apply ONLY to a dedicated BiasharaOS Supabase project after project ownership is confirmed.
begin;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists public.businesses (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 2 and 120),
  phone text,
  email text,
  currency_code text not null default 'KES' check (currency_code = 'KES'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.business_members (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('owner','manager','cashier','stock_clerk','accountant')),
  status text not null default 'active' check (status in ('invited','active','suspended')),
  created_at timestamptz not null default now(),
  unique (business_id, user_id),
  unique (id, business_id)
);

create or replace function private.is_business_member(target_business uuid)
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = target_business
      and m.user_id = (select auth.uid())
      and m.status = 'active'
  );
$$;

create or replace function private.has_business_role(target_business uuid, allowed_roles text[])
returns boolean
language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = target_business
      and m.user_id = (select auth.uid())
      and m.status = 'active'
      and m.role = any(allowed_roles)
  );
$$;

revoke all on function private.is_business_member(uuid) from public, anon;
revoke all on function private.has_business_role(uuid,text[]) from public, anon;
grant usage on schema private to authenticated;
grant execute on function private.is_business_member(uuid) to authenticated;
grant execute on function private.has_business_role(uuid,text[]) to authenticated;

create or replace function public.create_business_with_owner(
  business_name text,
  business_phone text default null,
  business_email text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare new_business_id uuid;
begin
  if (select auth.uid()) is null then
    raise exception 'Authentication required';
  end if;
  if length(trim(coalesce(business_name,''))) < 2 then
    raise exception 'Business name is required';
  end if;
  insert into public.businesses(name, phone, email)
  values (trim(business_name), nullif(trim(business_phone),''), nullif(trim(business_email),''))
  returning id into new_business_id;
  insert into public.business_members(business_id,user_id,role,status)
  values (new_business_id,(select auth.uid()),'owner','active');
  return new_business_id;
end;
$$;
revoke all on function public.create_business_with_owner(text,text,text) from public, anon;
grant execute on function public.create_business_with_owner(text,text,text) to authenticated;

create table if not exists public.suppliers (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  name text not null,
  phone text,
  email text,
  tax_pin text,
  notes text,
  created_at timestamptz not null default now(),
  unique (business_id,id)
);

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  name text not null,
  sku text,
  unit text not null default 'piece',
  cost_price numeric(14,2) not null default 0 check (cost_price >= 0),
  selling_price numeric(14,2) not null default 0 check (selling_price >= 0),
  stock_qty numeric(14,3) not null default 0 check (stock_qty >= 0),
  reorder_level numeric(14,3) not null default 0 check (reorder_level >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (business_id,id),
  unique (business_id,sku)
);

-- Sales retain price/cost snapshots and client transaction IDs for offline-safe deduplication.
create table if not exists public.sales (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  client_transaction_id uuid not null,
  receipt_number text not null,
  status text not null default 'completed' check (status in ('completed','void')),
  cashier_user_id uuid not null default auth.uid() references auth.users(id),
  sold_at timestamptz not null default now(),
  subtotal numeric(14,2) not null check (subtotal >= 0),
  discount numeric(14,2) not null default 0 check (discount >= 0),
  total numeric(14,2) not null check (total >= 0),
  unique (business_id,id),
  unique (business_id,client_transaction_id),
  unique (business_id,receipt_number)
);

create table if not exists public.sale_items (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null,
  sale_id uuid not null,
  product_id uuid not null,
  product_name_snapshot text not null,
  quantity numeric(14,3) not null check (quantity > 0),
  unit_cost_snapshot numeric(14,2) not null check (unit_cost_snapshot >= 0),
  unit_price_snapshot numeric(14,2) not null check (unit_price_snapshot >= 0),
  line_total numeric(14,2) not null check (line_total >= 0),
  foreign key (business_id,sale_id) references public.sales(business_id,id) on delete cascade,
  foreign key (business_id,product_id) references public.products(business_id,id)
);

create or replace function private.apply_sale_stock()
returns trigger language plpgsql security definer set search_path = ''
as $
begin
  update public.products
  set stock_qty = stock_qty - new.quantity, updated_at = now()
  where id = new.product_id and business_id = new.business_id
    and stock_qty >= new.quantity;
  if not found then raise exception 'Insufficient stock or product not found'; end if;
  return new;
end;
$;
revoke all on function private.apply_sale_stock() from public, anon, authenticated;
drop trigger if exists sale_item_stock_deduction on public.sale_items;
create trigger sale_item_stock_deduction after insert on public.sale_items
for each row execute function private.apply_sale_stock();

create table if not exists public.sale_payments (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null,
  sale_id uuid not null,
  method text not null check (method in ('cash','mpesa','card','bank','credit')),
  amount numeric(14,2) not null check (amount > 0),
  mpesa_receipt text,
  paid_at timestamptz not null default now(),
  foreign key (business_id,sale_id) references public.sales(business_id,id) on delete cascade
);

create table if not exists public.purchase_orders (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  supplier_id uuid,
  order_number text not null,
  status text not null default 'draft' check (status in ('draft','ordered','part_received','received','cancelled')),
  notes text,
  created_by uuid not null default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  unique (business_id,id),
  unique (business_id,order_number),
  foreign key (business_id,supplier_id) references public.suppliers(business_id,id)
);

create table if not exists public.purchase_order_items (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null,
  purchase_order_id uuid not null,
  product_id uuid not null,
  ordered_qty numeric(14,3) not null check (ordered_qty > 0),
  received_qty numeric(14,3) not null default 0 check (received_qty >= 0),
  unit_cost numeric(14,2) not null check (unit_cost >= 0),
  foreign key (business_id,purchase_order_id) references public.purchase_orders(business_id,id) on delete cascade,
  foreign key (business_id,product_id) references public.products(business_id,id)
);

create table if not exists public.goods_receipts (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  purchase_order_id uuid,
  supplier_id uuid,
  delivery_note text,
  received_by uuid not null default auth.uid() references auth.users(id),
  received_at timestamptz not null default now(),
  notes text,
  unique (business_id,id),
  foreign key (business_id,purchase_order_id) references public.purchase_orders(business_id,id),
  foreign key (business_id,supplier_id) references public.suppliers(business_id,id)
);

create table if not exists public.goods_receipt_items (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null,
  goods_receipt_id uuid not null,
  product_id uuid not null,
  quantity_received numeric(14,3) not null check (quantity_received > 0),
  unit_cost numeric(14,2) not null check (unit_cost >= 0),
  foreign key (business_id,goods_receipt_id) references public.goods_receipts(business_id,id) on delete cascade,
  foreign key (business_id,product_id) references public.products(business_id,id)
);

create or replace function private.apply_goods_receipt_stock()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  update public.products
  set stock_qty = stock_qty + new.quantity_received,
      cost_price = new.unit_cost,
      updated_at = now()
  where id = new.product_id and business_id = new.business_id;
  if not found then raise exception 'Product not found in this business'; end if;
  return new;
end;
$$;
revoke all on function private.apply_goods_receipt_stock() from public, anon, authenticated;
drop trigger if exists goods_receipt_stock_update on public.goods_receipt_items;
create trigger goods_receipt_stock_update after insert on public.goods_receipt_items
for each row execute function private.apply_goods_receipt_stock();

create table if not exists public.customers (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  name text not null,
  phone text,
  credit_limit numeric(14,2) not null default 0 check (credit_limit >= 0),
  created_at timestamptz not null default now(),
  unique (business_id,id)
);

create table if not exists public.customer_credit (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null,
  customer_id uuid not null,
  reference text,
  original_amount numeric(14,2) not null check (original_amount > 0),
  due_date date,
  status text not null default 'open' check (status in ('open','part_paid','paid','void')),
  created_by uuid not null default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  unique (business_id,id),
  foreign key (business_id,customer_id) references public.customers(business_id,id)
);

create table if not exists public.credit_repayments (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null,
  credit_id uuid not null,
  amount numeric(14,2) not null check (amount > 0),
  payment_method text not null check (payment_method in ('cash','mpesa','card','bank')),
  mpesa_receipt text,
  received_by uuid not null default auth.uid() references auth.users(id),
  received_at timestamptz not null default now(),
  foreign key (business_id,credit_id) references public.customer_credit(business_id,id)
);

create table if not exists public.daily_closings (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  business_date date not null,
  cash_expected numeric(14,2) not null default 0,
  cash_counted numeric(14,2) not null default 0,
  mpesa_expected numeric(14,2) not null default 0,
  mpesa_confirmed numeric(14,2) not null default 0,
  bank_expected numeric(14,2) not null default 0,
  bank_confirmed numeric(14,2) not null default 0,
  notes text,
  closed_by uuid not null default auth.uid() references auth.users(id),
  closed_at timestamptz not null default now(),
  unique (business_id,business_date)
);

create table if not exists public.staff_audit_events (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  actor_user_id uuid not null default auth.uid() references auth.users(id),
  event_type text not null,
  entity_type text not null,
  entity_id uuid,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

-- Tenant isolation: every exposed business table is protected by RLS.
do $$
declare t text;
begin
  foreach t in array array[
    'businesses','business_members','suppliers','products','purchase_orders',
    'purchase_order_items','goods_receipts','goods_receipt_items','customers',
    'customer_credit','credit_repayments','sales','sale_items','sale_payments','daily_closings','staff_audit_events'
  ] loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;

create policy business_read on public.businesses for select to authenticated
using (private.is_business_member(id));
create policy business_update on public.businesses for update to authenticated
using (private.has_business_role(id,array['owner','manager']))
with check (private.has_business_role(id,array['owner','manager']));

create policy member_read on public.business_members for select to authenticated
using (private.is_business_member(business_id));
create policy member_owner_manage on public.business_members for all to authenticated
using (private.has_business_role(business_id,array['owner']))
with check (private.has_business_role(business_id,array['owner']));

-- Read access is tenant-scoped; writes are additionally role-scoped.
create policy suppliers_read on public.suppliers for select to authenticated
using (private.is_business_member(business_id));
create policy suppliers_write on public.suppliers for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','stock_clerk']))
with check (private.has_business_role(business_id,array['owner','manager','stock_clerk']));

create policy products_read on public.products for select to authenticated
using (private.is_business_member(business_id));
create policy products_write on public.products for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','stock_clerk']))
with check (private.has_business_role(business_id,array['owner','manager','stock_clerk']));

create policy purchase_orders_read on public.purchase_orders for select to authenticated
using (private.is_business_member(business_id));
create policy purchase_orders_write on public.purchase_orders for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','stock_clerk']))
with check (private.has_business_role(business_id,array['owner','manager','stock_clerk']));

create policy purchase_order_items_read on public.purchase_order_items for select to authenticated
using (private.is_business_member(business_id));
create policy purchase_order_items_write on public.purchase_order_items for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','stock_clerk']))
with check (private.has_business_role(business_id,array['owner','manager','stock_clerk']));

create policy goods_receipts_read on public.goods_receipts for select to authenticated
using (private.is_business_member(business_id));
create policy goods_receipts_write on public.goods_receipts for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','stock_clerk']))
with check (private.has_business_role(business_id,array['owner','manager','stock_clerk']));

create policy goods_receipt_items_read on public.goods_receipt_items for select to authenticated
using (private.is_business_member(business_id));
create policy goods_receipt_items_write on public.goods_receipt_items for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','stock_clerk']))
with check (private.has_business_role(business_id,array['owner','manager','stock_clerk']));

create policy customers_read on public.customers for select to authenticated
using (private.is_business_member(business_id));
create policy customers_write on public.customers for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','cashier','accountant']))
with check (private.has_business_role(business_id,array['owner','manager','cashier','accountant']));

create policy customer_credit_read on public.customer_credit for select to authenticated
using (private.is_business_member(business_id));
create policy customer_credit_write on public.customer_credit for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','cashier','accountant']))
with check (private.has_business_role(business_id,array['owner','manager','cashier','accountant']));

create policy credit_repayments_read on public.credit_repayments for select to authenticated
using (private.is_business_member(business_id));
create policy credit_repayments_write on public.credit_repayments for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','cashier','accountant']))
with check (private.has_business_role(business_id,array['owner','manager','cashier','accountant']));

create policy sales_read on public.sales for select to authenticated
using (private.is_business_member(business_id));
create policy sales_write on public.sales for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','cashier']))
with check (private.has_business_role(business_id,array['owner','manager','cashier']));
create policy sale_items_read on public.sale_items for select to authenticated
using (private.is_business_member(business_id));
create policy sale_items_write on public.sale_items for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','cashier']))
with check (private.has_business_role(business_id,array['owner','manager','cashier']));
create policy sale_payments_read on public.sale_payments for select to authenticated
using (private.is_business_member(business_id));
create policy sale_payments_write on public.sale_payments for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','cashier']))
with check (private.has_business_role(business_id,array['owner','manager','cashier']));

create policy daily_closings_read on public.daily_closings for select to authenticated
using (private.has_business_role(business_id,array['owner','manager','accountant']));
create policy daily_closings_write on public.daily_closings for all to authenticated
using (private.has_business_role(business_id,array['owner','manager','accountant']))
with check (private.has_business_role(business_id,array['owner','manager','accountant']));

create policy staff_audit_read on public.staff_audit_events for select to authenticated
using (private.has_business_role(business_id,array['owner','manager']));
create policy staff_audit_insert on public.staff_audit_events for insert to authenticated
with check (private.is_business_member(business_id));

grant select, update on public.businesses to authenticated;
grant select, insert, update, delete on public.business_members to authenticated;
grant select, insert, update, delete on public.suppliers, public.products,
  public.purchase_orders, public.purchase_order_items, public.goods_receipts,
  public.goods_receipt_items, public.customers, public.customer_credit,
  public.credit_repayments, public.sales, public.sale_items, public.sale_payments,
  public.daily_closings, public.staff_audit_events
to authenticated;

commit;
