-- Subscription entitlement: which shops may sync and write.
--
-- A shop's monthly subscription is recorded in shop_entitlement, written only
-- by the service role (the billing webhook of a later change; until then, the
-- QA steps in docs/entitlement-setup.md). private.shop_entitled(profile_id)
-- says whether a shop's subscription is in force. It gates:
--
-- * sync: the powersync-token Edge Function (supabase/functions) issues a
--   PowerSync token only if public.sync_entitlement() allows it: the user has
--   a membership in an entitled shop, or no membership at all;
-- * writes: a member's write to a shop that is not entitled is refused, by a
--   trigger on each shop table and in record_sale, update_profile,
--   create_invite and join_shop; create_shop needs an unused subscription.
--
-- Reads stay member-based: the owner can always read and export the data.
--
-- The refusal uses SQLSTATE PT402 (PostgREST answers it with HTTP 402) and
-- the hint 'not_entitled'. Not 42501, class 22 or class 23: the app files
-- changes refused with those as never to be saved, while a change refused for
-- the subscription must wait in the device's upload queue until it renews.
-- That is also why the gate is a trigger and not a row-level security
-- condition: a policy can only refuse an insert with 42501, and it makes an
-- update or delete match no row, which the app cannot tell from a row another
-- device removed.
--
-- Every shop that exists when this migration runs gets an active entitlement
-- (source manual, expiring 2099-12-31), so no existing shop loses sync or
-- writes on deploy.

-- Table -----------------------------------------------------------------------

create table public.shop_entitlement (
  id uuid primary key default gen_random_uuid(),
  -- The shop, once one uses the subscription. Null: an unused subscription of
  -- owner_user_id, which their next create_shop takes. One shop per
  -- subscription.
  profile_id text unique references public.business_profile (id) on delete cascade,
  owner_user_id uuid references auth.users (id) on delete set null,
  status text not null
    check (status in ('active', 'grace', 'on_hold', 'paused', 'expired', 'revoked')),
  -- Staff the subscription includes (seat checks come with billing).
  staff_seats integer not null default 2 check (staff_seats >= 0),
  expires_at timestamptz not null,
  source text not null check (source in ('play', 'revenuecat', 'app_store', 'manual')),
  purchase_token text,
  updated_at timestamptz not null default now()
);

create index idx_shop_entitlement_unused on public.shop_entitlement (owner_user_id)
  where profile_id is null;

create function private.touch_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

create trigger shop_entitlement_updated_at
  before update on public.shop_entitlement
  for each row
  execute function private.touch_updated_at();

-- The owner reads their own subscriptions; nobody else, and only the service
-- role writes (it bypasses row-level security).
alter table public.shop_entitlement enable row level security;
create policy shop_entitlement_owner_select on public.shop_entitlement
  for select to authenticated
  using (owner_user_id = auth.uid());

revoke all on public.shop_entitlement from public, anon, authenticated;
grant select on public.shop_entitlement to authenticated;
grant select, insert, update, delete on public.shop_entitlement to service_role;

-- Checks ----------------------------------------------------------------------

-- How long after expires_at a subscription still counts: covers a renewal
-- that the billing webhook reports a little late.
create function private.entitlement_buffer()
returns interval
language sql
immutable
as $$
  select interval '1 hour'
$$;

-- Whether a subscription row is in force at now().
create function private.entitlement_in_force(p_status text, p_expires_at timestamptz)
returns boolean
language sql
stable
set search_path = ''
as $$
  select p_status in ('active', 'grace')
    and p_expires_at + private.entitlement_buffer() > now()
$$;

-- Whether the shop has a subscription in force.
create function private.shop_entitled(p_profile_id text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from shop_entitlement e
    where e.profile_id = p_profile_id
      and private.entitlement_in_force(e.status, e.expires_at)
  )
$$;

-- Raises PT402 (hint not_entitled) unless the shop is entitled.
create function private.require_entitled(p_profile_id text)
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  if not private.shop_entitled(p_profile_id) then
    raise exception 'The shop''s subscription is not active'
      using errcode = 'PT402', hint = 'not_entitled';
  end if;
end;
$$;

-- Write gate ------------------------------------------------------------------
-- A member's write through the API (role authenticated) to a shop that is not
-- entitled is refused. A non-member is left to row-level security (42501).
-- Writes inside server functions and foreign-key actions run as another role
-- and are not checked here: the functions check for themselves. The shop
-- column is profile_id, or the trigger's argument.

