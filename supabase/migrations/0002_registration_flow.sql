-- =====================================================================
-- Smart Cable TV & Broadband Platform — Migration 0002 (registration flow)
-- Depends on 0001. Keeps one rule everywhere:
--   A customer is a SUBSCRIBER only after installation is completed
--   (registration_status = ACTIVE). Creating an account never counts.
-- Target: Supabase (PostgreSQL 15+).
-- =====================================================================

create type request_type as enum ('HOLD','REMOVE_SERVICE','NEW_INSTALLATION','CANCEL_INSTALLATION');
create type request_status as enum ('PENDING','CONFIRMED','REJECTED');

-- ---------- NOTIFICATION HELPERS (internal, never granted to API roles) ----------
create or replace function notify_admins(p_kind text, p_dedupe text, p_msg text)
returns void language sql security definer set search_path = public as $$
  insert into notifications(user_id,title,body,kind,dedupe_key)
  select p.id, initcap(replace(p_kind,'_',' ')), p_msg, p_kind, p_dedupe
  from profiles p where p.role = 'ADMIN' and p.is_active
  on conflict do nothing $$;

create or replace function notify_area_staff(p_area text, p_kind text, p_dedupe text, p_msg text)
returns void language sql security definer set search_path = public as $$
  insert into notifications(user_id,title,body,kind,dedupe_key)
  select s.id, initcap(replace(p_kind,'_',' ')), p_msg, p_kind, p_dedupe
  from staff s join profiles p on p.id = s.id
  where p.is_active and lower(s.collection_area) = lower(p_area)
  on conflict do nothing $$;

create or replace function notify_user(p_user uuid, p_kind text, p_dedupe text, p_msg text)
returns void language sql security definer set search_path = public as $$
  insert into notifications(user_id,title,body,kind,dedupe_key)
  values (p_user, initcap(replace(p_kind,'_',' ')), p_msg, p_kind, p_dedupe)
  on conflict do nothing $$;

revoke all on function notify_admins(text,text,text), notify_area_staff(text,text,text,text),
  notify_user(uuid,text,text,text) from public, anon, authenticated;

-- ---------- 1. ACCOUNT CREATED: plain notification, no subscriber count change ----------
create or replace function on_registration_created() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  select full_name into v_name from profiles where id = new.id;
  perform notify_admins('new_registration', 'reg-new-' || new.id,
    format('New registration: %s (%s), %s. Waiting for approval.', coalesce(v_name,''), new.customer_code, new.area_village));
  perform notify_area_staff(new.area_village, 'new_registration', 'reg-new-' || new.id,
    format('New registration in your area: %s (%s). Waiting for admin approval.', coalesce(v_name,''), new.customer_code));
  return new;
end $$;

create trigger trg_customer_registered after insert on customers
  for each row execute function on_registration_created();

-- ---------- 2. ADMIN APPROVES OR REJECTS ----------
create or replace function decide_registration(p_customer uuid, p_approve boolean, p_note text default null)
returns registration_status language plpgsql security definer set search_path = public as $$
declare v_cust customers; v_new registration_status; v_name text; v_msg text;
begin
  if not is_admin() then raise exception 'Only the admin can approve or reject a registration'; end if;
  select * into v_cust from customers where id = p_customer for update;
  if not found then raise exception 'No such customer'; end if;
  if v_cust.registration_status <> 'PENDING_APPROVAL' then
    raise exception 'Registration already decided (%)', v_cust.registration_status;
  end if;
  v_new := (case when p_approve then 'APPROVED' else 'REJECTED' end)::registration_status;
  update customers set registration_status = v_new where id = p_customer;
  select full_name into v_name from profiles where id = p_customer;
  v_msg := case when p_approve
    then 'Your registration was approved. Next: pay the bill, then installation is scheduled.'
    else 'Your registration was not approved.' || coalesce(' Reason: ' || p_note, '') end;
  perform notify_user(p_customer, 'registration_decided', 'reg-dec-' || p_customer, v_msg);
  perform notify_area_staff(v_cust.area_village, 'registration_decided', 'reg-dec-' || p_customer,
    format('Registration %s (%s) was %s by the admin.', coalesce(v_name,''), v_cust.customer_code,
           case when p_approve then 'approved' else 'not approved' end));
  insert into audit_logs(actor_id, action, entity, entity_id, details)
    values (auth.uid(), 'REGISTRATION_DECIDED', 'customers', p_customer::text,
            jsonb_build_object('approved', p_approve, 'note', p_note));
  return v_new;
end $$;

