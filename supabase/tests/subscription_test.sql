-- Subscription billing: the RevenueCat webhook's mapping to shop_entitlement
-- (apply_revenuecat_event), staff seats (join_shop, create_invite), suspended
-- staff and their restore, the owner's choice of who stays, and
-- claim_subscription.
begin;
create extension if not exists pgtap with schema extensions;
select plan(114);

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner-o@example.com'),
  ('bbbbbbbb-0000-0000-0000-000000000001', 'owner-p@example.com'),
  ('99999999-0000-0000-0000-000000000001', 'owner-q@example.com'),
  ('cccccccc-0000-0000-0000-000000000001', 'staff1@example.com'),
  ('cccccccc-0000-0000-0000-000000000002', 'staff2@example.com'),
  ('cccccccc-0000-0000-0000-000000000003', 'staff3@example.com'),
  ('dddddddd-0000-0000-0000-000000000001', 'p-staff1@example.com'),
  ('dddddddd-0000-0000-0000-000000000002', 'p-staff2@example.com'),
  ('dddddddd-0000-0000-0000-000000000003', 'p-staff3@example.com'),
  ('eeeeeeee-0000-0000-0000-000000000001', 'nobody@example.com');

-- A RevenueCat webhook event for the shop subscription, at time p_at.
create function pg_temp.ev(p_id text, p_type text, p_user text, p_at timestamptz, p_extra jsonb default '{}')
returns jsonb language sql as $$
  select jsonb_build_object(
    'id', p_id, 'type', p_type, 'app_user_id', p_user,
    'event_timestamp_ms', (extract(epoch from p_at) * 1000)::bigint,
    'entitlement_ids', jsonb_build_array('shop'),
    'environment', 'SANDBOX', 'store', 'PLAY_STORE') || p_extra
$$;
create function pg_temp.ms(p_at timestamptz) returns bigint language sql as $$
  select (extract(epoch from p_at) * 1000)::bigint
$$;
create function pg_temp.apply(p_event jsonb) returns text language sql as $$
  select apply_revenuecat_event(p_event) ->> 'outcome'
$$;
-- The hint of the error q raises, or null.
create function pg_temp.hint_of(q text) returns text language plpgsql as $$
declare h text;
begin
  execute q;
  return null;
exception when others then
  get stacked diagnostics h = pg_exception_hint;
  return h;
end;
$$;
create function pg_temp.sub(p_user uuid) returns public.shop_entitlement language sql as $$
  select * from shop_entitlement where owner_user_id = p_user and source = 'revenuecat'
$$;
create function pg_temp.suspended(p_shop text, p_user uuid) returns boolean language sql as $$
  select suspended_at is not null from shop_member where profile_id = p_shop and user_id = p_user
$$;
create temp table t_code (name text primary key, code text);
grant all on t_code to authenticated;
grant execute on all functions in schema pg_temp to authenticated, service_role;

-- Tiers ---------------------------------------------------------------------------

select is(private.tier_staff_seats('busybuddy_shop:team-2'), 2, 'owner + 2 tier: 2 staff seats');
select is(private.tier_staff_seats('busybuddy_shop:team-5'), 5, 'owner + 5 tier: 5 staff seats');
select is(private.tier_staff_seats('busybuddy_shop:team-20'), 20, 'owner + 20 tier: 20 staff seats');
select is(private.tier_staff_seats('team-10'), 10, 'a base plan id alone maps too');
select is(private.tier_staff_seats('busybuddy_lifetime'), null, 'the one-time license is no tier');
select is(private.tier_staff_seats('other_app:team-5'), null, 'another subscription is no tier');

-- Only the service role applies events --------------------------------------------

set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select throws_ok(
  $$select apply_revenuecat_event('{"id":"x","type":"TEST"}')$$,
  '42501', null, 'a signed-in user cannot apply billing events');
select throws_ok($$select * from billing_event$$, '42501', null, 'nor read them');
reset role;

set local role service_role;
select throws_ok($$select apply_revenuecat_event('{"type":"RENEWAL"}')$$,
  '22023', null, 'an event without an id is refused');

