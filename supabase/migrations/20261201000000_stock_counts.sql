-- Stock counts and variant-to-plain conversions made offline on several
-- devices.
--
-- Before this, every movement was a relative change. A count uploaded the
-- difference from the device's own copy, so two devices that both counted a
-- product at 8 while offline (stock 10) each sent -2, and the stock ended at
-- 6. A conversion uploaded the whole typed stock, so the same conversion made
-- on two devices added it twice.
--
-- The rule now:
--
-- * A count is a 'correction' that carries the counted number in
--   counted_qty. It sets the stock to that number plus the relative movements
--   (sales, restocks, opening stock, corrections without counted_qty)
--   recorded at or after the count's time. A count older than the latest
--   count already applied changes nothing, and a relative movement older than
--   it changes nothing either: the count already includes it.
-- * A 'conversion' applies once each time a product loses its last variant.
--   The same conversion from a second device changes nothing. An applied
--   conversion also sets the stock, like a count.
-- * Sales, restocks and the opening stock stay relative.
--
-- Older clients send corrections without counted_qty: they stay relative
-- differences.
--
-- Times: a movement's time is its created_at, which the device sets. A sale's
-- movements take the sale's time (record_sale used to leave the upload time).
-- A time later than the moment the server receives the movement is recorded
-- as that moment, so a device whose clock runs ahead cannot make its count
-- hide sales recorded after it reached the server.
--
-- The stock_movement_apply trigger now runs before the insert, so each row of
-- one insert statement is applied in turn, seeing the ones before it. It
-- skips a row whose id already exists, so a retried upload (on conflict do
-- nothing) still changes nothing. Its stock_alert rows now reference a
-- movement row that the statement inserts just after, so that foreign key is
-- checked at commit.

alter table public.stock_movement
  -- The stock the user counted, on a count ('correction'). delta then holds
  -- the difference from the device's copy, for older servers and history.
  add column counted_qty bigint,
  -- Set by the server: 1 if the movement changed stock when it was recorded
  -- (a count that found the stock unchanged included), 0 if not: an older
  -- count or sale already included in a count, a conversion already applied,
  -- or a product or variant that no longer matches. Rows from before this
  -- column are taken as applied.
  add column applied smallint not null default 1 check (applied in (0, 1)),
  add constraint stock_movement_counted_qty_check
    check (counted_qty is null or reason = 'correction');

alter table public.stock_alert
  alter constraint stock_alert_movement_id_fkey deferrable initially deferred;

-- A product whose last variant was removed and whose conversion has not yet
-- arrived. Written by product_variant_stock; a conversion applies only while
-- its product is here (or, for products whose variants were removed before
-- this table, when the product has no applied conversion yet).
create table private.conversion_due (
  product_id text primary key references public.product (id) on delete cascade
);

-- A movement's time, or null if created_at is not a time.
create function private.movement_time(p_created_at text)
returns timestamptz
language plpgsql
stable
as $$
begin
  return p_created_at::timestamptz;
exception when others then
  return null;
end;
$$;

-- A count or an applied conversion: it sets the stock rather than changing it.
create function private.is_stock_reset(p_reason text, p_counted_qty bigint)
returns boolean
language sql
immutable
as $$
  select p_reason = 'conversion' or (p_reason = 'correction' and p_counted_qty is not null)
$$;

-- The latest applied count or conversion of a variant (p_variant set) or of a
-- product without variants: its time, id and the stock it set.
create function private.latest_stock_reset(p_product text, p_variant text,
  out at timestamptz, out id text, out value bigint)
language sql
stable
security definer
set search_path = public
as $$
  select m.created_at::timestamptz, m.id, coalesce(m.counted_qty, m.delta)
  from stock_movement m
  where m.product_id = p_product
    and m.variant_id is not distinct from p_variant
    and m.applied = 1
    and private.is_stock_reset(m.reason, m.counted_qty)
  order by m.created_at::timestamptz desc, m.id desc
  limit 1
$$;

-- The sum of the applied relative movements of a variant or a product without
-- variants recorded at or after p_since (all of them if null).
create function private.relative_stock_since(p_product text, p_variant text, p_since timestamptz)
returns bigint
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(sum(m.delta), 0)::bigint
  from stock_movement m
  where m.product_id = p_product
    and m.variant_id is not distinct from p_variant
    and m.applied = 1
    and not private.is_stock_reset(m.reason, m.counted_qty)
    and (p_since is null or m.created_at::timestamptz >= p_since)
$$;

-- The stock the ledger gives a variant (p_variant set) or a product without
-- variants: the latest applied count or conversion plus the applied relative
-- movements recorded at or after it. For a product that had variants, this
-- holds from its conversion on.
create function private.ledger_stock(p_product text, p_variant text)
returns bigint
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(r.value, 0) + private.relative_stock_since(p_product, p_variant, r.at)
  from private.latest_stock_reset(p_product, p_variant) r
$$;

