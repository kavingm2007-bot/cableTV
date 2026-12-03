-- =====================================================================
-- Smart Cable TV & Broadband Platform — Migration 0001 (core schema)
-- Target: Supabase (PostgreSQL 15+). NOT yet executed against a live DB.
-- =====================================================================
create extension if not exists pgcrypto;

-- ---------- ENUMS ----------
create type app_role as enum ('ADMIN','STAFF','CUSTOMER');
create type registration_status as enum (
  'PENDING_APPROVAL','APPROVED','REJECTED','INSTALLATION_SCHEDULED',
  'INSTALLATION_IN_PROGRESS','INSTALLATION_COMPLETED','ACTIVE');
create type billing_cycle as enum ('MONTHLY','WEEKLY');
create type service_type as enum ('CABLE','WIFI','BOTH');
create type sub_status as enum ('INACTIVE','ACTIVE','SUSPENDED','CANCELLED');
create type invoice_status as enum ('OPEN','PARTIALLY_PAID','PAID','CARRIED_FORWARD','VOID');
create type payment_status as enum ('SUCCESS','FAILED');
create type payment_method as enum ('UPI','DEBIT_CARD','CREDIT_CARD','NET_BANKING','OTHER','CASH');
create type adjustment_type as enum ('REFUND','CORRECTION_CREDIT','CORRECTION_DEBIT');
create type install_status as enum ('SCHEDULED','IN_PROGRESS','COMPLETED','CANCELLED');

-- ---------- HELPERS ----------
create or replace function set_updated_at() returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end $$;

-- ---------- PROFILES / ROLES ----------
create table profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role app_role not null default 'CUSTOMER',
  full_name text not null default '',
  mobile text,
  email text,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_profiles_upd before update on profiles for each row execute function set_updated_at();

-- Every self-signup is a CUSTOMER. Metadata sent by the client is NEVER trusted for role.
-- Signup only creates the profile. Admin and area staff are notified when the registration is
-- submitted (migration 0002). A customer counts as a subscriber only after installation is done.
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles(id, role, full_name, mobile, email)
  values (new.id, 'CUSTOMER',
          coalesce(new.raw_user_meta_data->>'full_name',''),
          new.raw_user_meta_data->>'mobile', new.email);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function handle_new_user();

create or replace function current_app_role() returns app_role
language sql stable security definer set search_path = public as $$
  select role from profiles where id = auth.uid() and is_active $$;
create or replace function is_admin() returns boolean
language sql stable as $$ select coalesce(current_app_role() = 'ADMIN', false) $$;
create or replace function is_staff() returns boolean
language sql stable as $$ select coalesce(current_app_role() = 'STAFF', false) $$;

