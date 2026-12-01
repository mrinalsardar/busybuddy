-- Owner-only management of a shop's staff and its unused invite codes:
-- list_members, list_invites, remove_member and revoke_invite.
--
-- A removed member's devices lose the shop at their next sync: the sync rules
-- choose a user's buckets from shop_member, so deleting the row drops the
-- shop's bucket, and row-level security (private.my_shop_ids) refuses their
-- reads and writes from then on.

-- The shop's members with their sign-in emails, for the owner to tell them
-- apart. shop_member itself syncs without emails.
create function public.list_members(profile_id text)
returns table (user_id uuid, email text, role text, created_at text)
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
    select m.user_id, u.email::text, m.role, m.created_at
    from shop_member m
    left join auth.users u on u.id = m.user_id
    where m.profile_id = list_members.profile_id
    order by m.created_at, m.user_id;
end;
$$;

-- The shop's invite codes that can still be used: not used and not expired.
create function public.list_invites(profile_id text)
returns table (code text, expires_at text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not private.is_shop_owner(list_invites.profile_id) then
    raise exception 'Only the shop owner can see the invite codes'
      using errcode = 'insufficient_privilege';
  end if;
  return query
    select i.code, i.expires_at
    from shop_invite i
    where i.profile_id = list_invites.profile_id
      and i.used_at is null
      and i.expires_at > to_db_time(now())
    order by i.expires_at, i.code;
end;
$$;

-- Removes a staff member from the shop. The owner cannot be removed, so a
-- shop always keeps its owner. A user who is not a member of the shop is left
-- alone and the call does nothing, so a retry is safe.
create function public.remove_member(profile_id text, user_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
begin
  if not private.is_shop_owner(remove_member.profile_id) then
    raise exception 'Only the shop owner can remove staff'
      using errcode = 'insufficient_privilege';
  end if;

  select m.role into v_role from shop_member m
  where m.profile_id = remove_member.profile_id and m.user_id = remove_member.user_id
  for update;
  if not found then
    return;
  end if;
  if v_role <> 'staff' then
    raise exception 'The shop owner cannot be removed'
      using errcode = 'invalid_parameter_value';
  end if;

  delete from shop_member m
  where m.profile_id = remove_member.profile_id and m.user_id = remove_member.user_id;
end;
$$;

-- Deletes an unused invite code of the shop, so nobody can join with it.
-- Case and surrounding spaces in code are ignored. A code that is not the
-- shop's (or was already revoked) is left alone and the call does nothing. A
-- used code cannot be revoked: remove the member who used it instead.
create function public.revoke_invite(profile_id text, code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  inv public.shop_invite;
begin
  if not private.is_shop_owner(revoke_invite.profile_id) then
    raise exception 'Only the shop owner can revoke invites'
      using errcode = 'insufficient_privilege';
  end if;

  select * into inv from shop_invite i
  where i.code = upper(btrim(revoke_invite.code)) and i.profile_id = revoke_invite.profile_id
  for update;
  if not found then
    return;
  end if;
  if inv.used_at is not null then
    raise exception 'This invite code was already used'
      using errcode = 'invalid_parameter_value';
  end if;

  delete from shop_invite i where i.code = inv.code;
end;
$$;

revoke all on function
  public.list_members(text), public.list_invites(text),
  public.remove_member(text, uuid), public.revoke_invite(text, text)
  from public, anon;
grant execute on function
  public.list_members(text), public.list_invites(text),
  public.remove_member(text, uuid), public.revoke_invite(text, text)
  to authenticated;