-- A purchase makes an unused subscription -----------------------------------------

select is(pg_temp.apply(pg_temp.ev('e1', 'INITIAL_PURCHASE', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '10 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'original_transaction_id', 'GPA.1',
    'expiration_at_ms', pg_temp.ms(now() + interval '20 days')))),
  'applied', 'a first purchase is applied');
select is(pg_temp.apply(pg_temp.ev('e1', 'INITIAL_PURCHASE', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '10 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '20 days')))),
  'duplicate', 'the same event id again is a duplicate');
reset role;
select is((select count(*)::int from billing_event where id = 'e1'), 1, 'a duplicate is recorded once');
select results_eq(
  $$select profile_id, status, staff_seats, product_id, will_renew, purchase_token, retain_until
    from pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')$$,
  $$values (null::text, 'active'::text, 2, 'busybuddy_shop:team-2'::text, true, 'GPA.1'::text, null::timestamptz)$$,
  'the purchase is an unused, active owner + 2 subscription');
select ok((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).expires_at
            between now() + interval '20 days' - interval '1 second' and now() + interval '20 days' + interval '1 second',
  'it expires when RevenueCat says');

-- The owner's new shop takes it.
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
do $$ begin perform create_shop('{"id":"shop-o","name":"Shop O","type":"general"}'); end $$;
reset role;
select is((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).profile_id, 'shop-o',
  'create_shop took the subscription');

-- Seats: create_invite and join_shop --------------------------------------------------

set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
insert into t_code values ('o1', create_invite('shop-o')), ('o2', create_invite('shop-o'));
select throws_ok($$select create_invite('shop-o')$$, '22023', 'All 2 staff seats of the shop are in use',
  'a third code for two seats is refused (two unused codes hold them)');
select is(pg_temp.hint_of($$select create_invite('shop-o')$$), 'seat_limit',
  'the refusal carries the hint seat_limit');
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select is(join_shop((select code from t_code where name = 'o1')), 'shop-o', 'staff 1 joins');
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000002"}';
select is(join_shop((select code from t_code where name = 'o2')), 'shop-o', 'staff 2 joins');
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select throws_ok($$select create_invite('shop-o')$$, '22023', null, 'two staff fill two seats');
select is(shop_seats('shop-o') -> 'staff', '2'::jsonb, 'shop_seats counts the staff');
select is(shop_seats('shop-o') -> 'staff_seats', '2'::jsonb, 'shop_seats reports the seats');
select is(shop_seats('shop-o') -> 'invites', '0'::jsonb, 'and the unused codes');

-- A code made before the seats filled (or by hand) still cannot add a third.
reset role;
insert into shop_invite (code, profile_id, expires_at)
values ('OLDCODE234', 'shop-o', to_db_time(now() + interval '1 day'));
set local role authenticated;
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000003"}';
select throws_ok($$select join_shop('OLDCODE234')$$, '22023', 'All 2 staff seats of the shop are in use',
  'joining with every seat taken is refused');
select is(pg_temp.hint_of($$select join_shop('OLDCODE234')$$), 'seat_limit', 'with the hint seat_limit');
reset role;
select is((select used_at from shop_invite where code = 'OLDCODE234'), null, 'the refused code stays unused');

-- Upgrade: at once ----------------------------------------------------------------

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('e2', 'PRODUCT_CHANGE', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '9 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'new_product_id', 'busybuddy_shop:team-5',
    'expiration_at_ms', pg_temp.ms(now() + interval '20 days')))),
  'applied', 'an upgrade is applied');
reset role;
select is((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).staff_seats, 5, 'the upgrade gives 5 seats at once');
set local role authenticated;
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000003"}';
select is(join_shop('OLDCODE234'), 'shop-o', 'a third staff member joins after the upgrade');

-- An event older than the last one applied changes nothing.
set local role service_role;
select is(pg_temp.apply(pg_temp.ev('e-old', 'RENEWAL', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '9 days' - interval '1 hour', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '1 day')))),
  'stale', 'an out-of-order older event is stale');
