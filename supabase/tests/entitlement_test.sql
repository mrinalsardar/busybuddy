-- Subscription entitlement: shop_entitled, the write gate (PT402, hint
-- not_entitled), create_shop's unused subscription, the sync token rule
-- (sync_entitlement) and the entitlement given to existing shops.
begin;
create extension if not exists pgtap with schema extensions;
select plan(67);

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner-a@example.com'),
  ('11111111-0000-0000-0000-000000000001', 'owner-lapsed@example.com'),
  ('cccccccc-0000-0000-0000-000000000001', 'staff@example.com'),
  ('eeeeeeee-0000-0000-0000-000000000001', 'new@example.com'),
  ('ffffffff-0000-0000-0000-000000000001', 'outsider@example.com');

-- One unused subscription each for owner A and owner L.
insert into shop_entitlement (owner_user_id, status, expires_at, source) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'active', now() + interval '30 days', 'manual'),
  ('11111111-0000-0000-0000-000000000001', 'active', now() + interval '30 days', 'manual');
-- The outsider's only subscription has expired.
insert into shop_entitlement (owner_user_id, status, expires_at, source) values
  ('ffffffff-0000-0000-0000-000000000001', 'expired', now() + interval '30 days', 'play');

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

-- When a subscription is in force --------------------------------------------

select ok(private.entitlement_in_force('active', now() + interval '1 day'), 'active and not expired: in force');
select ok(private.entitlement_in_force('grace', now() + interval '1 day'), 'grace: in force');
select ok(not private.entitlement_in_force('on_hold', now() + interval '1 day'), 'on_hold: not in force');
select ok(not private.entitlement_in_force('paused', now() + interval '1 day'), 'paused: not in force');
select ok(not private.entitlement_in_force('expired', now() + interval '1 day'), 'expired: not in force');
select ok(not private.entitlement_in_force('revoked', now() + interval '1 day'), 'revoked: not in force');
select ok(private.entitlement_in_force('active', now() - interval '30 minutes'),
  'just past expires_at: still in force (buffer for a late renewal)');
select ok(not private.entitlement_in_force('active', now() - interval '2 hours'),
  'past expires_at and the buffer: not in force');

-- create_shop takes an unused subscription ------------------------------------

set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
do $$ begin perform create_shop('{"id":"shop-a","name":"Shop A","type":"general"}'); end $$;
set local request.jwt.claims = '{"sub":"11111111-0000-0000-0000-000000000001"}';
do $$ begin perform create_shop('{"id":"shop-l","name":"Shop L","type":"general"}'); end $$;
insert into product (id, profile_id, name) values ('pl1', 'shop-l', 'Tea');
insert into customer (id, profile_id, name) values ('cl1', 'shop-l', 'Ravi');
do $$ begin perform record_sale('{"id":"sl1","profile_id":"shop-l"}',
  '[{"id":"sl1-1","product_id":"pl1","product_name":"Tea","qty":1}]'); end $$;
reset role;
insert into shop_member (profile_id, user_id, role) values
  ('shop-l', 'cccccccc-0000-0000-0000-000000000001', 'staff'),
  ('shop-a', 'cccccccc-0000-0000-0000-000000000001', 'staff');

select results_eq(
  $$select profile_id, owner_user_id from shop_entitlement where source = 'manual' order by profile_id$$,
  $$values ('shop-a'::text, 'aaaaaaaa-0000-0000-0000-000000000001'::uuid),
           ('shop-l'::text, '11111111-0000-0000-0000-000000000001'::uuid)$$,
  'each new shop took its owner''s unused subscription');
select ok(private.shop_entitled('shop-a'), 'shop A is entitled');
select ok(not private.shop_entitled('no-such-shop'), 'a shop without a subscription is not entitled');

set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select is((create_shop('{"id":"shop-a","name":"Retry","type":"general"}')).name, 'Shop A',
  'retrying create_shop of an own shop needs no unused subscription');
select throws_ok($$select create_shop('{"id":"shop-a2","name":"Second","type":"general"}')$$,
  'PT402', 'A new shop needs an active subscription', 'a second shop needs a second subscription');
select is(pg_temp.hint_of($$select create_shop('{"id":"shop-a2","name":"Second","type":"general"}')$$),
  'not_entitled', 'create_shop refusal carries the hint not_entitled');
set local request.jwt.claims = '{"sub":"ffffffff-0000-0000-0000-000000000001"}';
select throws_ok($$select create_shop('{"id":"shop-f","name":"F","type":"general"}')$$,
  'PT402', null, 'an expired subscription does not make a shop');
set local request.jwt.claims = '{"sub":"eeeeeeee-0000-0000-0000-000000000001"}';
select throws_ok($$select create_shop('{"id":"shop-e","name":"E","type":"general"}')$$,
  'PT402', null, 'no subscription: no shop');
select is_empty($$select 1 from business_profile where id in ('shop-a2', 'shop-f', 'shop-e')$$,
  'refused shops were not created');

-- The subscription of shop L lapses ---------------------------------------------

