-- Stock counts and variant-to-plain conversions made offline on several
-- devices: a count sets the stock to the counted number, and only the
-- relative movements (sales, restocks, opening stock, older clients'
-- corrections) recorded after it are applied on top; a conversion applies
-- once per removal of a product's variants.
begin;
create extension if not exists pgtap with schema extensions;
select plan(38);

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner-a@example.com');

set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-000000000001"}';
do $$ begin
  perform create_shop('{"id":"shop-a","name":"Shop A","type":"shoes","variant_support":1}');
end $$;

-- Opening stock of 10 for the plain products p1-p5, p7, p8.
insert into product (id, profile_id, name) values
  ('p1', 'shop-a', 'Socks'), ('p2', 'shop-a', 'Laces'), ('p3', 'shop-a', 'Polish'),
  ('p5', 'shop-a', 'Brush'), ('p7', 'shop-a', 'Insoles'), ('p8', 'shop-a', 'Horn');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p1-open', 'shop-a', 'p1', 10, 'initial', '2026-11-20T08:00:00.000Z'),
  ('p2-open', 'shop-a', 'p2', 10, 'initial', '2026-11-20T08:00:00.000Z'),
  ('p3-open', 'shop-a', 'p3', 10, 'initial', '2026-11-20T08:00:00.000Z'),
  ('p5-open', 'shop-a', 'p5', 10, 'initial', '2026-11-20T08:00:00.000Z'),
  ('p7-open', 'shop-a', 'p7', 10, 'initial', '2026-11-20T08:00:00.000Z'),
  ('p8-open', 'shop-a', 'p8', 10, 'initial', '2026-11-20T08:00:00.000Z');

-- Two devices, both offline at stock 10, each count 8. Each uploads the
-- difference from its own copy (-2) and the counted number (8).
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p1-count-a', 'shop-a', 'p1', -2, 8, 'correction', '2026-11-20T09:00:00.000Z');
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p1-count-b', 'shop-a', 'p1', -2, 8, 'correction', '2026-11-20T09:05:00.000Z');
select is((select stock_qty from product where id = 'p1'), 8::bigint, 'two counts of 8 give 8');
-- The same, uploaded in the other order (the earlier count arrives last).
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p2-count-b', 'shop-a', 'p2', -2, 8, 'correction', '2026-11-20T09:05:00.000Z');
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p2-count-a', 'shop-a', 'p2', -2, 8, 'correction', '2026-11-20T09:00:00.000Z');
select is((select stock_qty from product where id = 'p2'), 8::bigint,
  'two counts of 8 give 8 whichever arrives first');
select is((select applied from stock_movement where id = 'p2-count-a'), 0::smallint,
  'a count older than the one already applied changes nothing');

-- A count, then a sale on another device after it. The sale reaches the
-- server first.
select is(record_sale(
    '{"id":"s3","profile_id":"shop-a","created_at":"2026-11-20T10:00:00.000Z","total_minor":200}',
    '[{"id":"s3i1","product_id":"p3","product_name":"Polish","qty":2,"unit_price_minor":100}]') ->> 'duplicate',
  'false', 'the later sale is recorded');
select is((select stock_qty from product where id = 'p3'), 8::bigint, 'the sale takes 2 off 10');
select is((select created_at from stock_movement where id = 'sale:s3i1'), '2026-11-20T10:00:00.000Z',
  'a sale movement has the time of its sale');
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p3-count', 'shop-a', 'p3', -2, 8, 'correction', '2026-11-20T09:00:00.000Z');
select is((select stock_qty from product where id = 'p3'), 6::bigint,
  'a count followed by a later sale gives the count minus the sale');
-- And when the count arrives first.
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p5-count', 'shop-a', 'p5', -2, 8, 'correction', '2026-11-20T09:00:00.000Z');
select is((select stock_qty from product where id = 'p5'), 8::bigint, 'the count sets the stock');
do $$ begin
  perform record_sale(
    '{"id":"s5","profile_id":"shop-a","created_at":"2026-11-20T10:00:00.000Z","total_minor":200}',
    '[{"id":"s5i1","product_id":"p5","product_name":"Brush","qty":2,"unit_price_minor":100}]');
end $$;
select is((select stock_qty from product where id = 'p5'), 6::bigint,
  'a sale after the count, arriving later, comes off the count');

