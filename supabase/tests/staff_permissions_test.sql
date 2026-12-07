-- Staff permissions: what a staff member of a shop may change, delete and see
-- when calling the API directly, compared with the owner, a non-member and
-- anon. Image checks are skipped when the Storage service is not installed.
begin;
create extension if not exists pgtap with schema extensions;
select plan(66);

create temp table storage_installed as
  select to_regclass('storage.buckets') is not null and to_regclass('storage.objects') is not null as ok;
grant select on storage_installed to authenticated;

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner@example.com'),
  ('cccccccc-0000-0000-0000-000000000001', 'staff@example.com'),
  ('dddddddd-0000-0000-0000-000000000001', 'stranger@example.com');
-- Unused subscriptions for every account, so create_shop can make shops
-- (entitlement_test.sql covers create_shop without one).
insert into shop_entitlement (owner_user_id, status, expires_at, source)
select u.id, 'active', now() + interval '1 year', 'manual' from auth.users u, generate_series(1, 3);

-- The owner's shop, with a product (cost 700), a customer, an expense and a
-- recorded sale.
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
do $$ begin perform create_shop('{"id":"shop-a","name":"Shop A","type":"general","allow_oversell":1}'); end $$;
insert into product (id, profile_id, name, price_minor, cost_price_minor) values
  ('p1', 'shop-a', 'Tea', 1000, 700),
  ('p2', 'shop-a', 'Sugar', 500, 300);
insert into stock_movement (id, profile_id, product_id, delta, reason) values
  ('m1', 'shop-a', 'p1', 100, 'initial');
insert into customer (id, profile_id, name) values ('c1', 'shop-a', 'Asha');
insert into expense (id, profile_id, amount_minor, date) values ('e1', 'shop-a', 500, '2026-11-22');
do $$ begin perform record_sale(
  '{"id":"s1","profile_id":"shop-a","customer_id":"c1","subtotal_minor":200000,"total_minor":200000}',
  '[{"id":"s1i1","product_id":"p1","product_name":"Tea","qty":2,"unit_price_minor":100000,"cost_price_minor":700}]');
end $$;

-- The staff member joined 30 days ago (so only the 7-day window limits a
-- back-dated time); the stranger is in no shop.
reset role;
insert into shop_member (profile_id, user_id, role, created_at)
values ('shop-a', 'cccccccc-0000-0000-0000-000000000001', 'staff', to_db_time(now() - interval '30 days'));

-- Sales: staff record them through record_sale only -----------------------------
set local role authenticated;
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select throws_ok($$update sale set total_minor = 100 where id = 's1'$$,
  '42501', null, 'staff cannot change a sale total');
select throws_ok($$update sale_item set unit_price_minor = 1 where id = 's1i1'$$,
  '42501', null, 'staff cannot change a sale line');
select throws_ok($$delete from sale_item where id = 's1i1'$$,
  '42501', null, 'staff cannot delete a sale line');
select throws_ok($$delete from sale where id = 's1'$$,
  '42501', null, 'staff cannot delete a sale');
select throws_ok(
  $$insert into sale (id, profile_id, total_minor) values ('sx', 'shop-a', 100)$$,
  '42501', null, 'staff cannot insert a sale directly (no stock change)');
select throws_ok(
  $$insert into sale_item (id, sale_id, profile_id, product_id, product_name, qty)
    values ('sxi', 's1', 'shop-a', 'p1', 'Tea', 1)$$,
  '42501', null, 'staff cannot add a line to a recorded sale');
select lives_ok(
  $$select record_sale(
    '{"id":"s2","profile_id":"shop-a","subtotal_minor":1000,"total_minor":1000}',
    '[{"id":"s2i1","product_id":"p1","product_name":"Tea","qty":1,"unit_price_minor":1000,"cost_price_minor":5},
      {"id":"s2i2","product_id":"p2","product_name":"Sugar","qty":1,"unit_price_minor":500}]')$$,
  'staff can record a sale');
select is((select stock_qty from product where id = 'p1'), 97::bigint,
  'the staff sale takes its stock off');
reset role;
select results_eq(
  $$select id, cost_price_minor from sale_item where sale_id = 's2' order by id$$,
  $$values ('s2i1'::text, 700::bigint), ('s2i2', 300)$$,
  'a staff sale line takes its cost from the server, not from the device');
select results_eq(
  $$select total_minor, (select unit_price_minor from sale_item where id = 's1i1') from sale where id = 's1'$$,
  $$values (200000::bigint, 100000::bigint)$$,
  'the recorded sale is unchanged');
