-- Monthly subscription billing: staff seats, suspended staff, and the
-- RevenueCat webhook's mapping to shop_entitlement.
--
-- * Seats. A subscription includes staff_seats staff (2, or the tier bought:
--   owner + 2 / 5 / 10 / 20). join_shop refuses a join when every seat is
--   taken, and create_invite refuses a code when the staff plus the unused,
--   unexpired codes already fill the seats (SQLSTATE 22023, hint seat_limit).
--   Both are called by the app directly, never from its upload queue.
-- * Suspension. shop_member.suspended_at marks a staff member who has no seat
--   after a smaller tier took effect. A suspended member is not a member for
--   row-level security (private.my_shop_ids, is_shop_member), for the sync
--   token rule (sync_entitlement) and for the sync rules
--   (powersync/sync-rules.yaml), so their device loses the shop, like a
--   removed member's. Their unsent changes come back refused (42501). A seat
--   that comes back clears suspended_at: no new invite is needed.
--   private.apply_seat_limit picks who keeps a seat: the staff the owner chose
--   (choose_staff_to_keep), then those not suspended, then the longest
--   joined. So a downgrade suspends the most recently joined staff unless the
--   owner chose.
-- * Billing. The revenuecat-webhook Edge Function passes each RevenueCat event
--   to apply_revenuecat_event (service role only). Events are de-duplicated by
--   id (billing_event) and an event older than the last one applied to the
--   subscription changes nothing, so retries and out-of-order deliveries are
--   safe. The RevenueCat app user id is the Supabase user id of the shop
--   owner. Each owner has one RevenueCat subscription row (source
--   revenuecat); it stays unused (no profile_id) until create_shop takes it
--   or claim_subscription attaches it to an existing shop of the owner.
--   Upgrades take effect at once; a downgrade is recorded as pending
--   (pending_staff_seats, pending_from) and takes effect at the renewal that
--   bills the smaller tier.
-- * Retention. When a subscription stops being in force, retain_until records
--   when the server may delete the shop's data (90 days later). Nothing
--   deletes it yet.

-- Suspended staff ---------------------------------------------------------------

alter table public.shop_member add column suspended_at text;

create or replace function private.my_shop_ids()
returns setof text
language sql
stable
security definer
set search_path = public
as $$
  select profile_id from public.shop_member where user_id = auth.uid() and suspended_at is null
$$;

create or replace function private.is_shop_member(p_profile_id text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.shop_member
    where profile_id = p_profile_id and user_id = auth.uid() and suspended_at is null
  )
$$;

-- Subscription columns ----------------------------------------------------------

alter table public.shop_entitlement
  -- The store product last billed, e.g. busybuddy_shop:team-5.
  add column product_id text,
  -- A downgrade bought but not yet in effect: the seats from pending_from.
  add column pending_staff_seats integer check (pending_staff_seats >= 0),
  add column pending_from timestamptz,
  -- Staff the owner chose to keep when seats run short (choose_staff_to_keep).
  add column keep_staff uuid[] not null default '{}',
  -- False once the owner cancelled: the subscription ends at expires_at.
  add column will_renew boolean,
  -- Time of the last billing event applied (out-of-order events are skipped).
  add column event_at timestamptz,
  -- Set when the subscription stops being in force: the server keeps the
  -- shop's data until then. Cleared when it is in force again.
  add column retain_until timestamptz,
  -- Why the subscription ended, when not by the store's status: 'transfer'
  -- (the store purchase moved to another app user).
  add column ended_reason text;

-- One RevenueCat subscription per owner account (one shop per subscription).
create unique index shop_entitlement_revenuecat_owner on public.shop_entitlement (owner_user_id)
  where source = 'revenuecat';

-- How long the server keeps a shop's data after its subscription lapsed.
create function private.retention_period()
returns interval
language sql
immutable
as $$
  select interval '90 days'
$$;

-- Seats -------------------------------------------------------------------------

