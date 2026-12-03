-- Registration flow test. Run after migrations 0001 and 0002, on a scratch database.
-- Everything runs inside one transaction and is rolled back at the end.
-- Checks act as the real API roles (authenticated) through RLS, not as the superuser.
\set ON_ERROR_STOP on
begin;

create or replace function test_as(p_uid uuid) returns void language plpgsql as $$
begin
  execute 'set role authenticated';
  perform set_config('request.jwt.claim.sub', p_uid::text, false);
end $$;

create or replace function test_reset() returns void language plpgsql as $$
begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', '', false);
end $$;

create or replace function expect_error(p_sql text, p_msg text) returns void language plpgsql as $$
begin
  execute p_sql;
  raise exception 'expected an error containing "%" but the statement succeeded', p_msg;
exception when others then
  if sqlerrm not like '%' || p_msg || '%' then
    raise exception 'wrong error "%" (wanted "%")', sqlerrm, p_msg;
  end if;
end $$;

-- ---------- fixtures ----------
insert into auth.users(id,email,raw_user_meta_data) values
 ('00000000-0000-0000-0000-0000000000a1','admin@cabletv.test','{"full_name":"Main Admin"}'),
 ('00000000-0000-0000-0000-0000000000b1','suresh@cabletv.test','{"full_name":"Suresh K"}'),
 ('00000000-0000-0000-0000-0000000000b2','mani@cabletv.test','{"full_name":"Mani R"}'),
 ('00000000-0000-0000-0000-0000000000c1','ravi@example.test','{"full_name":"Ravi Kumar"}'),
 ('00000000-0000-0000-0000-0000000000c2','arun@example.test','{"full_name":"Arun P"}'),
 ('00000000-0000-0000-0000-0000000000c3','meena@example.test','{"full_name":"Meena S"}');
update profiles set role='ADMIN' where id='00000000-0000-0000-0000-0000000000a1';
update profiles set role='STAFF' where id in ('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000b2');
insert into staff(id,collection_area) values
 ('00000000-0000-0000-0000-0000000000b1','Anna Nagar'),
 ('00000000-0000-0000-0000-0000000000b2','Velachery');

do $$
declare
  admin_id uuid := '00000000-0000-0000-0000-0000000000a1';
  staff_a  uuid := '00000000-0000-0000-0000-0000000000b1';
  staff_v  uuid := '00000000-0000-0000-0000-0000000000b2';
  cust_a   uuid := '00000000-0000-0000-0000-0000000000c1';
  cust_b   uuid := '00000000-0000-0000-0000-0000000000c2';
  cust_c   uuid := '00000000-0000-0000-0000-0000000000c3';
  n int; st registration_status; v text; q_count int;
