-- Currency fixed at shop creation.
--
-- Amounts are stored as bare minor units in the shop's currency and decimals.
-- The previous lock (business_profile_currency_lock) refused a change only
-- once the shop had products or sales on the server, so a change made before
-- another device's first product or sale uploaded silently rescaled that
-- device's amounts. Now currency and currency_decimals are set by create_shop
-- and never change afterwards, for every role, whether or not rows exist.
-- The trigger and its condition stay as they were; only the check changes.
-- Existing shops keep their current values.
--
-- create_shop used to insert a defaulted row and then update it with the given
-- values, which the trigger now refuses, so it inserts the row in one statement.

create or replace function private.enforce_currency_lock()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  raise exception 'Currency is fixed once the shop is created'
    using errcode = 'check_violation';
end;
$$;

comment on function private.enforce_currency_lock() is
  'business_profile_currency_lock: currency and currency_decimals never change after create_shop.';

-- Creates a shop and makes the caller its owner. profile holds business_profile
-- columns; omitted ones take the column default. Retrying with the same id
-- returns the existing shop to its owner instead of failing.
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
  return r;
end;
$$;