reset role;
select is((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).staff_seats, 5, 'the stale event kept the seats');
select is((select outcome from billing_event where id = 'e-old'), 'stale', 'the stale event is recorded as such');

-- Downgrade: pending until the renewal ------------------------------------------------

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('e3', 'PRODUCT_CHANGE', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '8 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-5', 'new_product_id', 'busybuddy_shop:team-2',
    'expiration_at_ms', pg_temp.ms(now() + interval '20 days')))),
  'applied', 'a downgrade is applied');
reset role;
select results_eq(
  $$select staff_seats, pending_staff_seats from pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')$$,
  $$values (5, 2)$$, 'the downgrade is pending: still 5 seats, 2 from the renewal');
select ok((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).pending_from > now(),
  'the downgrade takes effect at the end of the period');
select is((select count(*)::int from shop_member where profile_id = 'shop-o' and suspended_at is not null), 0,
  'nobody is suspended before the downgrade takes effect');

-- The owner chooses who stays.
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select is(shop_seats('shop-o') -> 'pending_staff_seats', '2'::jsonb, 'shop_seats reports the pending seats');
select throws_ok(
  $$select choose_staff_to_keep('shop-o', array['cccccccc-0000-0000-0000-000000000001',
    'cccccccc-0000-0000-0000-000000000002', 'cccccccc-0000-0000-0000-000000000003']::uuid[])$$,
  '22023', null, 'the owner cannot keep more staff than the coming seats');
select throws_ok(
  $$select choose_staff_to_keep('shop-o', array['eeeeeeee-0000-0000-0000-000000000001']::uuid[])$$,
  '22023', 'Only staff of the shop can be chosen', 'only the shop''s staff can be chosen');
select lives_ok(
  $$select choose_staff_to_keep('shop-o', array['cccccccc-0000-0000-0000-000000000003',
    'cccccccc-0000-0000-0000-000000000001']::uuid[])$$,
  'the owner keeps staff 3 (the newest) and staff 1');
select is((select count(*)::int from shop_member where profile_id = 'shop-o' and suspended_at is not null), 0,
  'the choice suspends nobody while the seats last');
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select throws_ok(
  $$select choose_staff_to_keep('shop-o', array['cccccccc-0000-0000-0000-000000000001']::uuid[])$$,
  '42501', null, 'staff cannot choose');

