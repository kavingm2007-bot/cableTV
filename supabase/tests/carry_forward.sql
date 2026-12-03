-- Run in a Supabase SQL editor on a scratch project AFTER 0001. Not yet executed.
-- Verifies: carry-forward (300/300/300/300, pay 500 in month 4 -> next bill 1000),
-- duplicate-invoice guard, duplicate-webhook guard, payment immutability.
begin;
  -- fixture user (bypasses auth trigger side effects for the test)
  insert into auth.users(id,email) values ('00000000-0000-0000-0000-0000000000c1','t@example.com');
  insert into customers(id,house_number,street_name,area_village,city,district,pin_code,installation_address,requested_service,preferred_contact,registration_status)
    values ('00000000-0000-0000-0000-0000000000c1','1','Main','Area','Chennai','Chennai','600001','1 Main','CABLE','PHONE','ACTIVE');
  insert into packages(name,price,is_base) values ('T-Basic',300,true);
  insert into subscriptions(customer_id,package_id,status)
    select '00000000-0000-0000-0000-0000000000c1', id, 'ACTIVE' from packages where name='T-Basic';

  select generate_invoice('00000000-0000-0000-0000-0000000000c1','2026-01-01','2026-01-31');
  select generate_invoice('00000000-0000-0000-0000-0000000000c1','2026-02-01','2026-02-28');
  select generate_invoice('00000000-0000-0000-0000-0000000000c1','2026-03-01','2026-03-31');
  select generate_invoice('00000000-0000-0000-0000-0000000000c1','2026-04-01','2026-04-30');

  do $$ declare i invoices; pid uuid; again uuid; begin
    select * into i from invoices where period_start='2026-04-01';
    assert i.previous_balance = 900 and i.total_due = 1200, 'month 4 should be 1200';
    pid := record_payment(i.customer_id, i.id, 500, 'UPI', 'gw_ref_1');
    again := record_payment(i.customer_id, i.id, 500, 'UPI', 'gw_ref_1');
    assert pid = again, 'duplicate webhook must be idempotent';
    assert customer_outstanding(i.customer_id) = 700, 'outstanding should be 700';
    assert generate_invoice(i.customer_id,'2026-04-01','2026-04-30') is null, 'no duplicate period invoice';
    perform generate_invoice(i.customer_id,'2026-05-01','2026-05-31');
    assert (select total_due from invoices where period_start='2026-05-01') = 1000, 'month 5 should be 1000';
    begin update payments set amount = 1 where id = pid; assert false, 'update must fail';
    exception when raise_exception then null; end;
    begin delete from payments where id = pid; assert false, 'delete must fail';
    exception when raise_exception then null; end;
  end $$;
rollback;