-- A sale made before the count (the counter already saw it gone) arrives
-- after the count: it is not taken off a second time.
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p7-count', 'shop-a', 'p7', -2, 8, 'correction', '2026-11-20T09:00:00.000Z');
select is(record_sale(
    '{"id":"s7","profile_id":"shop-a","created_at":"2026-11-20T08:30:00.000Z","total_minor":200}',
    '[{"id":"s7i1","product_id":"p7","product_name":"Insoles","qty":2,"unit_price_minor":100}]') ->> 'duplicate',
  'false', 'the earlier sale is still recorded');
select is((select stock_qty from product where id = 'p7'), 8::bigint,
  'a sale recorded before the count is not taken off again');
select is((select applied from stock_movement where id = 'sale:s7i1'), 0::smallint,
  'the earlier sale''s movement is kept, marked as not applied');
select is((select count(*)::int from stock_alert where movement_id = 'sale:s7i1'), 0,
  'and it raises no stock alert');
-- The same sale arriving before the count.
do $$ begin
  perform record_sale(
    '{"id":"s8","profile_id":"shop-a","created_at":"2026-11-20T08:30:00.000Z","total_minor":200}',
    '[{"id":"s8i1","product_id":"p8","product_name":"Horn","qty":2,"unit_price_minor":100}]');
end $$;
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p8-count', 'shop-a', 'p8', 0, 8, 'correction', '2026-11-20T09:00:00.000Z');
select is((select stock_qty from product where id = 'p8'), 8::bigint,
  'a sale before the count that arrived first is part of the count');
-- A retried upload of the count changes nothing.
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p8-count', 'shop-a', 'p8', 0, 8, 'correction', '2026-11-20T09:00:00.000Z')
  on conflict (id) do nothing;
select is((select stock_qty from product where id = 'p8'), 8::bigint, 'a retried count changes nothing');

-- One device: sales, restocks, counts and an older client's corrections
-- (a difference with no counted number) end where they did before.
insert into product (id, profile_id, name) values ('p9', 'shop-a', 'Wax');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p9-open', 'shop-a', 'p9', 10, 'initial', '2026-11-21T08:00:00.000Z');
do $$ begin
  perform record_sale(
    '{"id":"s9","profile_id":"shop-a","created_at":"2026-11-21T09:00:00.000Z","total_minor":300}',
    '[{"id":"s9i1","product_id":"p9","product_name":"Wax","qty":3,"unit_price_minor":100}]');
end $$;
select is((select stock_qty from product where id = 'p9'), 7::bigint, 'one device: a sale');
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p9-count1', 'shop-a', 'p9', 2, 9, 'correction', '2026-11-21T09:30:00.000Z');
select is((select stock_qty from product where id = 'p9'), 9::bigint, 'one device: a count');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p9-restock', 'shop-a', 'p9', 4, 'restock', '2026-11-21T10:00:00.000Z');
select is((select stock_qty from product where id = 'p9'), 13::bigint, 'one device: a restock');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p9-old-correction', 'shop-a', 'p9', -5, 'correction', '2026-11-21T10:30:00.000Z');
select is((select stock_qty from product where id = 'p9'), 8::bigint,
  'one device: an older client''s correction is still a difference');
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p9-count2', 'shop-a', 'p9', -4, 4, 'correction', '2026-11-21T11:00:00.000Z');
select is((select stock_qty from product where id = 'p9'), 4::bigint, 'one device: a second count');
-- An older client's correction from before the latest count is part of it.
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p9-late-correction', 'shop-a', 'p9', -1, 'correction', '2026-11-21T10:45:00.000Z');
select is((select stock_qty from product where id = 'p9'), 4::bigint,
  'a difference recorded before the latest count is part of the count');

-- Variants: each variant's count is its own.
insert into product (id, profile_id, name) values ('p10', 'shop-a', 'Boot');
insert into product_variant (id, product_id, profile_id, size) values
  ('v10a', 'p10', 'shop-a', '42'), ('v10b', 'p10', 'shop-a', '43');
insert into stock_movement (id, profile_id, product_id, variant_id, delta, reason, created_at) values
  ('v10a-open', 'shop-a', 'p10', 'v10a', 10, 'initial', '2026-11-22T08:00:00.000Z'),
  ('v10b-open', 'shop-a', 'p10', 'v10b', 5, 'initial', '2026-11-22T08:00:00.000Z');
