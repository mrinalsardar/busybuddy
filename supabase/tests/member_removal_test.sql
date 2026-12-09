-- list_members / list_invites / remove_member / revoke_invite: owner-only
-- management of a shop's staff and its unused invite codes.
begin;
create extension if not exists pgtap with schema extensions;
select plan(41);

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner@example.com'),
  ('cccccccc-0000-0000-0000-000000000001', 'staff1@example.com'),
  ('cccccccc-0000-0000-0000-000000000002', 'staff2@example.com'),
  ('bbbbbbbb-0000-0000-0000-000000000001', 'owner-b@example.com'),
  ('bbbbbbbb-0000-0000-0000-000000000002', 'staff-b@example.com'),
  ('dddddddd-0000-0000-0000-000000000001', 'stranger@example.com');
-- Unused subscriptions for every account, so create_shop can make shops
-- (entitlement_test.sql covers create_shop without one), with seats for every
-- invite below (seat limits: subscription_test.sql).
insert into shop_entitlement (owner_user_id, status, expires_at, source, staff_seats)
select u.id, 'active', now() + interval '1 year', 'manual', 5 from auth.users u, generate_series(1, 3);

set local role authenticated;

-- Shop A: owner and two staff, plus invites in every state.
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
do $$ begin perform create_shop('{"id":"shop-a","name":"Shop A","type":"general"}'); end $$;
insert into product (id, profile_id, name) values ('p1', 'shop-a', 'Tea');
create temp table t_code (name text primary key, code text);
grant all on t_code to authenticated;
insert into t_code values
  ('used1', create_invite('shop-a')), ('used2', create_invite('shop-a')),
  ('open', create_invite('shop-a')), ('revoke', create_invite('shop-a'));
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
do $$ begin perform join_shop((select code from t_code where name = 'used1')); end $$;
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000002"}';
do $$ begin perform join_shop((select code from t_code where name = 'used2')); end $$;

-- Shop B: another owner with one staff member and an unused invite.
set local request.jwt.claims = '{"sub":"bbbbbbbb-0000-0000-0000-000000000001"}';
do $$ begin perform create_shop('{"id":"shop-b","name":"Shop B","type":"general"}'); end $$;
insert into t_code values ('b-used', create_invite('shop-b')), ('b-open', create_invite('shop-b'));
set local request.jwt.claims = '{"sub":"bbbbbbbb-0000-0000-0000-000000000002"}';
do $$ begin perform join_shop((select code from t_code where name = 'b-used')); end $$;

reset role;
insert into shop_invite (code, profile_id, expires_at)
values ('EXPIRED234', 'shop-a', to_db_time(now() - interval '1 second'));
set local role authenticated;

-- Listing ----------------------------------------------------------------------
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select results_eq(
  $$select email, role from list_members('shop-a') order by role, email$$,
  $$values ('owner@example.com'::text, 'owner'::text), ('staff1@example.com', 'staff'),
           ('staff2@example.com', 'staff')$$,
  'the owner lists the members with their emails');
select results_eq(
  $$select code from list_invites('shop-a') order by code$$,
  $$select code from t_code where name in ('open', 'revoke') order by code$$,
  'the owner lists only unused, unexpired invites');
select ok(
  (select bool_and(expires_at > to_db_time(now())) from list_invites('shop-a')),
  'listed invites carry their expiry');
select throws_ok($$select * from list_members('shop-b')$$, '42501', null,
  'an owner cannot list another shop''s members');
select throws_ok($$select * from list_invites('shop-b')$$, '42501', null,
  'an owner cannot list another shop''s invites');

set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select throws_ok($$select * from list_members('shop-a')$$, '42501', null, 'staff cannot list members');
select throws_ok($$select * from list_invites('shop-a')$$, '42501', null, 'staff cannot list invites');

set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select throws_ok($$select * from list_members('shop-a')$$, '42501', null, 'a non-member cannot list members');
select throws_ok($$select * from list_invites('shop-a')$$, '42501', null, 'a non-member cannot list invites');

-- Removing a member: refusals ----------------------------------------------------
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select throws_ok(
  $$select remove_member('shop-a', 'cccccccc-0000-0000-0000-000000000002')$$,
  '42501', null, 'staff cannot remove a member');

set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select throws_ok(
  $$select remove_member('shop-a', 'cccccccc-0000-0000-0000-000000000002')$$,
  '42501', null, 'a non-member cannot remove a member');

set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select throws_ok(
  $$select remove_member('shop-a', 'aaaaaaaa-0000-0000-0000-000000000001')$$,
  '22023', 'The shop owner cannot be removed', 'the owner cannot remove themselves');
select throws_ok(
  $$select remove_member('shop-b', 'bbbbbbbb-0000-0000-0000-000000000002')$$,
  '42501', null, 'an owner cannot remove another shop''s member');
select lives_ok(
  $$select remove_member('shop-a', 'bbbbbbbb-0000-0000-0000-000000000002')$$,
  'naming another shop''s member under one''s own shop does nothing');

