-- Supabase/PostgreSQL initial schema for SMSM Phone.
-- Applied to project xerzbwytlmarxueosaas on 2026-12-26.
create table public.branches (
 id text primary key, name text not null, code text not null unique,
 is_active integer not null default 1 check (is_active in (0,1)),
 created_at text not null default ((now() at time zone 'utc')::text)
);
create table public.users (
 id text primary key, username text not null unique, display_name text not null,
 password_hash text not null, role text not null check (role in ('owner','business_manager','branch_manager','employee')),
 branch_id text references public.branches(id), is_active integer not null default 1 check (is_active in (0,1)),
 created_at text not null default ((now() at time zone 'utc')::text),
 updated_at text not null default ((now() at time zone 'utc')::text),
 check ((role in ('branch_manager','employee') and branch_id is not null) or role in ('owner','business_manager'))
);
create table public.products (
 id text primary key, sku text unique, barcode text unique, name text not null, category text,
 default_price_minor bigint not null default 0 check (default_price_minor >= 0),
 is_active integer not null default 1 check (is_active in (0,1)),
 created_at text not null default ((now() at time zone 'utc')::text),
 updated_at text not null default ((now() at time zone 'utc')::text)
);
create table public.inventory (
 branch_id text not null references public.branches(id), product_id text not null references public.products(id),
 quantity_milli bigint not null default 0, updated_at text not null default ((now() at time zone 'utc')::text),
 primary key (branch_id, product_id)
);
create table public.stock_movements (
 id text primary key, branch_id text not null references public.branches(id), product_id text not null references public.products(id),
 movement_type text not null check (movement_type in ('opening','purchase','sale','return','adjustment','transfer_in','transfer_out')),
 quantity_milli bigint not null, unit_cost_minor bigint, reference_id text, note text,
 created_by text references public.users(id), created_at text not null default ((now() at time zone 'utc')::text)
);
create table public.sales (
 id text primary key, branch_id text not null references public.branches(id), invoice_number text not null,
 status text not null default 'completed' check (status in ('draft','completed','voided','refunded')),
 subtotal_minor bigint not null default 0, discount_minor bigint not null default 0,
 total_minor bigint not null default 0, paid_minor bigint not null default 0,
 payment_method text not null default 'cash' check (payment_method in ('cash','card','wallet','mixed','credit')),
 customer_name text, note text, created_by text references public.users(id),
 created_at text not null default ((now() at time zone 'utc')::text), unique(branch_id, invoice_number)
);
create table public.sale_items (
 id text primary key, sale_id text not null references public.sales(id), product_id text not null references public.products(id),
 product_name_snapshot text not null, quantity_milli bigint not null check (quantity_milli > 0),
 unit_price_minor bigint not null check (unit_price_minor >= 0), discount_minor bigint not null default 0,
 line_total_minor bigint not null
);
create table public.cash_movements (
 id text primary key, branch_id text not null references public.branches(id),
 movement_type text not null check (movement_type in ('sale_income','expense','deposit','withdrawal','opening_balance','refund')),
 amount_minor bigint not null check (amount_minor >= 0), description text, reference_id text,
 created_by text references public.users(id), created_at text not null default ((now() at time zone 'utc')::text)
);
create table public.audit_log (
 id text primary key, branch_id text references public.branches(id), actor_user_id text references public.users(id),
 action text not null, entity_type text not null, entity_id text not null, details_json text,
 created_at text not null default ((now() at time zone 'utc')::text)
);
create table public.sync_operations (
 operation_id text primary key, branch_id text not null references public.branches(id), actor_user_id text references public.users(id),
 operation_type text not null, payload_json text not null,
 status text not null default 'pending' check (status in ('pending','applied','rejected')),
 result_json text, created_at text not null default ((now() at time zone 'utc')::text), applied_at text
);
create index idx_sales_branch_created on public.sales(branch_id, created_at);
create index idx_stock_branch_product on public.stock_movements(branch_id, product_id, created_at);
create index idx_cash_branch_created on public.cash_movements(branch_id, created_at);
create index idx_audit_branch_created on public.audit_log(branch_id, created_at);
create index idx_sync_branch_status on public.sync_operations(branch_id, status);
alter table public.branches enable row level security;
alter table public.users enable row level security;
alter table public.products enable row level security;
alter table public.inventory enable row level security;
alter table public.stock_movements enable row level security;
alter table public.sales enable row level security;
alter table public.sale_items enable row level security;
alter table public.cash_movements enable row level security;
alter table public.audit_log enable row level security;
alter table public.sync_operations enable row level security;