-- Staff queue for their own area only (limited columns; no contact details or payments).
create or replace function staff_area_registrations()
returns table(customer_id uuid, customer_code text, full_name text, area_village text,
              requested_service service_type, registration_status registration_status, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.customer_code, p.full_name, c.area_village, c.requested_service,
         c.registration_status, c.created_at
  from customers c
  join profiles p on p.id = c.id
  join staff s on s.id = auth.uid()
  where is_staff()
    and lower(s.collection_area) = lower(c.area_village)
    and c.registration_status in ('PENDING_APPROVAL','APPROVED','REJECTED')
  order by c.created_at $$;

-- ---------- 3. INSTALLATION PROGRESS -> REGISTRATION STATUS (subscriber only at completion) ----------
create or replace function on_installation_changed() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_changed boolean;
begin
  v_changed := tg_op = 'INSERT';
  if not v_changed then v_changed := new.status is distinct from old.status; end if;
  if not v_changed then return new; end if;

  if new.status = 'SCHEDULED' then
    update customers set registration_status = 'INSTALLATION_SCHEDULED'
     where id = new.customer_id and registration_status = 'APPROVED';
  elsif new.status = 'IN_PROGRESS' then
    update customers set registration_status = 'INSTALLATION_IN_PROGRESS'
     where id = new.customer_id and registration_status in ('APPROVED','INSTALLATION_SCHEDULED');
  elsif new.status = 'COMPLETED' then
    update customers set registration_status = 'ACTIVE'
     where id = new.customer_id
       and registration_status in ('APPROVED','INSTALLATION_SCHEDULED','INSTALLATION_IN_PROGRESS','INSTALLATION_COMPLETED');
    perform notify_user(new.customer_id, 'installation_completed', 'inst-done-' || new.id,
      'Installation completed. Your service is now active.');
    perform notify_admins('installation_completed', 'inst-done-' || new.id,
      format('Installation completed for customer %s.', new.customer_id));
  end if;
  return new;
end $$;

create trigger trg_installation_changed after insert or update of status on installation_requests
  for each row execute function on_installation_changed();

-- Subscribers = installation done. Security-invoker view, so RLS of the caller still applies.
create view subscribers with (security_invoker = true) as
  select * from customers where registration_status in ('INSTALLATION_COMPLETED','ACTIVE');

-- ---------- 4. CUSTOMER REQUESTS (hold, remove, new installation, cancel installation) ----------
create table customer_requests (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references customers(id),
  request_type request_type not null,
  service service_type not null,
  months int check (months between 1 and 12),
  reason text,
  status request_status not null default 'PENDING',
  decided_by uuid references profiles(id),
  decided_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on customer_requests(customer_id, status);
create trigger trg_req_upd before update on customer_requests for each row execute function set_updated_at();

create or replace function on_customer_request_created() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_name text; v_desc text;
begin
  select p.full_name into v_name from profiles p where p.id = new.customer_id;
  v_desc := replace(new.request_type::text,'_',' ') || ' · ' || replace(new.service::text,'_',' ');
  perform notify_admins('customer_request', 'req-new-' || new.id,
    format('New request from %s: %s. Please confirm.', coalesce(v_name,''), v_desc));
  perform notify_user(new.customer_id, 'customer_request', 'req-sent-' || new.id,
    'Request sent to the admin: ' || v_desc);
  insert into notifications(user_id,title,body,kind,dedupe_key)
    select sa.staff_id, 'Customer Request',
           format('Request from assigned customer %s: %s – not confirmed.', coalesce(v_name,''), v_desc),
           'customer_request', 'req-new-' || new.id
    from staff_assignments sa where sa.customer_id = new.customer_id and sa.is_active
    on conflict do nothing;
  return new;
end $$;

create trigger trg_customer_request_created after insert on customer_requests
  for each row execute function on_customer_request_created();

create or replace function on_customer_request_decided() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_desc text; v_word text;
begin
  if new.status is not distinct from old.status or new.status = 'PENDING' then return new; end if;
  v_desc := replace(new.request_type::text,'_',' ') || ' · ' || replace(new.service::text,'_',' ');
  v_word := case when new.status = 'CONFIRMED' then 'confirmed' else 'rejected' end;
  perform notify_user(new.customer_id, 'customer_request', 'req-dec-' || new.id,
    format('Your request (%s) was %s by the admin.', v_desc, v_word));
  insert into notifications(user_id,title,body,kind,dedupe_key)
    select sa.staff_id, 'Customer Request',
           format('%s: %s for an assigned customer.', initcap(v_word), v_desc),
           'customer_request', 'req-dec-' || new.id
    from staff_assignments sa where sa.customer_id = new.customer_id and sa.is_active
    on conflict do nothing;
  return new;
end $$;

create trigger trg_customer_request_decided after update of status on customer_requests
  for each row execute function on_customer_request_decided();

-- ---------- PRIVILEGES & RLS ----------
alter table customer_requests enable row level security;
create policy cr_read on customer_requests for select
  using (customer_id = auth.uid() or is_admin() or (is_staff() and is_assigned_staff(customer_id)));
create policy cr_own_insert on customer_requests for insert
  with check (customer_id = auth.uid() and status = 'PENDING');
create policy cr_admin_write on customer_requests for update
  using (is_admin()) with check (is_admin());
revoke update on customer_requests from authenticated;
grant update (status, decided_by, decided_at) on customer_requests to authenticated;

revoke all on function decide_registration(uuid,boolean,text) from public, anon;
grant execute on function decide_registration(uuid,boolean,text) to authenticated;
revoke all on function staff_area_registrations() from public, anon;
grant execute on function staff_area_registrations() to authenticated;