-- ---------- CUSTOMERS / STAFF ----------
create sequence customer_code_seq start 1001;
create table customers (
  id uuid primary key references profiles(id) on delete restrict,
  customer_code text unique not null default ('CUST-' || nextval('customer_code_seq')),
  house_number text not null,
  street_name text not null,
  area_village text not null,
  city text not null,
  district text not null,
  pin_code text not null check (pin_code ~ '^[1-9][0-9]{5}$'),
  installation_address text not null,
  landmark text,
  requested_service service_type not null,
  preferred_contact text not null check (preferred_contact in ('PHONE','WHATSAPP','SMS','EMAIL')),
  upi_id text,                                   -- optional
  registration_status registration_status not null default 'PENDING_APPROVAL',
  billing_cycle billing_cycle not null default 'MONTHLY',
  operator_id uuid,                              -- reserved for multi-operator expansion
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on customers(registration_status);
create index on customers(pin_code);
create trigger trg_customers_upd before update on customers for each row execute function set_updated_at();

create table staff (
  id uuid primary key references profiles(id) on delete restrict,
  employee_code text unique,
  can_collect_cash boolean not null default false,
  collection_area text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_staff_upd before update on staff for each row execute function set_updated_at();

create table staff_assignments (
  id uuid primary key default gen_random_uuid(),
  staff_id uuid not null references staff(id),
  customer_id uuid not null references customers(id),
  assigned_by uuid references profiles(id),
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create unique index uq_active_assignment on staff_assignments(customer_id) where is_active;
create index on staff_assignments(staff_id) where is_active;

create or replace function is_assigned_staff(cust uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from staff_assignments
                 where customer_id = cust and staff_id = auth.uid() and is_active) $$;

-- ---------- CHANNELS / PACKAGES ----------
create table channel_categories (
  id serial primary key,
  name text unique not null
);
insert into channel_categories(name) values
 ('Tamil'),('English'),('Hindi'),('Sports'),('News'),('Movies'),
 ('Entertainment'),('Kids'),('Music'),('Others');

create table channels (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  category_id int not null references channel_categories(id),
  price numeric(8,2) not null default 0 check (price >= 0),  -- per-month a-la-carte price
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (name)
);
create index on channels(category_id) where is_active;
create index on channels using gin (to_tsvector('simple', name));
create trigger trg_channels_upd before update on channels for each row execute function set_updated_at();

-- Admin-configured regulatory limits. Nothing is assumed: NULL = not configured.
create table tariff_rules (
  id int primary key default 1 check (id = 1),
  max_channel_price numeric(8,2),       -- a-la-carte cap, set per current TRAI order
  max_base_package_price numeric(8,2),  -- network capacity fee cap incl./excl. tax per policy
  notes text,
  updated_at timestamptz not null default now()
);
insert into tariff_rules(id) values (1);

create table packages (
  id uuid primary key default gen_random_uuid(),
  name text unique not null,
  price numeric(8,2) not null check (price >= 0),
  is_base boolean not null default false,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_packages_upd before update on packages for each row execute function set_updated_at();

create table package_channels (
  package_id uuid not null references packages(id) on delete cascade,
  channel_id uuid not null references channels(id),
  primary key (package_id, channel_id)
);

create or replace function enforce_tariff_rules() returns trigger language plpgsql as $$
declare r tariff_rules;
begin
  select * into r from tariff_rules where id = 1;
  if tg_table_name = 'channels' and r.max_channel_price is not null and new.price > r.max_channel_price then
    raise exception 'Channel price % exceeds configured regulatory cap %', new.price, r.max_channel_price;
  end if;
  if tg_table_name = 'packages' and r.max_base_package_price is not null
     and new.is_base and new.price > r.max_base_package_price then
    raise exception 'Base package price % exceeds configured regulatory cap %', new.price, r.max_base_package_price;
  end if;
  return new;
end $$;
create trigger trg_channels_tariff before insert or update on channels for each row execute function enforce_tariff_rules();
create trigger trg_packages_tariff before insert or update on packages for each row execute function enforce_tariff_rules();

-- ---------- SUBSCRIPTIONS ----------
create table subscriptions (            -- Cable TV, one per customer
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null unique references customers(id),
  package_id uuid not null references packages(id),
  status sub_status not null default 'INACTIVE',
  activated_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_subs_upd before update on subscriptions for each row execute function set_updated_at();

create table selected_channels (        -- per-customer extras, isolated by subscription
  subscription_id uuid not null references subscriptions(id) on delete cascade,
  channel_id uuid not null references channels(id),
  price_at_selection numeric(8,2) not null,
  created_at timestamptz not null default now(),
  primary key (subscription_id, channel_id)          -- blocks duplicates
);

create or replace function guard_selected_channel() returns trigger
language plpgsql as $$
declare pkg uuid; p numeric; act boolean;
begin
  select s.package_id into pkg from subscriptions s where s.id = new.subscription_id;
  if exists (select 1 from package_channels where package_id = pkg and channel_id = new.channel_id) then
    raise exception 'Channel already included in base package; not chargeable twice';
  end if;
  select price, is_active into p, act from channels where id = new.channel_id;
  if not act then raise exception 'Channel is not available'; end if;
  new.price_at_selection := p;          -- server decides the price, never the client
  return new;
end $$;
create trigger trg_guard_selected before insert on selected_channels
  for each row execute function guard_selected_channel();

create or replace function cable_monthly_price(sub uuid) returns numeric
language sql stable as $$
  select p.price + coalesce((select sum(sc.price_at_selection)
                             from selected_channels sc where sc.subscription_id = s.id), 0)
  from subscriptions s join packages p on p.id = s.package_id where s.id = sub $$;

create table wifi_plans (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  speed_mbps int not null check (speed_mbps > 0),
  price numeric(8,2) not null check (price >= 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_wifi_plans_upd before update on wifi_plans for each row execute function set_updated_at();

create table wifi_subscriptions (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null unique references customers(id),
  plan_id uuid not null references wifi_plans(id),
  status sub_status not null default 'INACTIVE',
  expires_on date,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_wifi_subs_upd before update on wifi_subscriptions for each row execute function set_updated_at();

create table installation_requests (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references customers(id),
  staff_id uuid references staff(id),
  status install_status not null default 'SCHEDULED',
  scheduled_for timestamptz,
  notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_install_upd before update on installation_requests for each row execute function set_updated_at();

-- ---------- BILLING LEDGER ----------
create sequence invoice_no_seq start 100001;
create table invoices (
  id uuid primary key default gen_random_uuid(),
  invoice_number text unique not null default ('INV-' || nextval('invoice_no_seq')),
  customer_id uuid not null references customers(id),
  period_start date not null,
  period_end date not null,
  due_date date not null,
  previous_balance numeric(10,2) not null default 0,   -- carried forward
  current_charges numeric(10,2) not null default 0,
  total_due numeric(10,2) generated always as (previous_balance + current_charges) stored,
  status invoice_status not null default 'OPEN',
  created_at timestamptz not null default now(),
  unique (customer_id, period_start)                    -- never bill a period twice
);
create index on invoices(customer_id, period_start desc);
create index on invoices(status, due_date);

create table invoice_items (
  id uuid primary key default gen_random_uuid(),
  invoice_id uuid not null references invoices(id) on delete cascade,
  description text not null,
  item_type text not null check (item_type in ('CABLE_BASE','CABLE_EXTRA','WIFI','LATE_FEE')),
  amount numeric(10,2) not null
);

-- Payments: insert-only ledger.
create sequence receipt_no_seq start 500001;
create table payments (
  id uuid primary key default gen_random_uuid(),
  transaction_id text unique not null,
  customer_id uuid not null references customers(id),
  invoice_id uuid not null references invoices(id),
  amount numeric(10,2) not null check (amount > 0),
  method payment_method not null,
  status payment_status not null,
  gateway_reference text unique,                       -- duplicate-webhook guard
  receipt_number text unique,
  collected_by uuid references staff(id),              -- for cash
  paid_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create index on payments(customer_id, paid_at desc);
create index on payments(invoice_id);

create table payment_events (            -- raw gateway events; unique id = idempotency
  id uuid primary key default gen_random_uuid(),
  provider text not null,
  event_id text not null,
  event_type text not null,
  payload jsonb not null,
  received_at timestamptz not null default now(),
  unique (provider, event_id)
);

create table payment_adjustments (       -- refunds/corrections, never edit originals
  id uuid primary key default gen_random_uuid(),
  payment_id uuid not null references payments(id),
  customer_id uuid not null references customers(id),
  type adjustment_type not null,
  amount numeric(10,2) not null check (amount > 0),
  reason text not null,
  created_by uuid references profiles(id),
  created_at timestamptz not null default now()
);

-- Hard immutability: trigger blocks UPDATE/DELETE/TRUNCATE even for service_role/owner.
create or replace function block_mutation() returns trigger language plpgsql as $$
begin raise exception '% is append-only; % is not permitted', tg_table_name, tg_op; end $$;
create trigger trg_payments_immutable before update or delete on payments
  for each row execute function block_mutation();
create trigger trg_payments_no_truncate before truncate on payments
  for each statement execute function block_mutation();
create trigger trg_adjust_immutable before update or delete on payment_adjustments
  for each row execute function block_mutation();
create trigger trg_events_immutable before update or delete on payment_events
  for each row execute function block_mutation();

-- ---------- NOTIFICATIONS / AUDIT ----------
create table notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles(id),
  title text not null,
  body text not null,
  kind text not null,
  dedupe_key text not null,
  is_read boolean not null default false,
  created_at timestamptz not null default now(),
  unique (user_id, dedupe_key)                         -- no duplicate event notifications
);
create index on notifications(user_id, created_at desc);

create table audit_logs (
  id bigserial primary key,
  actor_id uuid,
  action text not null,
  entity text not null,
  entity_id text,
  details jsonb,
  created_at timestamptz not null default now()
);
create trigger trg_audit_immutable before update or delete on audit_logs
  for each row execute function block_mutation();

-- ---------- BALANCE & BILLING FUNCTIONS (service_role only) ----------
create or replace function customer_outstanding(cust uuid) returns numeric
language sql stable as $$
  select coalesce((select sum(current_charges) from invoices where customer_id = cust and status <> 'VOID'),0)
       - coalesce((select sum(amount) from payments where customer_id = cust and status = 'SUCCESS'),0)
       + coalesce((select sum(case when type in ('REFUND','CORRECTION_DEBIT') then amount else -amount end)
                   from payment_adjustments where customer_id = cust),0) $$;

create or replace function notify_three_way(cust uuid, kind text, dedupe text,
                                            cust_msg text, admin_msg text, staff_msg text)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into notifications(user_id,title,body,kind,dedupe_key)
    values (cust, initcap(replace(kind,'_',' ')), cust_msg, kind, dedupe) on conflict do nothing;
  insert into notifications(user_id,title,body,kind,dedupe_key)
    select p.id, initcap(replace(kind,'_',' ')), admin_msg, kind, dedupe
    from profiles p where p.role = 'ADMIN' and p.is_active on conflict do nothing;
  insert into notifications(user_id,title,body,kind,dedupe_key)
    select sa.staff_id, initcap(replace(kind,'_',' ')), staff_msg, kind, dedupe
    from staff_assignments sa where sa.customer_id = cust and sa.is_active on conflict do nothing;
end $$;

-- Generates one invoice for (customer, period). Idempotent.
create or replace function generate_invoice(p_customer uuid, p_start date, p_end date, p_due_days int default 10)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_prev numeric; v_cable numeric := 0; v_extra numeric := 0; v_base numeric := 0;
        v_wifi numeric := 0; v_inv uuid; v_sub uuid; v_name text; v_total numeric;
begin
  perform 1 from customers where id = p_customer for update;      -- serialize per customer
  if exists (select 1 from invoices where customer_id = p_customer and period_start = p_start) then
    return null;                                                   -- already billed
  end if;
  v_prev := greatest(customer_outstanding(p_customer), 0);

  select s.id into v_sub from subscriptions s where s.customer_id = p_customer and s.status = 'ACTIVE';
  if v_sub is not null then
    select p.price into v_base from subscriptions s join packages p on p.id = s.package_id where s.id = v_sub;
    select coalesce(sum(price_at_selection),0) into v_extra from selected_channels where subscription_id = v_sub;
  end if;
  select pl.price into v_wifi from wifi_subscriptions w join wifi_plans pl on pl.id = w.plan_id
   where w.customer_id = p_customer and w.status = 'ACTIVE';
  v_wifi := coalesce(v_wifi,0);
  v_cable := v_base + v_extra;
  if v_cable + v_wifi = 0 then return null; end if;

  insert into invoices(customer_id, period_start, period_end, due_date, previous_balance, current_charges)
  values (p_customer, p_start, p_end, p_start + p_due_days, v_prev, v_cable + v_wifi)
  returning id into v_inv;
  if v_base  > 0 then insert into invoice_items(invoice_id,description,item_type,amount) values (v_inv,'Cable TV base package','CABLE_BASE',v_base); end if;
  if v_extra > 0 then insert into invoice_items(invoice_id,description,item_type,amount) values (v_inv,'Extra channels','CABLE_EXTRA',v_extra); end if;
  if v_wifi  > 0 then insert into invoice_items(invoice_id,description,item_type,amount) values (v_inv,'Broadband plan','WIFI',v_wifi); end if;

  -- earlier unpaid invoices are marked CARRIED_FORWARD (history kept; balance lives in this invoice's previous_balance)
  update invoices set status = 'CARRIED_FORWARD'
   where customer_id = p_customer and id <> v_inv and status in ('OPEN','PARTIALLY_PAID');
  select p.full_name into v_name from profiles p where p.id = p_customer;
  v_total := v_prev + v_cable + v_wifi;
  perform notify_three_way(p_customer, 'invoice_generated', 'inv-' || v_inv,
    format('Your Cable TV / Broadband subscription payment is pending. Outstanding Balance: ₹%s. Please complete your payment.', v_total),
    format('Customer payment pending. Customer Name: %s. Customer ID: %s. Outstanding Balance: ₹%s.', v_name, p_customer, v_total),
    format('Payment pending for assigned customer %s. Outstanding Balance: ₹%s.', v_name, v_total));
  return v_inv;
end $$;

create or replace function generate_due_invoices(p_date date default current_date)
returns int language plpgsql security definer set search_path = public as $$
declare r record; s date; e date; n int := 0; v uuid;
begin
  for r in select c.id, c.billing_cycle from customers c where c.registration_status = 'ACTIVE' loop
    if r.billing_cycle = 'MONTHLY' then
      s := date_trunc('month', p_date)::date; e := (s + interval '1 month - 1 day')::date;
    else
      s := date_trunc('week', p_date)::date;  e := s + 6;
    end if;
    v := generate_invoice(r.id, s, e, case when r.billing_cycle = 'MONTHLY' then 10 else 3 end);
    if v is not null then n := n + 1; end if;
  end loop;
  return n;
end $$;

-- Verified gateway payment or authorised cash collection. Idempotent on gateway_reference.
create or replace function record_payment(
  p_customer uuid, p_invoice uuid, p_amount numeric, p_method payment_method,
  p_gateway_ref text, p_collected_by uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_out numeric; v_name text; v_tx text; v_inv_total numeric; v_paid numeric;
begin
  perform 1 from customers where id = p_customer for update;
  if p_gateway_ref is not null then
    select id into v_id from payments where gateway_reference = p_gateway_ref;
    if v_id is not null then return v_id; end if;                 -- duplicate webhook
  end if;
  if p_amount <= 0 then raise exception 'Invalid amount'; end if;
  if p_amount > customer_outstanding(p_customer) then raise exception 'Payment exceeds outstanding balance'; end if;
  if not exists (select 1 from invoices where id = p_invoice and customer_id = p_customer) then
    raise exception 'Invoice does not belong to customer'; end if;

  v_tx := 'TXN-' || to_char(now(),'YYYYMMDD') || '-' || substr(gen_random_uuid()::text,1,8);
  insert into payments(transaction_id,customer_id,invoice_id,amount,method,status,gateway_reference,receipt_number,collected_by)
  values (v_tx,p_customer,p_invoice,p_amount,p_method,'SUCCESS',p_gateway_ref,
          'RCT-' || nextval('receipt_no_seq'), p_collected_by)
  returning id into v_id;

  select total_due into v_inv_total from invoices where id = p_invoice;
  select coalesce(sum(amount),0) into v_paid from payments where invoice_id = p_invoice and status = 'SUCCESS';
  update invoices set status = (case when v_paid >= v_inv_total then 'PAID' else 'PARTIALLY_PAID' end)::invoice_status
   where id = p_invoice;

  v_out := customer_outstanding(p_customer);
  select full_name into v_name from profiles where id = p_customer;
  perform notify_three_way(p_customer, 'payment_success', 'pay-' || v_id,
    format('Payment Successful! Your payment of ₹%s has been received. Transaction ID: %s. Thank you.', p_amount, v_tx),
    format('Payment received from %s. Amount: ₹%s. Transaction ID: %s.', v_name, p_amount, v_tx),
    format('Payment received from assigned customer %s. Amount: ₹%s.', v_name, p_amount));
  return v_id;
end $$;

revoke all on function generate_invoice(uuid,date,date,int), generate_due_invoices(date),
  record_payment(uuid,uuid,numeric,payment_method,text,uuid), notify_three_way(uuid,text,text,text,text,text)
  from public, anon, authenticated;
grant execute on function generate_invoice(uuid,date,date,int), generate_due_invoices(date),
  record_payment(uuid,uuid,numeric,payment_method,text,uuid), notify_three_way(uuid,text,text,text,text,text)
  to service_role;

-- ---------- PRIVILEGES & RLS ----------
-- Role can never be changed via the API; only service_role (admin edge functions) may.
revoke update on profiles from authenticated;
grant update (full_name, mobile) on profiles to authenticated;

revoke insert, update, delete, truncate on payments, payment_events, payment_adjustments, audit_logs
  from anon, authenticated;
grant select on payments, payment_adjustments to authenticated;

alter table profiles enable row level security;
alter table customers enable row level security;
alter table staff enable row level security;
alter table staff_assignments enable row level security;
alter table channel_categories enable row level security;
alter table channels enable row level security;
alter table packages enable row level security;
alter table package_channels enable row level security;
alter table subscriptions enable row level security;
alter table selected_channels enable row level security;
alter table wifi_plans enable row level security;
alter table wifi_subscriptions enable row level security;
alter table installation_requests enable row level security;
alter table invoices enable row level security;
alter table invoice_items enable row level security;
alter table payments enable row level security;
alter table payment_events enable row level security;
alter table payment_adjustments enable row level security;
alter table notifications enable row level security;
alter table audit_logs enable row level security;
alter table tariff_rules enable row level security;

-- profiles
create policy p_self_read on profiles for select using (id = auth.uid() or is_admin());
create policy p_self_update on profiles for update using (id = auth.uid()) with check (id = auth.uid());
create policy p_staff_reads_assigned on profiles for select using (is_staff() and is_assigned_staff(id));

-- customers (customers may register their own row; status is forced to PENDING)
create policy c_read on customers for select using (id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(id)));
create policy c_insert on customers for insert with check (id = auth.uid() and registration_status = 'PENDING_APPROVAL');
create policy c_admin_write on customers for all using (is_admin()) with check (is_admin());

-- staff & assignments (admin-managed)
create policy s_read on staff for select using (is_admin() or id = auth.uid());
create policy s_admin on staff for all using (is_admin()) with check (is_admin());
create policy sa_read on staff_assignments for select using (is_admin() or staff_id = auth.uid() or customer_id = auth.uid());
create policy sa_admin on staff_assignments for all using (is_admin()) with check (is_admin());

-- catalogue: everyone signed in reads, admin writes
create policy cat_read on channel_categories for select using (auth.uid() is not null);
create policy ch_read on channels for select using (auth.uid() is not null);
create policy ch_admin on channels for all using (is_admin()) with check (is_admin());
create policy pk_read on packages for select using (auth.uid() is not null);
create policy pk_admin on packages for all using (is_admin()) with check (is_admin());
create policy pc_read on package_channels for select using (auth.uid() is not null);
create policy pc_admin on package_channels for all using (is_admin()) with check (is_admin());
create policy wp_read on wifi_plans for select using (auth.uid() is not null);
create policy wp_admin on wifi_plans for all using (is_admin()) with check (is_admin());
create policy tr_read on tariff_rules for select using (is_admin());
create policy tr_admin on tariff_rules for all using (is_admin()) with check (is_admin());

-- subscriptions
create policy sub_read on subscriptions for select using (customer_id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(customer_id)));
create policy sub_admin on subscriptions for all using (is_admin()) with check (is_admin());
create policy sc_read on selected_channels for select using (exists (select 1 from subscriptions s where s.id = subscription_id
  and (s.customer_id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(s.customer_id)))));
create policy sc_own_write on selected_channels for insert with check (exists (select 1 from subscriptions s
  where s.id = subscription_id and (s.customer_id = auth.uid() or is_admin())));
create policy sc_own_delete on selected_channels for delete using (exists (select 1 from subscriptions s
  where s.id = subscription_id and (s.customer_id = auth.uid() or is_admin())));
create policy ws_read on wifi_subscriptions for select using (customer_id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(customer_id)));
create policy ws_admin on wifi_subscriptions for all using (is_admin()) with check (is_admin());

-- installations: staff can read/update only their own jobs
create policy ir_read on installation_requests for select using (customer_id = auth.uid() or is_admin() or staff_id = auth.uid());
create policy ir_staff_update on installation_requests for update using (staff_id = auth.uid()) with check (staff_id = auth.uid());
create policy ir_admin on installation_requests for all using (is_admin()) with check (is_admin());

-- billing (read-only for everyone through the API)
create policy inv_read on invoices for select using (customer_id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(customer_id)));
create policy ii_read on invoice_items for select using (exists (select 1 from invoices i where i.id = invoice_id
  and (i.customer_id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(i.customer_id)))));
create policy pay_read on payments for select using (customer_id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(customer_id)));
create policy adj_read on payment_adjustments for select using (customer_id = auth.uid() or is_admin());
create policy pe_admin_read on payment_events for select using (is_admin());
create policy audit_read on audit_logs for select using (is_admin());

-- notifications: each user sees only their own and may mark read
create policy n_read on notifications for select using (user_id = auth.uid());
create policy n_update on notifications for update using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke update on notifications from authenticated;
grant update (is_read) on notifications to authenticated;

-- Guard: staff may only change installation status/notes, not reassign.
revoke update on installation_requests from authenticated;
grant update (status, notes) on installation_requests to authenticated;