-- The renewal bills the smaller tier.
set local role service_role;
select is(pg_temp.apply(pg_temp.ev('e4', 'RENEWAL', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '7 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '23 days')))),
  'applied', 'the renewal on the smaller tier is applied');
reset role;
select results_eq(
  $$select staff_seats, pending_staff_seats, pending_from from pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')$$,
  $$values (2, null::integer, null::timestamptz)$$, 'the downgrade took effect');
select ok(pg_temp.suspended('shop-o', 'cccccccc-0000-0000-0000-000000000002'),
  'staff 2, not chosen, is suspended');
select ok(not pg_temp.suspended('shop-o', 'cccccccc-0000-0000-0000-000000000001')
          and not pg_temp.suspended('shop-o', 'cccccccc-0000-0000-0000-000000000003'),
  'the chosen staff keep their seats');

-- A suspended member loses the shop -----------------------------------------------------

set local role authenticated;
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000002"}';
select is_empty($$select * from private.my_shop_ids()$$, 'a suspended member has no shop for row-level security');
select ok(not private.is_shop_member('shop-o'), 'and is not a member');
select is_empty($$select 1 from business_profile where id = 'shop-o'$$, 'and cannot read the shop');
select throws_ok($$insert into customer (id, profile_id, name) values ('c-s2', 'shop-o', 'Ravi')$$,
  '42501', null, 'a suspended member''s change is refused for good, like a removed member''s');
select is(sync_entitlement(), jsonb_build_object('user_id', 'cccccccc-0000-0000-0000-000000000002'::uuid,
  'allowed', true, 'not_entitled', '[]'::jsonb),
  'a suspended member still gets a sync token, to sync the shop away');
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select is((select count(*)::int from business_profile where id = 'shop-o'), 1, 'staff with a seat still read the shop');
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select ok((select suspended_at is not null from list_members('shop-o')
           where user_id = 'cccccccc-0000-0000-0000-000000000002'),
  'list_members shows who is suspended');
select is(shop_seats('shop-o') -> 'suspended', '1'::jsonb, 'shop_seats counts the suspended staff');
select throws_ok($$select create_invite('shop-o')$$, '22023', null,
  'suspended staff do not free a seat for a new code while two others hold them');

-- The owner can swap who stays.
select lives_ok(
  $$select choose_staff_to_keep('shop-o', array['cccccccc-0000-0000-0000-000000000002',
    'cccccccc-0000-0000-0000-000000000003']::uuid[])$$,
  'the owner swaps staff 1 for staff 2');
select ok(not pg_temp.suspended('shop-o', 'cccccccc-0000-0000-0000-000000000002')
          and pg_temp.suspended('shop-o', 'cccccccc-0000-0000-0000-000000000001'),
  'staff 2 is back, staff 1 suspended');

-- A suspended member joins again when a seat is free.
select lives_ok($$select remove_member('shop-o', 'cccccccc-0000-0000-0000-000000000003')$$,
  'the owner removes staff 3');
select is(shop_seats('shop-o') -> 'keep_staff', '["cccccccc-0000-0000-0000-000000000002"]'::jsonb,
  'shop_seats leaves a removed member out of keep_staff');
insert into t_code values ('o3', create_invite('shop-o'));
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select is(join_shop((select code from t_code where name = 'o3')), 'shop-o',
  'the suspended staff 1 joins again with a new code');
select ok(not pg_temp.suspended('shop-o', 'cccccccc-0000-0000-0000-000000000001'), 'and has a seat again');

-- More seats restore suspended staff -------------------------------------------------------
-- Shop P: owner + 5, three staff, then a renewal on owner + 2 with no choice.

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('p1', 'INITIAL_PURCHASE', 'bbbbbbbb-0000-0000-0000-000000000001',
  now() - interval '10 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-5', 'expiration_at_ms', pg_temp.ms(now() + interval '20 days')))),
  'applied', 'owner P buys owner + 5');
set local role authenticated;
set local request.jwt.claims = '{"sub":"bbbbbbbb-0000-0000-0000-000000000001"}';
do $$ begin perform create_shop('{"id":"shop-p","name":"Shop P","type":"general"}'); end $$;
insert into t_code values ('p1', create_invite('shop-p')), ('p2', create_invite('shop-p')), ('p3', create_invite('shop-p'));
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
do $$ begin perform join_shop((select code from t_code where name = 'p1')); end $$;
reset role;
update shop_member set created_at = to_db_time(now() - interval '3 days') where user_id = 'dddddddd-0000-0000-0000-000000000001';
set local role authenticated;
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000002"}';
do $$ begin perform join_shop((select code from t_code where name = 'p2')); end $$;
reset role;
update shop_member set created_at = to_db_time(now() - interval '2 days') where user_id = 'dddddddd-0000-0000-0000-000000000002';
set local role authenticated;
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000003"}';
do $$ begin perform join_shop((select code from t_code where name = 'p3')); end $$;

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('p2', 'RENEWAL', 'bbbbbbbb-0000-0000-0000-000000000001',
  now() - interval '5 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '25 days')))),
  'applied', 'a renewal on owner + 2 (the downgrade taking effect)');
reset role;
select results_eq(
  $$select user_id from shop_member where profile_id = 'shop-p' and suspended_at is not null$$,
  $$values ('dddddddd-0000-0000-0000-000000000003'::uuid)$$,
  'without a choice, the most recently joined staff is suspended');

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('p3', 'PRODUCT_CHANGE', 'bbbbbbbb-0000-0000-0000-000000000001',
  now() - interval '4 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'new_product_id', 'busybuddy_shop:team-10',
    'expiration_at_ms', pg_temp.ms(now() + interval '25 days')))),
  'applied', 'owner P upgrades to owner + 10');
