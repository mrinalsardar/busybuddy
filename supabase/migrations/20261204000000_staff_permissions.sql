-- Staff permissions enforced on the server.
--
-- The app hides from staff what only the owner may do, but members called the
-- API with the same rights whoever they were. Now, for a staff member (a
-- member of the shop who is not its owner) calling the API:
--
-- * Sales: recorded only through record_sale. A direct insert, update or
--   delete of a sale or a sale line is refused (42501). The owner keeps every
--   ability.
-- * Cost prices: only the owner sets them. A staff write of
--   product.cost_price_minor is ignored, like stock_qty (a product staff add
--   starts at 0), and record_sale takes a staff sale line's cost from the
--   product on the server. sale_item.cost_price_minor is not readable through
--   the API (record_sale writes it). The sync rules
--   (powersync/sync-rules.yaml) send the cost columns to the owner's devices
--   only. product.cost_price_minor stays readable through the API until every
--   device uploads products without reading it back; see "Access rules" in
--   supabase/README.md.
-- * Products: only the owner deletes one; staff archive.
-- * Expenses: only the owner deletes one.
-- * Stock movements: created_by is always the caller. A 'sale' movement comes
--   only from record_sale. A staff movement's or sale's time is kept within
--   the back-date window (private.staff_backdate_window) and never before
--   the member joined.
-- * Product images: staff delete only a picture that no product uses (one
--   that was replaced, removed or archived away).
--
-- A refused write raises 42501 rather than matching no row, so the app records
-- a change an older version queued as not saved online, instead of dropping it.
--
-- Writes made inside server functions and foreign-key actions (current_user
-- is then the table or function owner, not authenticated) are not limited:
-- record_sale writes sale lines, and deleting a customer clears it from its
-- sales.

-- Helpers ---------------------------------------------------------------------

-- How far before the moment the server receives it a staff member's stock
-- movement or sale may be dated. Devices work offline, so a movement keeps
-- its device time within this window (counts and sales are ordered by it);
-- an earlier time is stored as the window's start. The owner's times are not
-- limited.
create function private.staff_backdate_window()
returns interval
language sql
immutable
as $$
  select interval '7 days'
$$;

-- True when the caller writes through the API (role authenticated) as a
-- member of the shop who is not its owner. Row-level security refuses
-- non-members. Security invoker on purpose: current_user is the caller's role.
create function private.is_staff_caller(p_profile_id text)
returns boolean
language sql
stable
set search_path = ''
as $$
  select current_user = 'authenticated'
    and private.is_shop_member(p_profile_id)
    and not private.is_shop_owner(p_profile_id)
$$;