set local role authenticated;

-- Deleting a customer clears it from its sales (ON DELETE SET NULL), which is
-- not an edit of the sale by staff.
select lives_ok($$delete from customer where id = 'c1'$$,
  'staff can delete a customer used in a sale');
reset role;
select is((select customer_id from sale where id = 's1'), null,
  'the sale keeps its lines and loses the deleted customer');
set local role authenticated;

-- The owner keeps every ability.
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select results_eq(
  $$with u as (update sale set payment_method = 'card' where id = 's1' returning 1) select count(*)::int from u$$,
  array[1], 'the owner can edit a sale');
select results_eq(
  $$with u as (update sale_item set unit_price_minor = 99000 where id = 's1i1' returning 1) select count(*)::int from u$$,
  array[1], 'the owner can edit a sale line');
select lives_ok(
  $$insert into sale (id, profile_id, total_minor) values ('so', 'shop-a', 100)$$,
  'the owner can insert a sale directly');
select lives_ok(
  $$insert into sale_item (id, sale_id, profile_id, product_id, product_name, qty)
    values ('soi', 'so', 'shop-a', 'p1', 'Tea', 1)$$,
  'the owner can insert a sale line directly');
select results_eq(
  $$with d as (delete from sale_item where id = 'soi' returning 1) select count(*)::int from d$$,
  array[1], 'the owner can delete a sale line');
select results_eq(
  $$with d as (delete from sale where id = 'so' returning 1) select count(*)::int from d$$,
  array[1], 'the owner can delete a sale');

-- A non-member and anon change nothing.
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select results_eq(
  $$with u as (update sale set total_minor = 1 where id = 's1' returning 1) select count(*)::int from u$$,
  array[0], 'a non-member cannot edit a sale');
select results_eq(
  $$with d as (delete from sale where id = 's1' returning 1) select count(*)::int from d$$,
  array[0], 'a non-member cannot delete a sale');
select throws_ok(
  $$insert into sale (id, profile_id, total_minor) values ('sn', 'shop-a', 100)$$,
  '42501', null, 'a non-member cannot insert a sale');
set local role anon;
select throws_ok($$delete from sale where id = 's1'$$, '42501', null, 'anon cannot delete a sale');
select throws_ok(
  $$select record_sale('{"id":"sa","profile_id":"shop-a"}', '[]')$$,
  '42501', null, 'anon cannot record a sale');
set local role authenticated;

-- Stock movements: the server sets created_by; sale movements only come from
-- record_sale; staff times are limited to the back-date window -----------------
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
insert into stock_movement (id, profile_id, product_id, delta, reason, created_by)
values ('ms1', 'shop-a', 'p2', 5, 'restock', 'aaaaaaaa-0000-0000-0000-000000000001');
select throws_ok(
  $$insert into stock_movement (id, profile_id, product_id, delta, reason, sale_id)
    values ('ms2', 'shop-a', 'p1', -1, 'sale', 's1')$$,
  '42501', null, 'staff cannot insert a sale movement');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('ms3', 'shop-a', 'p2', 1, 'restock', to_db_time(now() - interval '30 days')),
  ('ms4', 'shop-a', 'p2', 1, 'restock', to_db_time(now() - interval '2 days')),
  ('ms5', 'shop-a', 'p2', 1, 'restock', 'not a time');
select lives_ok(
  $$select record_sale(
    format('{"id":"s3","profile_id":"shop-a","created_at":"%s"}', to_db_time(now() - interval '30 days'))::jsonb,
    '[{"id":"s3i1","product_id":"p2","product_name":"Sugar","qty":1}]')$$,
  'staff can record a back-dated sale');
select lives_ok(
  $$select record_sale(
    format('{"id":"s4","profile_id":"shop-a","created_at":"%s"}', to_db_time(now() + interval '1 day'))::jsonb,
    '[{"id":"s4i1","product_id":"p2","product_name":"Sugar","qty":1}]')$$,
  'staff can record a sale dated in the future');

set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
insert into stock_movement (id, profile_id, product_id, delta, reason, created_by, created_at)
values ('mo1', 'shop-a', 'p2', 1, 'restock', 'cccccccc-0000-0000-0000-000000000001',
        to_db_time(now() - interval '30 days'));
select throws_ok(
  $$insert into stock_movement (id, profile_id, product_id, delta, reason, sale_id)
    values ('mo2', 'shop-a', 'p1', -1, 'sale', 's1')$$,
  '42501', null, 'the owner cannot insert a sale movement either');