reset role;
select results_eq(
  $$select user_id::text, role from shop_member where profile_id = 'shop-a' order by role, user_id$$,
  $$values ('aaaaaaaa-0000-0000-0000-000000000001'::text, 'owner'::text),
           ('cccccccc-0000-0000-0000-000000000001', 'staff'),
           ('cccccccc-0000-0000-0000-000000000002', 'staff')$$,
  'refused removals leave shop A''s members as they were');
select results_eq(
  $$select user_id::text, role from shop_member where profile_id = 'shop-b' order by role, user_id$$,
  $$values ('bbbbbbbb-0000-0000-0000-000000000001'::text, 'owner'::text),
           ('bbbbbbbb-0000-0000-0000-000000000002', 'staff')$$,
  'shop B''s members are untouched');
set local role authenticated;

-- Removing a member ----------------------------------------------------------------
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select lives_ok(
  $$select remove_member('shop-a', 'cccccccc-0000-0000-0000-000000000001')$$,
  'the owner removes a staff member');
select results_eq(
  $$select email from list_members('shop-a') order by email$$,
  array['owner@example.com', 'staff2@example.com'], 'the removed member is gone from the list');
select lives_ok(
  $$select remove_member('shop-a', 'cccccccc-0000-0000-0000-000000000001')$$,
  'removing again does nothing, so a retry is safe');

-- The removed member loses the shop's data and cannot write to it.
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select is_empty($$select 1 from product$$, 'the removed member sees no shop data');
select is_empty($$select 1 from shop_member$$, 'the removed member sees no membership');
select throws_ok(
  $$select record_sale('{"id":"s1","profile_id":"shop-a","total_minor":100}',
                       '[{"id":"i1","product_id":"p1","product_name":"Tea","qty":1,"unit_price_minor":100}]')$$,
  '42501', null, 'the removed member cannot record a sale');
select throws_ok(
  $$insert into product (id, profile_id, name) values ('p2', 'shop-a', 'Coffee')$$,
  '42501', null, 'the removed member cannot add a product');
update product set name = 'Green tea' where id = 'p1';
delete from product where id = 'p1';
reset role;
select is((select name from product where id = 'p1'), 'Tea',
  'the removed member''s edit and removal change nothing');
set local role authenticated;

-- Staff 2 keeps working.
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000002"}';
select results_eq($$select id from product$$, array['p1'], 'remaining staff still see shop data');

-- Revoking an invite: refusals -------------------------------------------------
select throws_ok(
  format('select revoke_invite(%L, %L)', 'shop-a', (select code from t_code where name = 'revoke')),
  '42501', null, 'staff cannot revoke an invite');
set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select throws_ok(
  format('select revoke_invite(%L, %L)', 'shop-a', (select code from t_code where name = 'revoke')),
  '42501', null, 'a non-member cannot revoke an invite');

set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
select throws_ok(
  format('select revoke_invite(%L, %L)', 'shop-b', (select code from t_code where name = 'b-open')),
  '42501', null, 'an owner cannot revoke another shop''s invite');
select lives_ok(
  format('select revoke_invite(%L, %L)', 'shop-a', (select code from t_code where name = 'b-open')),
  'naming another shop''s invite under one''s own shop does nothing');
select throws_ok(
  format('select revoke_invite(%L, %L)', 'shop-a', (select code from t_code where name = 'used2')),
  '22023', 'This invite code was already used', 'a used invite cannot be revoked');

-- Revoking an invite ------------------------------------------------------------
select lives_ok(
  format('select revoke_invite(%L, %L)', 'shop-a', lower((select code from t_code where name = 'revoke'))),
  'the owner revokes an unused invite (case is ignored)');
select results_eq(
  $$select code from list_invites('shop-a')$$,
  $$select code from t_code where name = 'open'$$,
  'the revoked invite is gone from the list');
select lives_ok(
  format('select revoke_invite(%L, %L)', 'shop-a', (select code from t_code where name = 'revoke')),
  'revoking again does nothing, so a retry is safe');

set local request.jwt.claims = '{"sub":"dddddddd-0000-0000-0000-000000000001"}';
select throws_ok(
  format('select join_shop(%L)', (select code from t_code where name = 'revoke')),
  '22023', null, 'a revoked code cannot be used to join');

reset role;
select results_eq(
  $$select name from t_code where code in (select code from shop_invite where profile_id = 'shop-b') order by name$$,
  array['b-open', 'b-used'], 'shop B''s invites are untouched');
set local role authenticated;

-- A removed member can rejoin with a new invite.
set local request.jwt.claims = '{"sub":"cccccccc-0000-0000-0000-000000000001"}';
select is(join_shop((select code from t_code where name = 'open')), 'shop-a',
  'a removed member rejoins with a new invite');
select results_eq($$select id from product$$, array['p1'], 'after rejoining, the shop data is back');

-- Signed-out callers are refused.
set local role anon;
select throws_ok($$select * from list_members('shop-a')$$, '42501', null, 'anon cannot list members');
select throws_ok($$select * from list_invites('shop-a')$$, '42501', null, 'anon cannot list invites');
select throws_ok(
  $$select remove_member('shop-a', 'cccccccc-0000-0000-0000-000000000002')$$,
  '42501', null, 'anon cannot remove a member');
select throws_ok($$select revoke_invite('shop-a', 'EXPIRED234')$$, '42501', null, 'anon cannot revoke an invite');

select * from finish();
rollback;