reset role;
select is((select count(*)::int from shop_member where profile_id = 'shop-p' and suspended_at is not null), 0,
  'the upgrade restores the suspended staff');
set local role authenticated;
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000003"}';
select is((select count(*)::int from business_profile where id = 'shop-p'), 1,
  'the restored member reads the shop again, without a new invite');

-- An upgrade cancels a pending downgrade.
set local role service_role;
select is(pg_temp.apply(pg_temp.ev('p4', 'PRODUCT_CHANGE', 'bbbbbbbb-0000-0000-0000-000000000001',
  now() - interval '3 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-10', 'new_product_id', 'busybuddy_shop:team-5',
    'expiration_at_ms', pg_temp.ms(now() + interval '25 days')))),
  'applied', 'owner P plans a downgrade to owner + 5');
select is(pg_temp.apply(pg_temp.ev('p5', 'PRODUCT_CHANGE', 'bbbbbbbb-0000-0000-0000-000000000001',
  now() - interval '2 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-10', 'new_product_id', 'busybuddy_shop:team-20',
    'expiration_at_ms', pg_temp.ms(now() + interval '25 days')))),
  'applied', 'then upgrades to owner + 20');
reset role;
select results_eq(
  $$select staff_seats, pending_staff_seats from pg_temp.sub('bbbbbbbb-0000-0000-0000-000000000001')$$,
  $$values (20, null::integer)$$, 'the upgrade applies and the pending downgrade is gone');

-- Billing problems, cancellation, expiry and retention -------------------------------------

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('o-bi', 'BILLING_ISSUE', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '6 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'grace_period_expiration_at_ms', pg_temp.ms(now() + interval '3 days')))),
  'applied', 'a billing issue is applied');
reset role;
select is((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).status, 'grace', 'a billing issue with grace: grace');
select ok(private.shop_entitled('shop-o'), 'the shop stays entitled in the grace period');

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('o-exp', 'EXPIRATION', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '5 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_reason', 'BILLING_ERROR',
    'expiration_at_ms', pg_temp.ms(now() - interval '5 days')))),
  'applied', 'the grace period ends unpaid');
reset role;
select is((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).status, 'on_hold', 'unpaid after grace: on hold');
select ok(not private.shop_entitled('shop-o'), 'an on-hold shop is not entitled');
select ok(abs(extract(epoch from (pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).retain_until
                 - (now() - interval '5 days' + interval '90 days'))) < 1,
  'the lapse records 90 days of retention from when it ended');
select is((select count(*)::int from shop_member where profile_id = 'shop-o' and suspended_at is not null), 0,
  'a lapse suspends no staff');

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('o-ren', 'RENEWAL', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '4 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '26 days')))),
  'applied', 'the owner pays');
reset role;
select results_eq(
  $$select status, retain_until from pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')$$,
  $$values ('active'::text, null::timestamptz)$$, 'a renewal makes it active and clears the retention date');

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('o-can', 'CANCELLATION', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '3 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'cancel_reason', 'UNSUBSCRIBE',
    'expiration_at_ms', pg_temp.ms(now() + interval '26 days')))),
  'applied', 'the owner cancels');
reset role;
select results_eq(
  $$select status, will_renew from pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')$$,
  $$values ('active'::text, false)$$, 'a cancelled subscription runs to the end of its period');

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('o-ref', 'CANCELLATION', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '2 days', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'cancel_reason', 'CUSTOMER_SUPPORT',
    'expiration_at_ms', pg_temp.ms(now() - interval '2 days')))),
  'applied', 'a refund');
reset role;
select is((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).status, 'revoked', 'a refund revokes it');
select ok((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).retain_until is not null, 'with a retention date');

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('o-rr', 'REFUND_REVERSED', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '1 day', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '20 days')))),
  'applied', 'the refund is reversed');