select lives_ok(
  $$select record_sale(
    format('{"id":"s5","profile_id":"shop-a","created_at":"%s"}', to_db_time(now() - interval '30 days'))::jsonb,
    '[{"id":"s5i1","product_id":"p2","product_name":"Sugar","qty":1,"cost_price_minor":11}]')$$,
  'the owner can record a back-dated sale');
reset role;

select is((select created_by from stock_movement where id = 'ms1'), 'cccccccc-0000-0000-0000-000000000001'::uuid,
  'a staff movement is recorded as the staff member''s, whatever created_by it sends');
select is((select created_by from stock_movement where id = 'mo1'), 'aaaaaaaa-0000-0000-0000-000000000001'::uuid,
  'an owner movement is recorded as the owner''s, whatever created_by it sends');
select is((select created_by from stock_movement where id = 'sale:s2i1'), 'cccccccc-0000-0000-0000-000000000001'::uuid,
  'a staff sale''s movements are recorded as the staff member''s');
select is((select created_at from stock_movement where id = 'ms3'), to_db_time(now() - private.staff_backdate_window()),
  'a staff movement dated before the window is stored at the window''s start');
select is((select created_at from stock_movement where id = 'ms4'), to_db_time(now() - interval '2 days'),
  'a staff movement dated within the window keeps its time');
select is((select created_at from stock_movement where id = 'ms5'), to_db_time(now()),
  'a staff movement without a valid time is stored at the time it arrives');
select is((select applied from stock_movement where id = 'ms3'), 1::smallint,
  'a staff movement moved to the window''s start is still applied');
select results_eq(
  $$select s.created_at, m.created_at from sale s join stock_movement m on m.sale_id = s.id where s.id = 's3'$$,
  $$values (to_db_time(now() - private.staff_backdate_window()), to_db_time(now() - private.staff_backdate_window()))$$,
  'a staff sale dated before the window, and its movement, are stored at the window''s start');
select is((select created_at from sale where id = 's4'), to_db_time(now()),
  'a staff sale dated in the future is stored at the time it arrives');
select is((select created_at from stock_movement where id = 'mo1'), to_db_time(now() - interval '30 days'),
  'an owner movement keeps its earlier time');
select is((select created_at from sale where id = 's5'), to_db_time(now() - interval '30 days'),
  'an owner sale keeps its earlier time');
select is((select cost_price_minor from sale_item where id = 's5i1'), 11::bigint,
  'an owner sale line keeps the cost the device sent');

-- A staff member who joined recently cannot date work before joining.
update shop_member set created_at = to_db_time(now() - interval '1 day')
where user_id = 'cccccccc-0000-0000-0000-000000000001';
set local role authenticated;
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at)
values ('ms6', 'shop-a', 'p2', 1, 'restock', to_db_time(now() - interval '3 days'));
reset role;
select is((select created_at from stock_movement where id = 'ms6'), to_db_time(now() - interval '1 day'),
  'a staff movement dated before the member joined is stored at the joining time');
set local role authenticated;

-- Non-members and anon cannot add movements.
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select throws_ok(
  $$insert into stock_movement (id, profile_id, product_id, delta, reason) values ('mn', 'shop-a', 'p1', 1, 'restock')$$,
  '42501', null, 'a non-member cannot add a stock movement');
set local role anon;
select throws_ok(
  $$insert into stock_movement (id, profile_id, product_id, delta, reason) values ('ma', 'shop-a', 'p1', 1, 'restock')$$,
  '42501', null, 'anon cannot add a stock movement');
set local role authenticated;

-- Products: staff edit prices and other fields, never the cost, and archive
-- rather than delete --------------------------------------------------------------
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select results_eq(
  $$with u as (update product set price_minor = 1200, name = 'Green tea', cost_price_minor = 1 where id = 'p1' returning 1)
    select count(*)::int from u$$,
  array[1], 'staff can edit a product');
-- The app uploads a new product as insert-if-absent, then an update.
insert into product (id, profile_id, name, price_minor, cost_price_minor)
values ('p1', 'shop-a', 'Green tea', 1300, 2) on conflict (id) do nothing;
insert into product (id, profile_id, name, price_minor, cost_price_minor)
values ('p3', 'shop-a', 'Salt', 200, 900) on conflict (id) do nothing;
select lives_ok($$update product set archived = 1 where id = 'p3'$$, 'staff can archive a product');
select throws_ok($$delete from product where id = 'p3'$$,
  '42501', null, 'staff cannot delete a product');