insert into stock_movement (id, profile_id, product_id, variant_id, delta, counted_qty, reason, created_at) values
  ('v10a-count-a', 'shop-a', 'p10', 'v10a', -2, 8, 'correction', '2026-11-22T09:00:00.000Z');
insert into stock_movement (id, profile_id, product_id, variant_id, delta, counted_qty, reason, created_at) values
  ('v10a-count-b', 'shop-a', 'p10', 'v10a', -2, 8, 'correction', '2026-11-22T09:05:00.000Z');
select results_eq(
  $$select (select stock_qty from product_variant where id = 'v10a'),
           (select stock_qty from product_variant where id = 'v10b'),
           (select stock_qty from product where id = 'p10')$$,
  $$values (8::bigint, 5::bigint, 13::bigint)$$,
  'two counts of 8 for a variant give 8, and the product total follows');
do $$ begin
  perform record_sale(
    '{"id":"s10","profile_id":"shop-a","created_at":"2026-11-22T08:30:00.000Z","total_minor":100}',
    '[{"id":"s10i1","product_id":"p10","product_name":"Boot","variant_id":"v10a","qty":1,"unit_price_minor":100},
      {"id":"s10i2","product_id":"p10","product_name":"Boot","variant_id":"v10b","qty":1,"unit_price_minor":100}]');
end $$;
select results_eq(
  $$select (select stock_qty from product_variant where id = 'v10a'),
           (select stock_qty from product_variant where id = 'v10b')$$,
  $$values (8::bigint, 4::bigint)$$,
  'an earlier sale is part of the counted variant only');

-- Variant product to plain product on two devices, both offline at a total
-- of 7: each deletes the variants and uploads a conversion of 7.
insert into product (id, profile_id, name) values ('p11', 'shop-a', 'Cap');
insert into product_variant (id, product_id, profile_id, size) values
  ('v11a', 'p11', 'shop-a', 'S'), ('v11b', 'p11', 'shop-a', 'M');
insert into stock_movement (id, profile_id, product_id, variant_id, delta, reason, created_at) values
  ('v11a-open', 'shop-a', 'p11', 'v11a', 3, 'initial', '2026-11-23T08:00:00.000Z'),
  ('v11b-open', 'shop-a', 'p11', 'v11b', 4, 'initial', '2026-11-23T08:00:00.000Z');
-- Device A.
delete from product_variant where id in ('v11a', 'v11b');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p11-conv-a', 'shop-a', 'p11', 7, 'conversion', '2026-11-23T09:00:00.000Z');
select is((select stock_qty from product where id = 'p11'), 7::bigint, 'a conversion sets the typed stock');
-- Device B: its deletes find nothing, then its conversion arrives.
delete from product_variant where id in ('v11a', 'v11b');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p11-conv-b', 'shop-a', 'p11', 7, 'conversion', '2026-11-23T09:05:00.000Z');
select is((select stock_qty from product where id = 'p11'), 7::bigint, 'two conversions apply once');
select is((select applied from stock_movement where id = 'p11-conv-b'), 0::smallint,
  'the second conversion is kept, marked as not applied');
select is((select count(*)::int from stock_alert where product_id = 'p11'), 0, 'and it raises no stock alert');
-- A sale after the conversion still counts.
do $$ begin
  perform record_sale(
    '{"id":"s11","profile_id":"shop-a","created_at":"2026-11-23T10:00:00.000Z","total_minor":100}',
    '[{"id":"s11i1","product_id":"p11","product_name":"Cap","qty":1,"unit_price_minor":100}]');
end $$;
select is((select stock_qty from product where id = 'p11'), 6::bigint, 'a later sale comes off the converted stock');
-- The product gets variants again and loses them again: that is a new
-- conversion, applied.
insert into product_variant (id, product_id, profile_id, size) values ('v11c', 'p11', 'shop-a', 'L');
insert into stock_movement (id, profile_id, product_id, variant_id, delta, reason, created_at) values
  ('v11c-open', 'shop-a', 'p11', 'v11c', 2, 'initial', '2026-11-23T11:00:00.000Z');