-- Gives the shop's staff the shop's seats: the first staff_seats of them keep
-- (or get back) access, the others are suspended. Order: the staff the owner
-- chose (keep_staff), then those not suspended, then the longest joined. Does
-- nothing for a shop without a subscription row.
create function private.apply_seat_limit(p_profile_id text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_seats integer;
  v_keep uuid[];
begin
  select e.staff_seats, e.keep_staff into v_seats, v_keep
  from shop_entitlement e where e.profile_id = p_profile_id;
  if not found then
    return;
  end if;
  with ranked as (
    select m.user_id,
           row_number() over (
             order by (m.user_id = any (v_keep)) desc, (m.suspended_at is null) desc, m.created_at, m.user_id
           ) as n
    from shop_member m
    where m.profile_id = p_profile_id and m.role = 'staff'
  )
  update shop_member m
  set suspended_at = case when r.n <= v_seats then null else to_db_time(now()) end
  from ranked r
  where m.profile_id = p_profile_id and m.user_id = r.user_id
    and (m.suspended_at is null) is distinct from (r.n <= v_seats);
end;
$$;

-- Staff of the shop who hold a seat.
create function private.active_staff_count(p_profile_id text)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::integer from shop_member m
  where m.profile_id = p_profile_id and m.role = 'staff' and m.suspended_at is null
$$;

create function private.staff_seats(p_profile_id text)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((select e.staff_seats from shop_entitlement e where e.profile_id = p_profile_id), 0)
$$;

-- Raises 22023 with hint seat_limit.
create function private.raise_seat_limit(p_seats integer)
returns void
language plpgsql
as $$
begin
  raise exception 'All % staff seats of the shop are in use', p_seats
    using errcode = 'invalid_parameter_value', hint = 'seat_limit';
end;
$$;

-- create_invite: as in 20261207000000_shop_entitlement.sql, and refused
-- (22023, hint seat_limit) when the staff with a seat plus the unused,
-- unexpired codes already fill the seats, so a code handed out can be used.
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
  v_seats integer;
begin
  if not private.is_shop_owner(create_invite.profile_id) then
    raise exception 'Only the shop owner can invite'
      using errcode = 'insufficient_privilege';
  end if;
  perform private.require_entitled(create_invite.profile_id);

  -- Serialises seat counting with join_shop (the lock record_sale uses).
  perform 1 from business_profile where id = create_invite.profile_id for no key update;
  v_seats := private.staff_seats(create_invite.profile_id);
  if private.active_staff_count(create_invite.profile_id) + (
       select count(*)::integer from shop_invite si
       where si.profile_id = create_invite.profile_id
         and si.used_at is null and si.expires_at > to_db_time(now())
     ) >= v_seats then
    perform private.raise_seat_limit(v_seats);
  end if;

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

-- join_shop: as before, and refused (22023, hint seat_limit) when every seat
-- is taken; the invite then stays unused. A suspended member who joins again
-- gets their seat back when one is free.
create or replace function public.join_shop(code text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  inv public.shop_invite;
  v_seats integer;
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

  perform 1 from business_profile where id = inv.profile_id for no key update;
  v_seats := private.staff_seats(inv.profile_id);
  if private.active_staff_count(inv.profile_id) >= v_seats then
    perform private.raise_seat_limit(v_seats);
  end if;

  insert into shop_member (profile_id, user_id, role) values (inv.profile_id, uid, 'staff')
  on conflict (profile_id, user_id) do update set suspended_at = null;
  update shop_invite set used_by = uid, used_at = to_db_time(now())
  where shop_invite.code = inv.code;
  return inv.profile_id;
end;
$$;

-- list_members: as in 20261203000000_shop_staff_management.sql, plus when a
-- member was suspended (null: has access).
drop function public.list_members(text);
create function public.list_members(profile_id text)
returns table (user_id uuid, email text, role text, created_at text, suspended_at text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not private.is_shop_owner(list_members.profile_id) then
    raise exception 'Only the shop owner can see the staff list'
      using errcode = 'insufficient_privilege';
  end if;
  return query
    select m.user_id, u.email::text, m.role, m.created_at, m.suspended_at
    from shop_member m
    left join auth.users u on u.id = m.user_id
    where m.profile_id = list_members.profile_id
    order by m.created_at, m.user_id;
end;
$$;

-- The shop's seats for the owner's Staff screen.
create function public.shop_seats(profile_id text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  e public.shop_entitlement;
begin
  if not private.is_shop_owner(shop_seats.profile_id) then
    raise exception 'Only the shop owner can see the seats'
      using errcode = 'insufficient_privilege';
  end if;
  select * into e from shop_entitlement x where x.profile_id = shop_seats.profile_id;
  return jsonb_build_object(
    'staff_seats', coalesce(e.staff_seats, 0),
    'staff', private.active_staff_count(shop_seats.profile_id),
    'suspended', (select count(*)::integer from shop_member m
                  where m.profile_id = shop_seats.profile_id and m.role = 'staff'
                    and m.suspended_at is not null),
    'invites', (select count(*)::integer from shop_invite si
                where si.profile_id = shop_seats.profile_id
                  and si.used_at is null and si.expires_at > to_db_time(now())),
    'pending_staff_seats', e.pending_staff_seats,
    'pending_from', e.pending_from,
    'keep_staff', to_jsonb(coalesce((select array_agg(m.user_id) from shop_member m
                                    where m.profile_id = shop_seats.profile_id and m.role = 'staff'
                                      and m.user_id = any (e.keep_staff)), '{}')),
    'status', e.status,
    'expires_at', e.expires_at,
    'will_renew', e.will_renew,
    'product_id', e.product_id);
end;
$$;

-- Owner only: the staff who keep their seat when the seats run short, e.g.
-- before a smaller tier takes effect. At most the seats there will be (the
-- pending tier's, else the current), all staff of the shop (22023 otherwise).
-- Applied at once: chosen staff who were suspended get their seat back if
-- one is free, and the others give way to them.
create function public.choose_staff_to_keep(profile_id text, user_ids uuid[])
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  e public.shop_entitlement;
  v_ids uuid[] := coalesce((select array_agg(distinct x) from unnest(user_ids) x), '{}');
  v_limit integer;
begin
  if not private.is_shop_owner(choose_staff_to_keep.profile_id) then
    raise exception 'Only the shop owner can choose who keeps a seat'
      using errcode = 'insufficient_privilege';
  end if;
  select * into e from shop_entitlement x where x.profile_id = choose_staff_to_keep.profile_id for update;
  if not found then
    raise exception 'The shop has no subscription' using errcode = 'PT402', hint = 'not_entitled';
  end if;
  if exists (
    select 1 from unnest(v_ids) id
    where not exists (select 1 from shop_member m
                      where m.profile_id = choose_staff_to_keep.profile_id
                        and m.user_id = id and m.role = 'staff')
  ) then
    raise exception 'Only staff of the shop can be chosen'
      using errcode = 'invalid_parameter_value';
  end if;
  v_limit := least(e.staff_seats, coalesce(e.pending_staff_seats, e.staff_seats));
  if cardinality(v_ids) > v_limit then
    perform private.raise_seat_limit(v_limit);
  end if;

  perform 1 from business_profile where id = choose_staff_to_keep.profile_id for no key update;
  update shop_entitlement set keep_staff = v_ids where id = e.id;
  perform private.apply_seat_limit(choose_staff_to_keep.profile_id);
end;
$$;

-- Sync token rule: as in 20261207000000_shop_entitlement.sql, counting only
-- memberships with a seat. A user who is only a suspended member gets a token
-- (as with no membership), so their device syncs its empty shop list.
create or replace function public.sync_entitlement()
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
  where m.user_id = uid and m.suspended_at is null;
  return jsonb_build_object(
    'user_id', uid,
    'allowed', v_members = 0 or v_entitled > 0,
    'not_entitled', v_not_entitled);
end;
$$;

-- Claiming a subscription ---------------------------------------------------------

-- For the app's subscribe flow, before and after the purchase. status:
-- * entitled: the shop has a subscription in force;
-- * claimed: the shop exists on the server without one (or on the manual
--   grant of the phase-8 backfill, which a purchase supersedes), and this
--   call gave it the caller's unused subscription;
-- * manual: the shop is on a manual grant and the caller has no unused
--   subscription: still entitled, but nothing is bought yet;
-- * ready: the shop is not on the server yet and the caller has an unused
--   subscription, which create_shop takes when the shop uploads;
-- * none: neither (not bought yet, or the webhook has not arrived).
-- other_shop: the caller is a member of another shop. One shop per
-- subscription: the app does not subscribe a second shop for the account.
-- A shop that exists and is not the caller's is refused (42501).
create function public.claim_subscription(profile_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  v_other boolean;
  v_unused uuid;
  v_status text;
  v_manual boolean;
begin
  if uid is null then
    raise exception 'Not authenticated' using errcode = 'insufficient_privilege';
  end if;
  v_other := exists (select 1 from shop_member m
                     where m.user_id = uid and m.profile_id <> claim_subscription.profile_id);

  select e.id into v_unused from shop_entitlement e
  where e.owner_user_id = uid and e.profile_id is null
    and private.entitlement_in_force(e.status, e.expires_at)
  order by e.expires_at desc, e.id
  limit 1
  for update;

  if exists (select 1 from business_profile b where b.id = claim_subscription.profile_id) then
    if not private.is_shop_owner(claim_subscription.profile_id) then
      raise exception 'Only the shop owner can subscribe the shop'
        using errcode = 'insufficient_privilege';
    end if;
    select e.source = 'manual' and private.entitlement_in_force(e.status, e.expires_at) into v_manual
    from shop_entitlement e where e.profile_id = claim_subscription.profile_id;
    v_manual := coalesce(v_manual, false);
    if private.shop_entitled(claim_subscription.profile_id) and not v_manual then
      v_status := 'entitled';
    elsif v_unused is not null then
      -- The shop's old subscription (a lapsed one, or the manual grant a
      -- purchase supersedes) is kept, unused and not in force.
      update shop_entitlement
      set profile_id = null,
          status = case when source = 'manual' then 'expired' else status end,
          ended_reason = case when source = 'manual' then 'superseded' else ended_reason end
      where shop_entitlement.profile_id = claim_subscription.profile_id;
      update shop_entitlement set profile_id = claim_subscription.profile_id where id = v_unused;
      perform private.apply_seat_limit(claim_subscription.profile_id);
      v_status := 'claimed';
    elsif v_manual then
      v_status := 'manual';
    else
      v_status := 'none';
    end if;
  else
    v_status := case when v_unused is null then 'none' else 'ready' end;
  end if;
  return jsonb_build_object('status', v_status, 'other_shop', v_other);
end;
$$;

-- RevenueCat webhook --------------------------------------------------------------
-- The app's names (lib/core/billing/subscription.dart, docs/subscription-setup.md):
-- the Google Play subscription busybuddy_shop, one monthly base plan per tier
-- (team-2, team-5, team-10, team-20; RevenueCat's product id is
-- busybuddy_shop:team-5), and the RevenueCat entitlement shop.

-- Each event received, by RevenueCat's event id. Service role only.
create table public.billing_event (
  id text primary key,
  type text not null,
  app_user_id text,
  event_at timestamptz,
  received_at timestamptz not null default now(),
  -- applied, stale (older than the last event applied), or ignored: <why>.
  outcome text,
  payload jsonb not null
);
alter table public.billing_event enable row level security;
revoke all on public.billing_event from public, anon, authenticated;
grant select, insert, update, delete on public.billing_event to service_role;

-- The staff seats of a tier's product id (busybuddy_shop:team-N, or the base
-- plan team-N alone): N. Null for any other product.
create function private.tier_staff_seats(p_product_id text)
returns integer
language sql
immutable
as $$
  select (regexp_match(p_product_id, '^(?:busybuddy_shop:)?team-([0-9]{1,3})$'))[1]::integer
$$;

-- Milliseconds since the epoch to a time; null stays null.
create function private.ms_time(p_ms text)
returns timestamptz
language sql
immutable
as $$
  select case when p_ms ~ '^[0-9]+$' then to_timestamp(p_ms::numeric / 1000) end
$$;

-- The account an event belongs to: its app user id, or else one of its
-- aliases, that is the id of an existing user. Null for an anonymous
-- RevenueCat user (the one-time license has no account).
create function private.billing_event_user(e jsonb)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select u.id
  from (
    select e ->> 'app_user_id' as v, 0 as ord
    union all
    select a.v, a.ord::integer
    from jsonb_array_elements_text(coalesce(e -> 'aliases', '[]'::jsonb)) with ordinality as a(v, ord)
  ) c
  join auth.users u on c.v ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' and u.id = c.v::uuid
  order by c.ord
  limit 1
$$;

-- Applies one event to the owner's subscription row. Returns the outcome.
create function private.apply_revenuecat(e jsonb)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_type text := e ->> 'type';
  v_at timestamptz := coalesce(private.ms_time(e ->> 'event_timestamp_ms'), now());
  v_exp timestamptz := private.ms_time(e ->> 'expiration_at_ms');
  v_user uuid;
  r public.shop_entitlement;
  v_new boolean := false;
  v_seats integer;
  v_old_seats integer;
  v_from text;
begin
  -- The store purchase moved to another RevenueCat user: the subscription of
  -- each account it left ends (kept as ended_reason transfer, so a transfer
  -- back restores it). An account it moved to gets it back from such a row.
  if v_type = 'TRANSFER' then
    for v_from in select jsonb_array_elements_text(coalesce(e -> 'transferred_from', '[]'::jsonb)) loop
      update shop_entitlement set status = 'expired', ended_reason = 'transfer', event_at = v_at,
        retain_until = coalesce(retain_until, v_at + private.retention_period())
      where source = 'revenuecat' and owner_user_id::text = lower(v_from)
        and (event_at is null or event_at <= v_at)
        and private.entitlement_in_force(status, expires_at);
    end loop;
    for v_from in select jsonb_array_elements_text(coalesce(e -> 'transferred_to', '[]'::jsonb)) loop
      update shop_entitlement set status = 'active', ended_reason = null, event_at = v_at, retain_until = null
      where source = 'revenuecat' and owner_user_id::text = lower(v_from)
        and ended_reason = 'transfer' and expires_at > v_at
        and (event_at is null or event_at <= v_at);
    end loop;
    return 'applied';
  end if;

  -- Only the shop subscription: not the one-time license, not a test event.
  if not (coalesce(e -> 'entitlement_ids', '[]'::jsonb) ? 'shop'
          or coalesce(e ->> 'entitlement_id' = 'shop', false)
          or private.tier_staff_seats(e ->> 'product_id') is not null
          or private.tier_staff_seats(e ->> 'new_product_id') is not null) then
    return 'ignored: not the shop subscription';
  end if;
  v_user := private.billing_event_user(e);
  if v_user is null then
    return 'ignored: no account for the app user id';
  end if;
  if v_type not in ('INITIAL_PURCHASE', 'RENEWAL', 'UNCANCELLATION', 'SUBSCRIPTION_EXTENDED',
                    'TEMPORARY_ENTITLEMENT_GRANT', 'REFUND_REVERSED', 'NON_RENEWING_PURCHASE',
                    'PRODUCT_CHANGE', 'CANCELLATION', 'BILLING_ISSUE', 'SUBSCRIPTION_PAUSED',
                    'EXPIRATION') then
    return 'ignored: event type ' || coalesce(v_type, 'missing');
  end if;

  select * into r from shop_entitlement
  where owner_user_id = v_user and source = 'revenuecat'
  for update;
  if not found then
    v_new := true;
    r.owner_user_id := v_user;
    r.source := 'revenuecat';
    r.status := 'expired';
    r.staff_seats := 2;
    r.expires_at := coalesce(v_exp, v_at);
    r.keep_staff := '{}';
  elsif r.event_at is not null and v_at < r.event_at then
    return 'stale';
  end if;
  v_old_seats := r.staff_seats;

  case
    when v_type in ('INITIAL_PURCHASE', 'RENEWAL', 'UNCANCELLATION', 'SUBSCRIPTION_EXTENDED',
                    'TEMPORARY_ENTITLEMENT_GRANT', 'REFUND_REVERSED', 'NON_RENEWING_PURCHASE') then
      r.status := 'active';
      r.ended_reason := null;
      r.expires_at := coalesce(v_exp, r.expires_at);
      if v_type in ('INITIAL_PURCHASE', 'RENEWAL', 'UNCANCELLATION') then
        r.will_renew := true;
      end if;
      v_seats := private.tier_staff_seats(e ->> 'product_id');
      if v_seats is not null then
        r.product_id := e ->> 'product_id';
        -- The tier billed now: a smaller one is the pending downgrade taking
        -- effect, a larger one an upgrade (which cancels a pending downgrade).
        if r.pending_staff_seats is not null
           and (v_seats = r.pending_staff_seats or v_seats > r.staff_seats) then
          r.pending_staff_seats := null;
          r.pending_from := null;
        end if;
        r.staff_seats := v_seats;
      end if;
    when v_type = 'PRODUCT_CHANGE' then
      v_seats := private.tier_staff_seats(e ->> 'new_product_id');
      if v_new then
        r.status := 'active';
        r.expires_at := coalesce(v_exp, v_at);
      end if;
      if v_seats is not null then
        if v_seats > r.staff_seats or v_new then
          -- Upgrade: at once.
          r.staff_seats := v_seats;
          r.product_id := e ->> 'new_product_id';
          r.pending_staff_seats := null;
          r.pending_from := null;
        elsif v_seats < r.staff_seats then
          -- Downgrade: at the next renewal.
          r.pending_staff_seats := v_seats;
          r.pending_from := coalesce(v_exp, r.expires_at);
        else
          r.pending_staff_seats := null;
          r.pending_from := null;
        end if;
      end if;
    when v_type = 'CANCELLATION' then
      r.will_renew := false;
      r.expires_at := coalesce(v_exp, r.expires_at);
      -- A refund ends it at once; another cancellation at expires_at.
      if e ->> 'cancel_reason' = 'CUSTOMER_SUPPORT' then
        r.status := 'revoked';
      end if;
    when v_type = 'BILLING_ISSUE' then
      v_exp := private.ms_time(e ->> 'grace_period_expiration_at_ms');
      if v_exp is not null and v_exp > v_at then
        r.status := 'grace';
        r.expires_at := v_exp;
      else
        r.status := 'on_hold';
      end if;
    when v_type = 'SUBSCRIPTION_PAUSED' then
      -- The pause starts when the period ends; EXPIRATION follows then.
      r.will_renew := false;
    when v_type = 'EXPIRATION' then
      r.status := case e ->> 'expiration_reason'
                    when 'SUBSCRIPTION_PAUSED' then 'paused'
                    when 'BILLING_ERROR' then 'on_hold'
                    else 'expired' end;
      r.expires_at := coalesce(v_exp, v_at);
  end case;

  r.event_at := v_at;
  r.purchase_token := coalesce(e ->> 'original_transaction_id', r.purchase_token);
  if private.entitlement_in_force(r.status, r.expires_at) then
    r.retain_until := null;
  elsif r.retain_until is null then
    r.retain_until := least(r.expires_at, v_at) + private.retention_period();
  end if;

  if v_new then
    insert into shop_entitlement (owner_user_id, status, staff_seats, expires_at, source, purchase_token,
                                  product_id, pending_staff_seats, pending_from, keep_staff, will_renew,
                                  event_at, retain_until, ended_reason)
    values (r.owner_user_id, r.status, r.staff_seats, r.expires_at, r.source, r.purchase_token,
            r.product_id, r.pending_staff_seats, r.pending_from, r.keep_staff, r.will_renew,
            r.event_at, r.retain_until, r.ended_reason);
  else
    update shop_entitlement set
      status = r.status, staff_seats = r.staff_seats, expires_at = r.expires_at,
      purchase_token = r.purchase_token, product_id = r.product_id,
      pending_staff_seats = r.pending_staff_seats, pending_from = r.pending_from,
      will_renew = r.will_renew, event_at = r.event_at, retain_until = r.retain_until,
      ended_reason = r.ended_reason
    where id = r.id;
    -- A changed tier moves seats: suspends staff above a smaller one,
    -- restores suspended staff into a larger one.
    if r.profile_id is not null and r.staff_seats <> v_old_seats then
      perform private.apply_seat_limit(r.profile_id);
    end if;
  end if;
  return 'applied';
end;
$$;

-- The webhook's entry point (service role only). Records the event by id
-- and applies it once: a repeated id returns outcome duplicate and changes
-- nothing.
create function public.apply_revenuecat_event(event jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id text := event ->> 'id';
  v_outcome text;
begin
  if v_id is null or event ->> 'type' is null then
    raise exception 'The event needs an id and a type' using errcode = 'invalid_parameter_value';
  end if;
  insert into billing_event (id, type, app_user_id, event_at, payload)
  values (v_id, event ->> 'type', event ->> 'app_user_id',
          private.ms_time(event ->> 'event_timestamp_ms'), event)
  on conflict (id) do nothing;
  if not found then
    return jsonb_build_object('outcome', 'duplicate');
  end if;
  v_outcome := private.apply_revenuecat(event);
  update billing_event set outcome = v_outcome where id = v_id;
  return jsonb_build_object('outcome', v_outcome);
end;
$$;

-- Privileges ------------------------------------------------------------------

revoke all on function
  private.retention_period(), private.apply_seat_limit(text), private.active_staff_count(text),
  private.staff_seats(text), private.raise_seat_limit(integer), private.tier_staff_seats(text),
  private.ms_time(text), private.billing_event_user(jsonb), private.apply_revenuecat(jsonb),
  public.apply_revenuecat_event(jsonb), public.shop_seats(text), public.choose_staff_to_keep(text, uuid[]),
  public.claim_subscription(text), public.list_members(text)
  from public, anon, authenticated;
grant execute on function public.apply_revenuecat_event(jsonb) to service_role;
grant execute on function
  public.shop_seats(text), public.choose_staff_to_keep(text, uuid[]), public.claim_subscription(text),
  public.list_members(text)
  to authenticated;