select is(pg_temp.apply(pg_temp.ev('o-pause', 'EXPIRATION', 'aaaaaaaa-0000-0000-0000-000000000001',
  now() - interval '12 hours', jsonb_build_object(
    'product_id', 'busybuddy_shop:team-2', 'expiration_reason', 'SUBSCRIPTION_PAUSED',
    'expiration_at_ms', pg_temp.ms(now() - interval '12 hours')))),
  'applied', 'a pause starts');
reset role;
select is((pg_temp.sub('aaaaaaaa-0000-0000-0000-000000000001')).status, 'paused', 'a paused subscription is paused');
select ok(not private.shop_entitled('shop-o'), 'and not entitled');

-- Transfers ----------------------------------------------------------------------------

set local role service_role;
select is(pg_temp.apply(pg_temp.ev('p-tr1', 'TRANSFER', null, now() - interval '1 day',
  jsonb_build_object('transferred_from', jsonb_build_array('bbbbbbbb-0000-0000-0000-000000000001'),
                     'transferred_to', jsonb_build_array('$RCAnonymousID:abc')))),
  'applied', 'the purchase moves to an anonymous RevenueCat user');
reset role;
select results_eq(
  $$select status, ended_reason from pg_temp.sub('bbbbbbbb-0000-0000-0000-000000000001')$$,
  $$values ('expired'::text, 'transfer'::text)$$, 'the account it left loses the subscription');
set local role service_role;
select is(pg_temp.apply(pg_temp.ev('p-tr2', 'TRANSFER', null, now() - interval '12 hours',
  jsonb_build_object('transferred_from', jsonb_build_array('$RCAnonymousID:abc'),
                     'transferred_to', jsonb_build_array('bbbbbbbb-0000-0000-0000-000000000001')))),
  'applied', 'and back to the account');
reset role;
select results_eq(
  $$select status, ended_reason, staff_seats from pg_temp.sub('bbbbbbbb-0000-0000-0000-000000000001')$$,
  $$values ('active'::text, null::text, 20)$$, 'the account gets its subscription back');

-- Ignored events ------------------------------------------------------------------------

set local role service_role;
select is(pg_temp.apply(jsonb_build_object('id', 'test-1', 'type', 'TEST', 'app_user_id', 'x',
  'event_timestamp_ms', pg_temp.ms(now()))), 'ignored: not the shop subscription', 'a test event is ignored');
select is(pg_temp.apply(pg_temp.ev('life-1', 'NON_RENEWING_PURCHASE', '$RCAnonymousID:abc', now(),
  jsonb_build_object('entitlement_ids', jsonb_build_array('lifetime'), 'product_id', 'busybuddy_lifetime'))),
  'ignored: not the shop subscription', 'the one-time license is ignored');