create function private.refuse_unentitled_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_shop text := to_jsonb(case tg_op when 'DELETE' then old else new end)
                   ->> coalesce(tg_argv[0], 'profile_id');
begin
  if current_user = 'authenticated' and private.is_shop_member(v_shop) then
    perform private.require_entitled(v_shop);
  end if;
  return case tg_op when 'DELETE' then old else new end;
end;
$$;

-- Named to fire before the other row triggers (they fire in name order), so a
-- refused write is refused for the subscription first.
create trigger entitlement_gate before insert or update or delete on public.product
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.product_variant
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.customer
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.sale
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.sale_item
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.expense
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.supplier
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert on public.stock_movement
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.stock_alert
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before insert or update or delete on public.code_conflict
  for each row execute function private.refuse_unentitled_write();
create trigger entitlement_gate before update on public.business_profile
  for each row execute function private.refuse_unentitled_write('id');

-- Sync token rule -------------------------------------------------------------
-- Called by the powersync-token Edge Function with the user's own token, so
-- it answers for the caller only. allowed: the user has a membership in an
-- entitled shop, or no membership at all (a new account can join or create a
-- shop, and a removed staff device syncs its now empty shop list).
-- not_entitled: the user's shops that are not entitled.

create function public.sync_entitlement()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  v_members integer;
  v_entitled integer;
  v_not_entitled jsonb;
begin
  if uid is null then
    raise exception 'Not authenticated' using errcode = 'insufficient_privilege';
  end if;
  select count(*)::integer,
         (count(*) filter (where private.shop_entitled(m.profile_id)))::integer,
         coalesce(jsonb_agg(m.profile_id order by m.profile_id)
                    filter (where not private.shop_entitled(m.profile_id)), '[]'::jsonb)
    into v_members, v_entitled, v_not_entitled
  from shop_member m
  where m.user_id = uid;
  return jsonb_build_object(
    'user_id', uid,
    'allowed', v_members = 0 or v_entitled > 0,
    'not_entitled', v_not_entitled);
end;
$$;

-- Server functions ------------------------------------------------------------
-- As before, plus the subscription check.

-- Creates a shop and makes the caller its owner. A new shop takes one of the
-- caller's unused subscriptions (shop_entitlement with no shop); without one
-- the call fails with PT402. Retrying with the id of a shop the caller owns
-- returns it, as before, without a check.
create or replace function public.create_shop(profile jsonb)
returns public.business_profile
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  r public.business_profile;
  cols text;
  v_entitlement uuid;
begin
  if uid is null then
    raise exception 'Not authenticated' using errcode = 'insufficient_privilege';
  end if;

  select * into r from business_profile where id = profile ->> 'id';
  if found then
    if private.is_shop_owner(r.id) then
      return r;
    end if;
    raise exception 'Shop % already exists', r.id using errcode = 'unique_violation';
  end if;

  select e.id into v_entitlement from shop_entitlement e
  where e.owner_user_id = uid and e.profile_id is null
    and private.entitlement_in_force(e.status, e.expires_at)
  order by e.expires_at desc, e.id
  limit 1
  for update;
  if v_entitlement is null then
    raise exception 'A new shop needs an active subscription'
      using errcode = 'PT402', hint = 'not_entitled';
  end if;

  -- The provided columns (id, name and type always), so the others take their
  -- defaults.
  select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into cols
  from pg_attribute a
  where a.attrelid = 'public.business_profile'::regclass
    and a.attnum > 0 and not a.attisdropped
    and (profile ? a.attname or a.attname in ('id', 'name', 'type'));
  execute format(
    'insert into business_profile (%1$s) select %1$s from jsonb_populate_record(null::business_profile, $1) returning *',
    cols)
  into r using profile;

  insert into shop_member (profile_id, user_id, role) values (r.id, uid, 'owner');
  update shop_entitlement set profile_id = r.id where id = v_entitlement;
  return r;
end;
$$;

-- record_sale: as in 20261204000000_staff_permissions.sql, refused (PT402) for
-- a shop that is not entitled.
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
  perform private.require_entitled(s.profile_id);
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