-- Applies a new stock_movement row once, before it is inserted (a retried id
-- is skipped). A movement with a variant changes that variant
-- (product_variant_stock then updates the product); one without a variant
-- changes a product that has no variants. Never raises for stock reasons:
--   * a product not in the movement's shop: nothing applied, no alert (it
--     cannot reference the product);
--   * a variant that is not the product's (deleted, or the product is now
--     plain), or no variant for a product with variants: nothing applied, a
--     stock_alert with variant_id null and the product's stock;
--   * an older count or relative movement than the latest applied count or
--     conversion, or a conversion already applied: nothing applied, no alert;
--   * stock below zero while allow_oversell is 0: applied, and a stock_alert.
create or replace function private.apply_stock_movement()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_allow_oversell smallint;
  v_target boolean;
  v_reset boolean;
  v_latest record;
  v_at timestamptz;
  v_variant text;
  v_stock bigint;
  v_sale text;
begin
  -- Serialise stock changes per shop (record_sale already holds this lock).
  select allow_oversell into v_allow_oversell
  from business_profile where id = new.profile_id
  for no key update;

  -- A retried upload: the insert does nothing (or fails), so apply nothing.
  if exists (select 1 from stock_movement m where m.id = new.id) then
    return new;
  end if;

  if new.reason = 'sale' and new.sale_id is not null then
    select private.movement_time(s.created_at) into v_at
    from sale s where s.id = new.sale_id and s.profile_id = new.profile_id;
  end if;
  v_at := least(coalesce(v_at, private.movement_time(new.created_at), now()), now());
  new.created_at := to_db_time(v_at);
  new.applied := 0;

  if not exists (
    select 1 from product p where p.id = new.product_id and p.profile_id = new.profile_id
  ) then
    return new;
  end if;

  if new.variant_id is not null then
    v_target := exists (
      select 1 from product_variant v where v.id = new.variant_id and v.product_id = new.product_id
    );
  else
    -- Lock the product before checking for variants: a concurrent variant
    -- insert does not take the shop lock, and its product_variant_stock
    -- recompute must run after this change, not be overwritten by it.
    perform 1 from product p where p.id = new.product_id for no key update;
    v_target := not exists (select 1 from product_variant v where v.product_id = new.product_id);
  end if;

  if not v_target then
    select s.id into v_sale from sale s
    where s.id = new.sale_id and s.profile_id = new.profile_id;
    insert into stock_alert (profile_id, product_id, variant_id, movement_id, sale_id, stock_after)
    select new.profile_id, p.id, null, new.id, v_sale, p.stock_qty
    from product p where p.id = new.product_id;
    return new;
  end if;

  if new.reason = 'conversion' then
    delete from private.conversion_due d where d.product_id = new.product_id;
    -- Not due: this product's conversion was already applied (by another
    -- device). Products whose variants were removed before conversion_due
    -- existed are due until their first conversion.
    if not found and exists (
      select 1 from stock_movement m
      where m.product_id = new.product_id and m.reason = 'conversion' and m.applied = 1
    ) then
      return new;
    end if;
  end if;

  v_reset := private.is_stock_reset(new.reason, new.counted_qty);
  select * into v_latest from private.latest_stock_reset(new.product_id, new.variant_id);
  if v_latest.at is not null then
    if v_reset and (v_at, new.id) < (v_latest.at, v_latest.id) then
      return new;
    elsif not v_reset and v_at < v_latest.at then
      return new;
    end if;
  end if;
  new.applied := 1;

  if v_reset then
    v_stock := coalesce(new.counted_qty, new.delta)
      + private.relative_stock_since(new.product_id, new.variant_id, v_at);
  end if;

  if new.variant_id is not null then
    update product_variant v
    set stock_qty = case when v_reset then v_stock else v.stock_qty + new.delta end
    where v.id = new.variant_id
    returning v.id, v.stock_qty into v_variant, v_stock;
  else
    update product p
    set stock_qty = case when v_reset then v_stock else p.stock_qty + new.delta end,
        updated_at = to_db_time(now())
    where p.id = new.product_id
    returning p.stock_qty into v_stock;
  end if;

  if v_allow_oversell = 0 and v_stock < 0 then
    select s.id into v_sale from sale s
    where s.id = new.sale_id and s.profile_id = new.profile_id;
    insert into stock_alert (profile_id, product_id, variant_id, movement_id, sale_id, stock_after)
    values (new.profile_id, new.product_id, v_variant, new.id, v_sale, v_stock);
  end if;
  return new;
end;
$$;

drop trigger stock_movement_apply on public.stock_movement;
create trigger stock_movement_apply
  before insert on public.stock_movement
  for each row
  execute function private.apply_stock_movement();

-- Variant stock total, as before, plus: a product left with no variants by a
-- delete or a move is due one conversion.
create or replace function private.sync_variant_product_stock()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_products text[];
  v_product text;
begin
  if tg_op = 'INSERT' then
    v_products := array[new.product_id];
  elsif tg_op = 'DELETE' then
    v_products := array[old.product_id];
  else
    v_products := array[old.product_id, new.product_id];
  end if;
  for v_product in select distinct x from unnest(v_products) x loop
    perform 1 from public.product where id = v_product for no key update;
    update public.product p
    set stock_qty = (select coalesce(sum(v.stock_qty), 0) from public.product_variant v
                     where v.product_id = p.id),
        updated_at = public.to_db_time(now())
    where p.id = v_product;
  end loop;
  if tg_op <> 'INSERT' then
    insert into private.conversion_due (product_id)
    select p.id from public.product p
    where p.id = old.product_id
      and not exists (select 1 from public.product_variant v where v.product_id = p.id)
    on conflict (product_id) do nothing;
  end if;
  return null;
end;
$$;