begin
  -- 1. Account creation: admin gets a notification, area staff too, nobody is counted
  perform test_as(cust_a);
  insert into customers(id,house_number,street_name,area_village,city,district,pin_code,installation_address,requested_service,preferred_contact)
    values (cust_a,'12','3rd Street','Anna Nagar','Chennai','Chennai','600040','12, 3rd Street, Anna Nagar, Chennai','CABLE','PHONE');
  perform test_reset();
  select count(*) into n from notifications where user_id=admin_id and kind='new_registration';
  assert n = 1, 'admin should get one new-registration notification, got '||n;
  select count(*) into n from notifications where user_id=staff_a and kind='new_registration';
  assert n = 1, 'area staff (Anna Nagar) should be notified, got '||n;
  select count(*) into n from notifications where user_id=staff_v and kind='new_registration';
  assert n = 0, 'staff of another area must not be notified';
  select count(*) into n from subscribers;
  assert n = 0, 'account creation must not count as a subscriber, got '||n;
  raise notice 'PASS 1: account creation notifies admin and area staff, count unchanged';

  -- 2. Customers cannot approve, and cannot write their own status
  perform test_as(cust_a);
  perform expect_error(format('select decide_registration(%L, true)', cust_a), 'Only the admin');
  perform test_reset();
  perform test_as(cust_a);
  perform expect_error(format('insert into customers(id,house_number,street_name,area_village,city,district,pin_code,installation_address,requested_service,preferred_contact,registration_status) values (%L,''1'',''x'',''Adyar'',''c'',''d'',''600020'',''x'',''CABLE'',''PHONE'',''ACTIVE'')', cust_c), 'row-level security');
  perform test_reset();
  raise notice 'PASS 2: only the admin can decide; no self-activation at signup';

  -- 3. Admin approves; customer and area staff are told; still not counted
  perform test_as(admin_id);
  v := decide_registration(cust_a, true)::text;
  perform expect_error(format('select decide_registration(%L, true)', cust_a), 'already decided');
  perform test_reset();
  select registration_status into st from customers where id=cust_a;
  assert st = 'APPROVED', 'status should be APPROVED, got '||st;
  select count(*) into n from notifications where user_id=cust_a and kind='registration_decided';
  assert n = 1, 'customer should be told the decision';
  select count(*) into n from notifications where user_id=staff_a and kind='registration_decided';
  assert n = 1, 'area staff should be told the decision';
  select count(*) into n from subscribers;
  assert n = 0, 'approved but not installed must not be a subscriber';
  raise notice 'PASS 3: admin approves once; customer and area staff notified; not counted';

  -- 4. Staff see their own area queue only
  perform test_as(staff_a);
  select count(*) into q_count from staff_area_registrations() where customer_id=cust_a and registration_status='APPROVED';
  assert q_count = 1, 'Anna Nagar staff should see the approved registration';
  perform test_reset();
  perform test_as(staff_v);
  select count(*) into q_count from staff_area_registrations() where customer_id=cust_a;
  assert q_count = 0, 'Velachery staff must not see Anna Nagar registrations';
  perform test_reset();
  raise notice 'PASS 4: staff queue is limited to their own area';

  -- 5. Installation: scheduled -> in progress -> completed by staff; only completion counts
  insert into installation_requests(customer_id,staff_id,status) values (cust_a,staff_a,'SCHEDULED');
  select registration_status into st from customers where id=cust_a;
  assert st = 'INSTALLATION_SCHEDULED', 'should be INSTALLATION_SCHEDULED, got '||st;
  perform test_as(staff_a);
  update installation_requests set status='IN_PROGRESS' where customer_id=cust_a;
  update installation_requests set status='COMPLETED' where customer_id=cust_a;
  perform test_reset();
  select registration_status into st from customers where id=cust_a;
  assert st = 'ACTIVE', 'completed installation should make the customer ACTIVE, got '||st;
  select count(*) into n from subscribers;
  assert n = 1, 'completed installation should count one subscriber, got '||n;
  select count(*) into n from notifications where user_id=cust_a and kind='installation_completed';
  assert n = 1, 'customer should be told the installation is complete';
  raise notice 'PASS 5: count rises only when the installation is completed';

  -- 6. Rejection with a reason; a rejected registration is not counted
  perform test_as(cust_b);
  insert into customers(id,house_number,street_name,area_village,city,district,pin_code,installation_address,requested_service,preferred_contact)
    values (cust_b,'5','Lake View','Velachery','Chennai','Chennai','600042','5, Lake View, Velachery','WIFI','WHATSAPP');
  perform test_reset();
  perform test_as(admin_id);
  perform decide_registration(cust_b, false, 'incomplete address');
  perform test_reset();
  select registration_status into st from customers where id=cust_b;
  assert st = 'REJECTED', 'should be REJECTED, got '||st;
  select count(*) into n from notifications where user_id=cust_b and kind='registration_decided' and body like '%incomplete address%';
  assert n = 1, 'rejection reason should reach the customer';
  select count(*) into n from subscribers;
  assert n = 1, 'rejected registration must not be counted';
  raise notice 'PASS 6: rejection reaches the customer with the reason; not counted';

  -- 7. Customer requests notify admin and assigned staff; confirmation reaches the customer
  perform test_as(admin_id);
  insert into staff_assignments(staff_id,customer_id,assigned_by,is_active) values (staff_a,cust_a,admin_id,true);
  perform test_reset();
  perform test_as(cust_a);
  insert into customer_requests(customer_id,request_type,service,reason) values (cust_a,'NEW_INSTALLATION','WIFI','Add Wi-Fi at home');
  perform expect_error(format('insert into customer_requests(customer_id,request_type,service,status) values (%L,''HOLD'',''BOTH'',''CONFIRMED'')', cust_a), 'row-level security');
  perform test_reset();
  select count(*) into n from notifications where user_id=admin_id and kind='customer_request';
  assert n = 1, 'admin should be notified of the request';
  select count(*) into n from notifications where user_id=staff_a and kind='customer_request';
  assert n = 1, 'assigned staff should be notified of the request';
  select count(*) into n from notifications where user_id=cust_a and kind='customer_request';
  assert n = 1, 'customer should see that the request was sent';
  perform test_as(admin_id);
  update customer_requests set status='CONFIRMED', decided_by=admin_id, decided_at=now() where customer_id=cust_a;
  perform test_reset();
  select count(*) into n from notifications where user_id=cust_a and kind='customer_request' and body like '%confirmed%';
  assert n = 1, 'customer should be told the request was confirmed';
  select count(*) into n from subscribers;
  assert n = 1, 'a request must not change the subscriber count';
  raise notice 'PASS 7: customer requests notify admin and staff; confirmation reaches the customer';

  -- 8. Row-level security between customers
  perform test_as(cust_b);
  select count(*) into n from customers where id=cust_a;
  assert n = 0, 'customer B must not see customer A';
  select count(*) into n from customer_requests where customer_id=cust_a;
  assert n = 0, 'customer B must not see customer A requests';
  update customers set registration_status='ACTIVE' where id=cust_b;
  get diagnostics n = row_count;
  assert n = 0, 'customer B must not be able to set their own status';
  perform test_reset();
  select registration_status into st from customers where id=cust_b;
  assert st = 'REJECTED', 'status must still be REJECTED';
  raise notice 'PASS 8: customers see only their own rows and cannot set their own status';

  -- 9. A brand-new account afterwards still does not change the count
  perform test_as(cust_c);
  insert into customers(id,house_number,street_name,area_village,city,district,pin_code,installation_address,requested_service,preferred_contact)
    values (cust_c,'9','Beach Road','Adyar','Chennai','Chennai','600020','9, Beach Road, Adyar','CABLE','PHONE');
  perform test_reset();
  select count(*) into n from subscribers;
  assert n = 1, 'a new account must not change the count, got '||n;
  raise notice 'PASS 9: a new account still does not change the subscriber count';

  raise notice 'ALL REGISTRATION FLOW CHECKS PASSED';
end $$;

rollback;