-- The time to store for a staff member's movement or sale dated p_created_at:
-- not later than now, not earlier than the back-date window's start or the
-- caller's joining of the shop. A value that is not a time is stored as now.
create function private.staff_time(p_profile_id text, p_created_at text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select to_db_time(greatest(
    least(coalesce(private.movement_time(p_created_at), now()), now()),
    now() - private.staff_backdate_window(),
    (select private.movement_time(m.created_at) from shop_member m
     where m.profile_id = p_profile_id and m.user_id = auth.uid())))
$$;

-- Whether a product of any shop uses the image at p_path.
create function private.image_in_use(p_path text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from product where image_path = p_path)
$$;

-- Owner-only writes -------------------------------------------------------------
-- Refuses the write (42501, message in the trigger's argument) for a staff
-- caller. Row-level security refuses non-members (an insert) or hides the
-- rows of other shops (an update or delete).

create function private.refuse_staff_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if private.is_staff_caller(case tg_op when 'INSERT' then new.profile_id else old.profile_id end) then
    raise exception '%', tg_argv[0] using errcode = 'insufficient_privilege';
  end if;
  return case tg_op when 'DELETE' then old else new end;
end;
$$;

create trigger sale_owner_only
  before insert or update or delete on public.sale
  for each row
  execute function private.refuse_staff_write('Staff record sales through record_sale and cannot change or delete them');

create trigger sale_item_owner_only
  before insert or update or delete on public.sale_item
  for each row
  execute function private.refuse_staff_write('Staff record sales through record_sale and cannot change or delete them');

create trigger product_delete_owner_only
  before delete on public.product
  for each row
  execute function private.refuse_staff_write('Only the shop owner can delete a product; archive it instead');

create trigger expense_delete_owner_only
  before delete on public.expense
  for each row
  execute function private.refuse_staff_write('Only the shop owner can delete an expense');

-- Cost prices -------------------------------------------------------------------
-- A staff write of cost_price_minor is ignored rather than refused, so the
-- rest of the edit (a price change, say) still applies: a product added by
-- staff starts at 0, an edit keeps the cost.

create function private.guard_cost_price()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if private.is_staff_caller(new.profile_id) then
      new.cost_price_minor := 0;
    end if;
  elsif private.is_staff_caller(old.profile_id) then
    new.cost_price_minor := old.cost_price_minor;
  end if;
  return new;
end;
$$;

create trigger product_cost_price_guard
  before insert or update on public.product
  for each row
  execute function private.guard_cost_price();

-- record_sale writes the sale lines, so the API need not read their cost.
revoke select on public.sale_item from authenticated;
grant select (id, sale_id, profile_id, product_id, product_name, variant_id, qty, unit_price_minor)
  on public.sale_item to authenticated;

-- Stock movements -------------------------------------------------------------
-- Runs before stock_movement_apply (triggers fire in name order), which then
-- applies the movement at the time set here.

create function private.stock_movement_caller()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if auth.uid() is not null then
    new.created_by := auth.uid();
  end if;
  if new.reason = 'sale' and current_user = 'authenticated' then
    raise exception 'Sale movements are written only by record_sale'
      using errcode = 'insufficient_privilege';
  end if;
  if private.is_staff_caller(new.profile_id) then
    new.created_at := private.staff_time(new.profile_id, new.created_at);
  end if;
  return new;
end;
$$;

create trigger stock_movement_actor
  before insert on public.stock_movement
  for each row
  execute function private.stock_movement_caller();

comment on column public.stock_movement.created_by is
  'The user who recorded the movement: always the caller, set by stock_movement_actor.';

-- record_sale -----------------------------------------------------------------
-- As before, plus for a caller who is not the owner: the sale's time is kept
-- within the back-date window (private.staff_time), and each line's cost is the
-- product's cost on the server, whatever the device sent.

create or replace function public.record_sale(sale jsonb, items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s public.sale;
  v_owner boolean;
  v_sale_id text;
  v_existing_profile text;
  v_alerts integer;
begin
  if auth.uid() is null then
    raise exception 'Not authenticated' using errcode = 'insufficient_privilege';
  end if;
  if items is null or jsonb_typeof(items) <> 'array' then
    raise exception 'items must be a JSON array' using errcode = 'invalid_parameter_value';
  end if;

  s := jsonb_populate_record(null::public.sale, sale);
  if s.id is null or s.profile_id is null then
    raise exception 'sale.id and sale.profile_id are required'
      using errcode = 'invalid_parameter_value';
  end if;
  if not private.is_shop_member(s.profile_id) then
    raise exception 'Not a member of shop %', s.profile_id
      using errcode = 'insufficient_privilege';
  end if;
  v_owner := private.is_shop_owner(s.profile_id);

  -- Lock the shop row: serialises sales per shop (no deadlocks between
  -- concurrent stock updates). NO KEY UPDATE does not block foreign-key checks
  -- from other writes to the shop's tables.
  perform 1 from business_profile where id = s.profile_id for no key update;

  -- The sale already happened, so a reference another device has since
  -- deleted must not make it fail: drop it, as ON DELETE SET NULL would have.
  if s.customer_id is not null and not exists (
    select 1 from customer c where c.id = s.customer_id and c.profile_id = s.profile_id
  ) then
    s.customer_id := null;
  end if;

  insert into public.sale (
    id, profile_id, customer_id, created_at, subtotal_minor, tax_amount_minor,
    discount_minor, total_minor, payment_method
  ) values (
    s.id, s.profile_id, s.customer_id,
    case when v_owner then coalesce(s.created_at, to_db_time(now()))
         else private.staff_time(s.profile_id, s.created_at) end,
    coalesce(s.subtotal_minor, 0), coalesce(s.tax_amount_minor, 0),
    coalesce(s.discount_minor, 0), coalesce(s.total_minor, 0),
    coalesce(s.payment_method, 'cash')
  )
  on conflict (id) do nothing
  returning id into v_sale_id;

  if v_sale_id is null then
    select profile_id into v_existing_profile from public.sale where id = s.id;
    if v_existing_profile is distinct from s.profile_id then
      raise exception 'Sale % belongs to another shop', s.id
        using errcode = 'unique_violation';
    end if;
    return jsonb_build_object('sale_id', s.id, 'duplicate', true, 'stock_alerts', 0);
  end if;

  insert into sale_item (
    id, sale_id, profile_id, product_id, product_name, variant_id, qty,
    unit_price_minor, cost_price_minor
  )
  select i.id, v_sale_id, s.profile_id, i.product_id, i.product_name,
         -- A variant that no longer exists for the product is dropped.
         v.id,
         coalesce(i.qty, 1), coalesce(i.unit_price_minor, 0),
         -- Staff devices do not have the cost.
         case when v_owner then coalesce(i.cost_price_minor, 0)
              else coalesce(p.cost_price_minor, 0) end
  from jsonb_populate_recordset(null::public.sale_item, items) i
  left join product_variant v
    on v.id = i.variant_id and v.product_id = i.product_id and v.profile_id = s.profile_id
  left join product p
    on p.id = i.product_id and p.profile_id = s.profile_id;

  -- A dropped variant is null here, so its line is flagged by
  -- stock_movement_apply (product with variants) or decrements the product
  -- (now a plain product). A movement the device already uploaded under the
  -- same id is not applied again.
  insert into stock_movement (id, profile_id, product_id, variant_id, delta, reason, sale_id)
  select 'sale:' || si.id, s.profile_id, si.product_id, si.variant_id, -si.qty, 'sale', v_sale_id
  from sale_item si
  where si.sale_id = v_sale_id
  order by si.id
  on conflict (id) do nothing;

  select count(*)::integer into v_alerts from stock_alert where sale_id = v_sale_id;

  return jsonb_build_object('sale_id', v_sale_id, 'duplicate', false, 'stock_alerts', v_alerts);
end;
$$;

revoke all on function
  private.staff_backdate_window(), private.is_staff_caller(text), private.staff_time(text, text),
  private.image_in_use(text)
  from public, anon;
grant execute on function
  private.staff_backdate_window(), private.is_staff_caller(text), private.staff_time(text, text),
  private.image_in_use(text)
  to authenticated;

-- Product images --------------------------------------------------------------
-- Staff delete a picture only once no product uses it: the app deletes the old
-- file after a picture is replaced or removed or its product archived, and it
-- uploads that row change first. The owner deletes any of the shop's pictures.
-- Skipped where Storage is not installed, like 20261124000000_product_images.

do $migration$
begin
  if to_regclass('storage.objects') is null then
    raise notice 'Storage is not installed: product-images delete policy skipped';
    return;
  end if;

  drop policy if exists product_images_delete on storage.objects;
  create policy product_images_delete on storage.objects
    for delete to authenticated
    using (
      bucket_id = 'product-images'
      and (storage.foldername(name))[1] in (select private.my_shop_ids())
      and (private.is_shop_owner((storage.foldername(name))[1]) or not private.image_in_use(name))
    );
end
$migration$;