select throws_ok(
  $$select cost_price_minor from sale_item where id = 's1i1'$$,
  '42501', null, 'staff cannot read the cost of a sale line');
select lives_ok(
  $$select id, sale_id, product_id, product_name, variant_id, qty, unit_price_minor from sale_item$$,
  'staff can read the other columns of sale lines');
reset role;
select results_eq(
  $$select name, price_minor, cost_price_minor from product where id = 'p1'$$,
  $$values ('Green tea'::text, 1200::bigint, 700::bigint)$$,
  'a staff edit changes the price and leaves the cost');
select results_eq(
  $$select cost_price_minor, archived from product where id = 'p3'$$,
  $$values (0::bigint, 1::smallint)$$,
  'a product added by staff starts with no cost');
set local role authenticated;

set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select results_eq(
  $$with u as (update product set cost_price_minor = 750 where id = 'p1' returning 1) select count(*)::int from u$$,
  array[1], 'the owner can change a cost');
insert into product (id, profile_id, name, cost_price_minor) values ('p4', 'shop-a', 'Rice', 400);
select results_eq(
  $$with d as (delete from product where id = 'p4' returning 1) select count(*)::int from d$$,
  array[1], 'the owner can delete an unsold product');
reset role;
select is((select cost_price_minor from product where id = 'p1'), 750::bigint, 'the owner''s cost change is kept');
set local role authenticated;

set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select results_eq(
  $$with d as (delete from product where id = 'p2' returning 1) select count(*)::int from d$$,
  array[0], 'a non-member cannot delete a product');
set local role anon;
select throws_ok($$delete from product where id = 'p2'$$, '42501', null, 'anon cannot delete a product');
set local role authenticated;

-- Expenses: staff add, view and edit; only the owner deletes ---------------------
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select lives_ok(
  $$insert into expense (id, profile_id, amount_minor, date) values ('e2', 'shop-a', 100, '2026-11-23')$$,
  'staff can add an expense');
select results_eq(
  $$with u as (update expense set amount_minor = 600 where id = 'e1' returning 1) select count(*)::int from u$$,
  array[1], 'staff can edit an expense');
select results_eq($$select count(*)::int from expense$$, array[2], 'staff can see the expenses');
select throws_ok($$delete from expense where id = 'e1'$$, '42501', null, 'staff cannot delete an expense');
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select results_eq(
  $$with d as (delete from expense where id = 'e1' returning 1) select count(*)::int from d$$,
  array[0], 'a non-member cannot delete an expense');
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select results_eq(
  $$with d as (delete from expense where id = 'e1' returning 1) select count(*)::int from d$$,
  array[1], 'the owner can delete an expense');

-- Product images: staff delete only a picture no product uses any more ---------
reset role;
update product set image_path = 'shop-a/p2/used.jpg' where id = 'p2';
set local role authenticated;
set local storage.allow_delete_query = 'true';
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select case when (select ok from storage_installed) then lives_ok(
  $$insert into storage.objects (bucket_id, name) values
    ('product-images', 'shop-a/p2/used.jpg'), ('product-images', 'shop-a/p2/old.jpg'),
    ('product-images', 'shop-a/p2/owner.jpg')$$,
  'the owner adds pictures')
else skip('storage not installed', 1) end;
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select case when (select ok from storage_installed) then results_eq(
  $$with d as (delete from storage.objects where name = 'shop-a/p2/used.jpg' returning 1) select count(*)::int from d$$,
  array[0], 'staff cannot delete a picture a product uses')
else skip('storage not installed', 1) end;
select case when (select ok from storage_installed) then results_eq(
  $$with d as (delete from storage.objects where name = 'shop-a/p2/old.jpg' returning 1) select count(*)::int from d$$,
  array[1], 'staff can delete a picture no product uses (replaced, removed or archived)')
else skip('storage not installed', 1) end;
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select case when (select ok from storage_installed) then results_eq(
  $$with d as (delete from storage.objects where name = 'shop-a/p2/owner.jpg' returning 1) select count(*)::int from d$$,
  array[0], 'a non-member cannot delete a shop picture')
else skip('storage not installed', 1) end;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select case when (select ok from storage_installed) then results_eq(
  $$with d as (delete from storage.objects where name in ('shop-a/p2/used.jpg', 'shop-a/p2/owner.jpg') returning 1)
    select count(*)::int from d$$,
  array[2], 'the owner can delete any of the shop''s pictures')
else skip('storage not installed', 1) end;

select * from finish();
rollback;