reset role;
update shop_entitlement set status = 'expired' where profile_id = 'shop-l';
select ok(not private.shop_entitled('shop-l'), 'shop L is no longer entitled');

set local role authenticated;
set local request.jwt.claims = '{"sub":"11111111-0000-0000-0000-000000000001"}';

-- Reads stay member-based.
select is((select count(*)::int from product where profile_id = 'shop-l'), 1, 'owner still reads products');
select is((select count(*)::int from sale where profile_id = 'shop-l'), 1, 'owner still reads sales');
select is((select name from business_profile where id = 'shop-l'), 'Shop L', 'owner still reads the shop');

-- Writes are refused with PT402, not a code the app files as permanent.
select throws_ok($$insert into product (id, profile_id, name) values ('pl2', 'shop-l', 'Milk')$$,
  'PT402', 'The shop''s subscription is not active', 'owner: product insert refused');
select is(pg_temp.hint_of($$insert into product (id, profile_id, name) values ('pl2', 'shop-l', 'Milk')$$),
  'not_entitled', 'the refusal carries the hint not_entitled');
select throws_ok($$update product set name = 'Green tea' where id = 'pl1'$$,
  'PT402', null, 'owner: product update refused (not a silent no-op)');
select throws_ok($$delete from customer where id = 'cl1'$$,
  'PT402', null, 'owner: customer delete refused');
select throws_ok($$insert into customer (id, profile_id, name) values ('cl2', 'shop-l', 'Asha')$$,
  'PT402', null, 'owner: customer insert refused');
select throws_ok($$insert into product_variant (id, product_id, profile_id, size) values ('vl1', 'pl1', 'shop-l', 'S')$$,
  'PT402', null, 'owner: variant insert refused');
select throws_ok($$insert into expense (id, profile_id, category, amount_minor, date) values ('el1', 'shop-l', 'Rent', 100, '2026-12-01')$$,
  'PT402', null, 'owner: expense insert refused');
select throws_ok($$insert into supplier (id, profile_id, name) values ('su1', 'shop-l', 'Mills')$$,
  'PT402', null, 'owner: supplier insert refused');
select throws_ok($$update sale set payment_method = 'card' where id = 'sl1'$$,
  'PT402', null, 'owner: sale update refused');
select throws_ok($$insert into stock_movement (id, profile_id, product_id, delta, reason) values ('ml1', 'shop-l', 'pl1', 5, 'restock')$$,
  'PT402', null, 'owner: stock movement refused');
select throws_ok($$select record_sale('{"id":"sl2","profile_id":"shop-l"}', '[]')$$,
  'PT402', null, 'owner: record_sale refused');
select throws_ok($$select update_profile('{"id":"shop-l","name":"Renamed"}')$$,
  'PT402', null, 'owner: update_profile refused');
select throws_ok($$update business_profile set name = 'Renamed' where id = 'shop-l'$$,
  'PT402', null, 'owner: direct shop update refused');
select throws_ok($$select create_invite('shop-l')$$,
  'PT402', null, 'owner: create_invite refused');

-- Staff of the lapsed shop.
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select throws_ok($$insert into product (id, profile_id, name) values ('pl3', 'shop-l', 'Salt')$$,
  'PT402', null, 'staff: product insert refused');
select throws_ok($$select record_sale('{"id":"sl3","profile_id":"shop-l"}', '[]')$$,
  'PT402', null, 'staff: record_sale refused');
select lives_ok($$insert into product (id, profile_id, name) values ('pa1', 'shop-a', 'Rice')$$,
  'staff of an entitled shop too: writes there still work');

-- A non-member is still refused by row-level security (42501), and learns
-- nothing about the subscription.
set local request.jwt.claims = '{"sub":"ffffffff-0000-0000-0000-000000000001"}';
select throws_ok($$insert into product (id, profile_id, name) values ('pl4', 'shop-l', 'Sugar')$$,
  '42501', null, 'non-member: refused as before');

-- A valid invite to a lapsed shop is refused and stays unused.
reset role;
insert into shop_invite (code, profile_id, expires_at)
values ('LAPSED2345', 'shop-l', to_db_time(now() + interval '1 day'));
set local role authenticated;
set local request.jwt.claims = '{"sub":"eeeeeeee-0000-0000-0000-000000000001"}';
select throws_ok($$select join_shop('LAPSED2345')$$, 'PT402', null, 'join_shop of a lapsed shop refused');
select throws_ok($$select join_shop('NOSUCHCODE')$$, '22023', null, 'an unknown code is still 22023');
reset role;
select is((select used_at from shop_invite where code = 'LAPSED2345'), null, 'the refused invite is not used up');
select is_empty($$select 1 from shop_member where user_id = 'eeeeeeee-0000-0000-0000-000000000001'$$,
  'the refused joiner is not a member');

-- The service role (billing, admin) is not gated. (The grant is Supabase's
-- default; repeated here for a bare Postgres.)
grant select, update on customer to service_role;
set local role service_role;
select lives_ok($$update customer set name = 'Ravi K' where id = 'cl1'$$, 'service role writes a lapsed shop');
reset role;