select is(pg_temp.apply(pg_temp.ev('anon-1', 'INITIAL_PURCHASE', '$RCAnonymousID:abc', now(),
  jsonb_build_object('product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '30 days')))),
  'ignored: no account for the app user id', 'a subscription of no account is ignored');
select is(pg_temp.apply(pg_temp.ev('gone-1', 'INITIAL_PURCHASE', '12345678-0000-0000-0000-000000000009', now(),
  jsonb_build_object('product_id', 'busybuddy_shop:team-2', 'expiration_at_ms', pg_temp.ms(now() + interval '30 days')))),
  'ignored: no account for the app user id', 'a subscription of a deleted account is ignored');
select is(pg_temp.apply(pg_temp.ev('odd-1', 'VIRTUAL_CURRENCY_TRANSACTION', 'aaaaaaaa-0000-0000-0000-000000000001', now())),
  'ignored: event type VIRTUAL_CURRENCY_TRANSACTION', 'an unknown event type is ignored');

-- An alias names the account.
select is(pg_temp.apply(pg_temp.ev('q1', 'INITIAL_PURCHASE', '$RCAnonymousID:q', now() - interval '1 hour',
  jsonb_build_object('aliases', jsonb_build_array('$RCAnonymousID:q', '99999999-0000-0000-0000-000000000001'),
    'product_id', 'busybuddy_shop:team-5', 'expiration_at_ms', pg_temp.ms(now() + interval '30 days')))),
  'applied', 'an event names the account by an alias');
reset role;
select results_eq(
  $$select profile_id, status, staff_seats from pg_temp.sub('99999999-0000-0000-0000-000000000001')$$,
  $$values (null::text, 'active'::text, 5)$$, 'the aliased account gets an unused subscription');

-- claim_subscription -----------------------------------------------------------------------
-- Owner Q has a shop from before, on an expired manual subscription.

insert into business_profile (id, name, type) values ('shop-q', 'Shop Q', 'general');
insert into shop_member (profile_id, user_id, role) values ('shop-q', '99999999-0000-0000-0000-000000000001', 'owner');
insert into shop_entitlement (profile_id, owner_user_id, status, expires_at, source)
values ('shop-q', '99999999-0000-0000-0000-000000000001', 'expired', now() - interval '1 day', 'manual');

set local role authenticated;
set local request.jwt.claims = '{"sub":"99999999-0000-0000-0000-000000000001"}';
select is(claim_subscription('local-only-shop'),
  jsonb_build_object('status', 'ready', 'other_shop', true),
  'a shop not on the server yet: ready (create_shop will take it); the account has another shop');
select is(claim_subscription('shop-q'), jsonb_build_object('status', 'claimed', 'other_shop', false),
  'the owner''s lapsed shop claims the unused subscription');
select ok(private.shop_entitled('shop-q'), 'the claimed shop is entitled');
select is(claim_subscription('shop-q') ->> 'status', 'entitled', 'claiming again: entitled');
set local request.jwt.claims = '{"sub":"eeeeeeee-0000-0000-0000-000000000001"}';
select is(claim_subscription('another-local-shop'), jsonb_build_object('status', 'none', 'other_shop', false),
  'no subscription: none');
select throws_ok($$select claim_subscription('shop-q')$$, '42501', null, 'only the owner can claim for a shop');

-- A shop on the in-force manual grant of the phase-8 backfill. Without a
-- purchase it stays entitled and keeps the grant; a purchase supersedes it.
reset role;
insert into auth.users (id, email) values ('99999999-0000-0000-0000-000000000002', 'owner-r@example.com');
insert into business_profile (id, name, type) values ('shop-r', 'Shop R', 'general');
insert into shop_member (profile_id, user_id, role) values ('shop-r', '99999999-0000-0000-0000-000000000002', 'owner');
insert into shop_entitlement (profile_id, owner_user_id, status, staff_seats, expires_at, source)
values ('shop-r', '99999999-0000-0000-0000-000000000002', 'active', 2, timestamptz '2099-12-31', 'manual');
set local role authenticated;
set local request.jwt.claims = '{"sub":"99999999-0000-0000-0000-000000000002"}';
select is(claim_subscription('shop-r') ->> 'status', 'manual', 'a manual shop without a purchase: manual');
select ok(private.shop_entitled('shop-r'), 'and it stays entitled');
select is((select source from shop_entitlement where profile_id = 'shop-r'), 'manual', 'on its manual grant');
set local role service_role;
select is(pg_temp.apply(pg_temp.ev('r1', 'INITIAL_PURCHASE', '99999999-0000-0000-0000-000000000002',
  now(), jsonb_build_object('product_id', 'busybuddy_shop:team-5',
    'expiration_at_ms', pg_temp.ms(now() + interval '30 days')))),
  'applied', 'owner R buys owner + 5');
set local role authenticated;
set local request.jwt.claims = '{"sub":"99999999-0000-0000-0000-000000000002"}';
select is(claim_subscription('shop-r') ->> 'status', 'claimed', 'the purchase supersedes the manual grant');
select is((select staff_seats from shop_entitlement where profile_id = 'shop-r'), 5, 'the shop''s seats follow the tier');
select is((select count(*)::int from shop_entitlement where profile_id = 'shop-r' and source = 'manual'), 0,
  'the manual grant is detached');
select is(claim_subscription('shop-r') ->> 'status', 'entitled', 'claiming again: entitled, the purchase is kept');

select * from finish();
rollback;