delete from product_variant where id = 'v11c';
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p11-conv-c', 'shop-a', 'p11', 2, 'conversion', '2026-11-23T11:30:00.000Z');
select is((select stock_qty from product where id = 'p11'), 2::bigint,
  'a conversion after variants were added and removed again applies');
-- A conversion of 0 also counts as the one conversion.
insert into product (id, profile_id, name) values ('p12', 'shop-a', 'Hat');
insert into product_variant (id, product_id, profile_id, size) values ('v12', 'p12', 'shop-a', 'S');
insert into stock_movement (id, profile_id, product_id, variant_id, delta, reason, created_at) values
  ('v12-open', 'shop-a', 'p12', 'v12', 5, 'initial', '2026-11-23T08:00:00.000Z');
delete from product_variant where id = 'v12';
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p12-conv-a', 'shop-a', 'p12', 0, 'conversion', '2026-11-23T09:00:00.000Z'),
  ('p12-conv-b', 'shop-a', 'p12', 5, 'conversion', '2026-11-23T09:05:00.000Z');
select is((select stock_qty from product where id = 'p12'), 0::bigint,
  'a conversion to 0 is the one conversion too');
-- A count made before the conversion (in the plain days before the
-- variants) does not undo it.
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p12-old-count', 'shop-a', 'p12', 3, 3, 'correction', '2026-11-22T09:00:00.000Z');
select is((select stock_qty from product where id = 'p12'), 0::bigint,
  'a count older than the conversion changes nothing');

-- A device whose clock is ahead: its times are taken as no later than the
-- moment the server receives them, so its count cannot hide later sales.
insert into product (id, profile_id, name) values ('p13', 'shop-a', 'Lace lock');
insert into stock_movement (id, profile_id, product_id, delta, reason, created_at) values
  ('p13-open', 'shop-a', 'p13', 10, 'initial', '2026-11-20T08:00:00.000Z');
insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason, created_at) values
  ('p13-count', 'shop-a', 'p13', -2, 8, 'correction', '2099-01-01T00:00:00.000Z');
select is((select created_at from stock_movement where id = 'p13-count'), to_db_time(now()),
  'a time in the future is recorded as the time the server received it');
do $$ begin
  perform record_sale(
    '{"id":"s13","profile_id":"shop-a","total_minor":100}',
    '[{"id":"s13i1","product_id":"p13","product_name":"Lace lock","qty":1,"unit_price_minor":100}]');
end $$;
select is((select stock_qty from product where id = 'p13'), 7::bigint,
  'a sale received after a count from a clock that is ahead still comes off');

-- A count for a variant deleted elsewhere is flagged, as any movement is.
insert into stock_movement (id, profile_id, product_id, variant_id, delta, counted_qty, reason, created_at) values
  ('v11a-late-count', 'shop-a', 'p11', 'v11a', 1, 4, 'correction', '2026-11-23T12:00:00.000Z');
select results_eq(
  $$select variant_id, stock_after from stock_alert where movement_id = 'v11a-late-count'$$,
  $$values (null::text, 2::bigint)$$, 'a count for a deleted variant changes nothing and is flagged');

-- Only a correction can carry a counted number.
select throws_ok(
  $$insert into stock_movement (id, profile_id, product_id, delta, counted_qty, reason)
    values ('bad', 'shop-a', 'p1', 1, 1, 'restock')$$,
  '23514', null, 'a counted number on a restock is refused');
-- The server decides whether a movement applied.
insert into stock_movement (id, profile_id, product_id, delta, reason, applied, created_at) values
  ('p1-restock', 'shop-a', 'p1', 1, 'restock', 0, '2026-11-24T08:00:00.000Z');
select is((select stock_qty from product where id = 'p1'), 9::bigint, 'a client''s applied value is ignored');

-- Every product and variant above holds the stock its ledger gives.
select is(
  (select count(*)::int from product p
   where p.profile_id = 'shop-a'
     and not exists (select 1 from product_variant v where v.product_id = p.id)
     and p.stock_qty <> private.ledger_stock(p.id, null)),
  0, 'each plain product''s stock is what its ledger gives');
select is(
  (select count(*)::int from product_variant v
   where v.profile_id = 'shop-a' and v.stock_qty <> private.ledger_stock(v.product_id, v.id)),
  0, 'each variant''s stock is what its ledger gives');

select * from finish();
rollback;