-- The entitled shop works as before.
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select lives_ok($$select record_sale('{"id":"sa1","profile_id":"shop-a"}', '[]')$$, 'entitled: record_sale works');
select lives_ok($$select update_profile('{"id":"shop-a","name":"Shop A2"}')$$, 'entitled: update_profile works');
select lives_ok($$select create_invite('shop-a')$$, 'entitled: create_invite works');

-- shop_entitlement: the owner reads their own rows, nobody writes them.
select results_eq($$select profile_id from shop_entitlement$$, array['shop-a'],
  'an owner sees only their own subscriptions');
select throws_ok($$insert into shop_entitlement (owner_user_id, status, expires_at, source)
  values ('aaaaaaaa-0000-0000-0000-000000000001', 'active', now() + interval '1 year', 'manual')$$,
  '42501', null, 'an owner cannot grant a subscription');
select throws_ok($$update shop_entitlement set expires_at = now() + interval '10 years'$$,
  '42501', null, 'an owner cannot extend a subscription');
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select is_empty($$select 1 from shop_entitlement$$, 'staff see no subscription rows');
reset role;
set local role anon;
select throws_ok($$select 1 from shop_entitlement$$, '42501', null, 'anon cannot read subscriptions');
reset role;

-- Sync token rule ---------------------------------------------------------------

set local role authenticated;
set local request.jwt.claims = '{"sub":"eeeeeeee-0000-0000-0000-000000000001"}';
select is(sync_entitlement(),
  '{"user_id":"eeeeeeee-0000-0000-0000-000000000001","allowed":true,"not_entitled":[]}'::jsonb,
  'no membership at all: a token is issued');
set local request.jwt.claims = '{"sub":"11111111-0000-0000-0000-000000000001"}';
select is(sync_entitlement(),
  '{"user_id":"11111111-0000-0000-0000-000000000001","allowed":false,"not_entitled":["shop-l"]}'::jsonb,
  'every membership in a lapsed shop: refused');
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select is(sync_entitlement(),
  '{"user_id":"cccccccc-0000-0000-0000-000000000001","allowed":true,"not_entitled":["shop-l"]}'::jsonb,
  'one entitled membership is enough; the lapsed one is listed');
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select is(sync_entitlement() -> 'allowed', 'true'::jsonb, 'owner of an entitled shop: issued');
set local request.jwt.claims = '{}';
select throws_ok($$select sync_entitlement()$$, '42501', null, 'no user: refused');
reset role;
set local role anon;
select throws_ok($$select sync_entitlement()$$, '42501', null, 'anon cannot call it');
reset role;

-- Renewal -------------------------------------------------------------------------

update shop_entitlement set status = 'active', expires_at = now() + interval '30 days'
where profile_id = 'shop-l';
set local role authenticated;
set local request.jwt.claims = '{"sub":"11111111-0000-0000-0000-000000000001"}';
select lives_ok($$insert into product (id, profile_id, name) values ('pl5', 'shop-l', 'Milk')$$,
  'after renewal the owner writes again');
select is(sync_entitlement() -> 'allowed', 'true'::jsonb, 'after renewal a token is issued again');
reset role;

-- Existing shops ----------------------------------------------------------------
-- Shops from before this migration (inserted directly, without a
-- subscription) get one, owned by the shop's owner.

insert into business_profile (id, name, type) values
  ('old-1', 'Old 1', 'general'), ('old-2', 'Old 2', 'general');
insert into shop_member (profile_id, user_id, role) values
  ('old-1', 'ffffffff-0000-0000-0000-000000000001', 'owner'),
  ('old-1', 'cccccccc-0000-0000-0000-000000000001', 'staff');
update shop_entitlement set status = 'revoked' where profile_id = 'shop-l';

select is(private.grant_existing_shops_entitlement(), 2, 'both shops without a subscription get one');
select results_eq(
  $$select profile_id, owner_user_id, status, source, expires_at = timestamptz '2099-12-31 00:00:00+00', staff_seats
    from shop_entitlement where profile_id like 'old-%' order by profile_id$$,
  $$values ('old-1'::text, 'ffffffff-0000-0000-0000-000000000001'::uuid, 'active'::text, 'manual'::text, true, 2),
           ('old-2'::text, null::uuid, 'active'::text, 'manual'::text, true, 2)$$,
  'existing shops: active, manual, long expiry, owned by the shop owner');
select ok(private.shop_entitled('old-1') and private.shop_entitled('old-2'), 'existing shops are entitled');
select is(private.grant_existing_shops_entitlement(), 0, 'running it again adds nothing');
select is((select status from shop_entitlement where profile_id = 'shop-l'), 'revoked',
  'a shop with a subscription row keeps it');
set local role authenticated;
set local request.jwt.claims = '{"sub":"ffffffff-0000-0000-0000-000000000001"}';
select lives_ok($$insert into product (id, profile_id, name) values ('po1', 'old-1', 'Soap')$$,
  'an existing shop''s owner keeps writing');
select throws_ok($$select private.grant_existing_shops_entitlement()$$, '42501', null,
  'users cannot run the backfill');
reset role;

select * from finish();
rollback;
