-- Currency and decimals are fixed once the shop exists: no role can change
-- them, even before the shop has any product or sale. Other profile fields
-- stay editable by the owner.
begin;
create extension if not exists pgtap with schema extensions;
select plan(19);

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner-a@example.com'),
  ('cccccccc-0000-0000-0000-000000000001', 'staff-a@example.com');
-- Unused subscriptions for every account, so create_shop can make shops
-- (entitlement_test.sql covers create_shop without one).
insert into shop_entitlement (owner_user_id, status, expires_at, source)
select u.id, 'active', now() + interval '1 year', 'manual' from auth.users u, generate_series(1, 3);

-- Shop creation sets them.
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select results_eq(
  $$select currency, currency_decimals
    from create_shop('{"id":"shop-a","name":"Shop A","type":"general","currency":"INR","currency_decimals":2}')$$,
  $$values ('INR'::text, 2::smallint)$$,
  'create_shop sets the currency and decimals');
select results_eq(
  $$select currency, currency_decimals
    from create_shop('{"id":"shop-k","name":"Shop K","type":"general","currency":"KWD","currency_decimals":3}')$$,
  $$values ('KWD'::text, 3::smallint)$$,
  'create_shop sets any currency and decimals');

reset role;
insert into shop_member (profile_id, user_id, role)
values ('shop-a', 'cccccccc-0000-0000-0000-000000000001', 'staff');
select is((select count(*)::int from product where profile_id = 'shop-a')
  + (select count(*)::int from sale where profile_id = 'shop-a'), 0,
  'shop A has no products or sales');

-- Owner: refused while the shop is empty.
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select throws_ok($$select update_profile('{"id":"shop-a","currency":"JPY"}')$$,
  '23514', 'Currency is fixed once the shop is created', 'owner cannot change the currency of an empty shop');
select throws_ok($$select update_profile('{"id":"shop-a","currency_decimals":0}')$$,
  '23514', null, 'owner cannot change the decimals of an empty shop');
select throws_ok($$select update_profile('{"id":"shop-a","currency":"JPY","currency_decimals":0}')$$,
  '23514', null, 'owner cannot change both');
select throws_ok($$update business_profile set currency = 'JPY' where id = 'shop-a'$$,
  '23514', null, 'owner cannot change the currency directly');
select throws_ok($$update business_profile set currency_decimals = 0 where id = 'shop-a'$$,
  '23514', null, 'owner cannot change the decimals directly');

-- Owner: other fields still change, and an unchanged currency is accepted.
select results_eq(
  $$select name, tax_label, allow_oversell, currency, currency_decimals
    from update_profile('{"id":"shop-a","name":"Shop A2","tax_label":"VAT","allow_oversell":1,"currency":"INR","currency_decimals":2}')$$,
  $$values ('Shop A2'::text, 'VAT'::text, 1::smallint, 'INR'::text, 2::smallint)$$,
  'owner can still change other fields, with the currency unchanged');
update business_profile set name = 'Shop A3' where id = 'shop-a';
select is((select name from business_profile where id = 'shop-a'), 'Shop A3',
  'owner can still update other fields directly');

-- Staff: refused.
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select throws_ok($$select update_profile('{"id":"shop-a","currency":"JPY"}')$$,
  '42501', null, 'staff cannot change the currency through update_profile');
select is_empty($$update business_profile set currency = 'JPY' where id = 'shop-a' returning id$$,
  'staff cannot change the currency directly');
select is_empty($$update business_profile set currency_decimals = 0 where id = 'shop-a' returning id$$,
  'staff cannot change the decimals directly');

-- Anon: refused.
reset role;
set local role anon;
set local request.jwt.claims = '{"role":"anon"}';
select throws_ok($$select update_profile('{"id":"shop-a","currency":"JPY"}')$$,
  '42501', null, 'anon cannot call update_profile');
select throws_ok($$update business_profile set currency = 'JPY' where id = 'shop-a'$$,
  '42501', null, 'anon cannot change the currency directly');

-- Not even a privileged role, which bypasses row-level security.
reset role;
select throws_ok($$update business_profile set currency = 'JPY' where id = 'shop-a'$$,
  '23514', null, 'the currency cannot change without row-level security either');
select throws_ok($$update business_profile set currency_decimals = 0 where id = 'shop-a'$$,
  '23514', null, 'the decimals cannot change without row-level security either');

select results_eq(
  $$select currency, currency_decimals from business_profile where id = 'shop-a'$$,
  $$values ('INR'::text, 2::smallint)$$,
  'shop A keeps the currency and decimals it was created with');
select results_eq(
  $$select currency, currency_decimals from business_profile where id = 'shop-k'$$,
  $$values ('KWD'::text, 3::smallint)$$,
  'shop K keeps the currency and decimals it was created with');

select * from finish();
rollback;