-- update_profile: as before, refused (PT402) for a shop that is not entitled.
create or replace function public.update_profile(profile jsonb)
returns public.business_profile
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.business_profile;
begin
  if not private.is_shop_owner(profile ->> 'id') then
    raise exception 'Only the shop owner can update the profile'
      using errcode = 'insufficient_privilege';
  end if;
  perform private.require_entitled(profile ->> 'id');

  select * into r from business_profile where id = profile ->> 'id' for update;
  r := jsonb_populate_record(r, profile - 'id' - 'created_at');
  update business_profile set
    name = r.name,
    type = r.type,
    currency = r.currency,
    tax_label = r.tax_label,
    theme_color = r.theme_color,
    variant_support = r.variant_support,
    expiry_tracking = r.expiry_tracking,
    allow_oversell = r.allow_oversell,
    currency_decimals = r.currency_decimals
  where id = r.id
  returning * into r;
  return r;
end;
$$;

-- create_invite: as before, refused (PT402) for a shop that is not entitled.
create or replace function public.create_invite(profile_id text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  -- 32 symbols without 0/O/1/I, so a byte maps to one symbol uniformly.
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  b bytea;
  v_code text;
  i integer;
begin
  if not private.is_shop_owner(create_invite.profile_id) then
    raise exception 'Only the shop owner can invite'
      using errcode = 'insufficient_privilege';
  end if;
  perform private.require_entitled(create_invite.profile_id);

  loop
    -- Random bytes of a v4 UUID, skipping the version and variant bytes.
    b := uuid_send(gen_random_uuid());
    v_code := '';
    foreach i in array array[0, 1, 2, 3, 4, 5, 9, 10, 11, 12] loop
      v_code := v_code || substr(alphabet, get_byte(b, i) % 32 + 1, 1);
    end loop;
    begin
      insert into shop_invite (code, profile_id, created_by, expires_at)
      values (v_code, create_invite.profile_id, auth.uid(),
              to_db_time(now() + interval '7 days'));
      return v_code;
    exception when unique_violation then
      -- Code collision: try another.
    end;
  end loop;
end;
$$;

-- join_shop: as before; a valid invite to a shop that is not entitled is
-- refused (PT402) and stays unused. A caller who is already a member still
-- gets the shop back.
create or replace function public.join_shop(code text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  inv public.shop_invite;
begin
  if uid is null then
    raise exception 'Not authenticated' using errcode = 'insufficient_privilege';
  end if;

  select * into inv from shop_invite
  where shop_invite.code = upper(btrim(join_shop.code))
  for update;
  if found and private.is_shop_member(inv.profile_id) then
    return inv.profile_id;
  end if;
  if not found or inv.used_at is not null or inv.expires_at <= to_db_time(now()) then
    raise exception 'Invite code is invalid or expired'
      using errcode = 'invalid_parameter_value';
  end if;
  perform private.require_entitled(inv.profile_id);

  insert into shop_member (profile_id, user_id, role) values (inv.profile_id, uid, 'staff');
  update shop_invite set used_by = uid, used_at = to_db_time(now())
  where shop_invite.code = inv.code;
  return inv.profile_id;
end;
$$;

-- Existing shops ----------------------------------------------------------------
-- Gives every shop without a subscription row an active one (source manual,
-- expiring 2099-12-31), owned by the shop's owner. Run once below, so no shop
-- that exists at deploy loses sync or writes. Safe to run again.

create function private.grant_existing_shops_entitlement()
returns integer
language sql
security definer
set search_path = public
as $$
  with added as (
    insert into shop_entitlement (profile_id, owner_user_id, status, staff_seats, expires_at, source)
    select b.id,
           (select m.user_id from shop_member m
            where m.profile_id = b.id and m.role = 'owner'
            order by m.created_at, m.user_id limit 1),
           'active', 2, timestamptz '2099-12-31 00:00:00+00', 'manual'
    from business_profile b
    where not exists (select 1 from shop_entitlement e where e.profile_id = b.id)
    returning 1
  )
  select count(*)::integer from added
$$;

select private.grant_existing_shops_entitlement();

-- Privileges ------------------------------------------------------------------

revoke all on function
  private.touch_updated_at(), private.entitlement_buffer(),
  private.entitlement_in_force(text, timestamptz), private.shop_entitled(text),
  private.require_entitled(text), private.refuse_unentitled_write(),
  private.grant_existing_shops_entitlement(), public.sync_entitlement()
  from public, anon;
-- The write gate runs as the caller, so the caller needs these.
grant execute on function
  private.entitlement_buffer(), private.entitlement_in_force(text, timestamptz),
  private.shop_entitled(text), private.require_entitled(text), public.sync_entitlement()
  to authenticated;
revoke all on function private.grant_existing_shops_entitlement() from authenticated;
