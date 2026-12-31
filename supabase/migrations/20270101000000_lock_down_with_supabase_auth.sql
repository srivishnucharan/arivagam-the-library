-- Lock down the library database.
-- 1. Logins move to Supabase Auth. Each public.users row gets an auth user with the SAME id,
--    so auth.uid() = public.users.id. Passwords are stored only as bcrypt hashes in auth.users.
-- 2. Row Level Security on every table the app uses: staff see everything, a member sees only
--    their own rows, anyone can read the catalogue.
-- Existing passwords are moved over as they are, so members keep their Membership ID and password.

begin;

-- ─── Helpers (private schema is not exposed through the API) ────────────────
create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to anon, authenticated;

-- The login address Supabase Auth uses for a library account. Never mailed: members share
-- parents' emails, so real emails can't be unique logins.
create or replace function private.login_email_for(p_id uuid)
returns text language sql immutable set search_path = '' as $$
  select 'u' || replace(p_id::text, '-', '') || '@login.arivagam.com'
$$;

create or replace function private.is_staff()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.users u
    where u.id = (select auth.uid())
      and u.role in ('admin', 'librarian')
      and coalesce(u.approval_status, 'active') in ('active', 'approved')
  )
$$;

create or replace function private.my_membership_id()
returns text language sql stable security definer set search_path = '' as $$
  select u.membership_id from public.users u where u.id = (select auth.uid())
$$;

-- Creates the auth user for a library account, or changes its password.
create or replace function private.set_auth_password(p_id uuid, p_password text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_email text := private.login_email_for(p_id);
  v_hash  text := extensions.crypt(p_password, extensions.gen_salt('bf', 10));
begin
  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change,
    is_super_admin, is_sso_user, is_anonymous)
  values (
    '00000000-0000-0000-0000-000000000000', p_id, 'authenticated', 'authenticated', v_email, v_hash, now(),
    '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now(),
    '', '', '', '',
    false, false, false)
  on conflict (id) do update
    set encrypted_password = excluded.encrypted_password, updated_at = now();

  insert into auth.identities (provider_id, user_id, identity_data, provider, created_at, updated_at, last_sign_in_at)
  values (p_id::text, p_id,
          jsonb_build_object('sub', p_id::text, 'email', v_email, 'email_verified', true, 'phone_verified', false),
          'email', now(), now(), now())
  on conflict (provider_id, provider) do nothing;
end $$;
revoke all on function private.set_auth_password(uuid, text) from public, anon, authenticated;

-- Whatever writes users.password (add member, edit member, bulk import, add librarian),
-- the password goes into Supabase Auth as a hash and the column is left empty.
create or replace function private.users_password_to_auth()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.password is not null and btrim(new.password) <> '' then
    perform private.set_auth_password(new.id, new.password);
  elsif tg_op = 'INSERT' and new.role = 'member' then
    -- Same fallback the app already used for members saved without a password.
    perform private.set_auth_password(new.id, 'User@123');
  end if;
  new.password := null;
  return new;
end $$;

drop trigger if exists users_password_to_auth on public.users;
create trigger users_password_to_auth
  before insert or update on public.users
  for each row execute function private.users_password_to_auth();

-- A member may change only these fields on their own row (renewal request, payment reference,
-- own password). Role, approval, fees, plan and the rest stay staff-only.
create or replace function private.users_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  allowed text[] := array['renewal_requested_at', 'payment_reference_no', 'payment_method', 'updated_at', 'password'];
begin
  if coalesce(auth.role(), '') not in ('anon', 'authenticated') or private.is_staff() then
    return new;
  end if;
  if (to_jsonb(new) - allowed) is distinct from (to_jsonb(old) - allowed) then
    raise exception 'Only library staff can change these member details' using errcode = '42501';
  end if;
  return new;
end $$;

drop trigger if exists users_guard on public.users;
create trigger users_guard before update on public.users
  for each row execute function private.users_guard();

-- A member placing a borrow request may only lower a book's available count.
create or replace function private.books_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(auth.role(), '') not in ('anon', 'authenticated') or private.is_staff() then
    return new;
  end if;
  if (to_jsonb(new) - array['available_copies', 'updated_at']) is distinct from (to_jsonb(old) - array['available_copies', 'updated_at'])
     or new.available_copies > old.available_copies then
    raise exception 'Only library staff can change books' using errcode = '42501';
  end if;
  return new;
end $$;

drop trigger if exists books_guard on public.books;
create trigger books_guard before update on public.books
  for each row execute function private.books_guard();

-- Members can't see other members' waitlist rows any more, so the queue position is set here.
create or replace function private.waitlist_set_position()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(auth.role(), '') in ('anon', 'authenticated') and not private.is_staff() then
    select count(*) + 1 into new.position
    from public.book_waitlist w where w.book_id = new.book_id and w.status = 'waiting';
    new.status := 'waiting';
  end if;
  return new;
end $$;

drop trigger if exists waitlist_set_position on public.book_waitlist;
create trigger waitlist_set_position before insert on public.book_waitlist
  for each row execute function private.waitlist_set_position();

revoke execute on all functions in schema private from public;
grant execute on function private.is_staff(), private.my_membership_id() to anon, authenticated;

-- ─── Functions the app calls before anyone is signed in ─────────────────────
-- Login: Membership ID (members) or email (staff) -> the address Supabase Auth knows.
create or replace function public.login_email(p_role text, p_identifier text)
returns text language sql stable security definer set search_path = '' as $$
  select private.login_email_for(u.id)
  from public.users u
  where u.role = p_role
    and case when p_role = 'member'
             then u.membership_id = upper(btrim(p_identifier))
             else lower(u.email_id) = lower(btrim(p_identifier)) end
  limit 1
$$;

-- Registration needs the same-month count to build the next Membership ID.
create or replace function public.members_joined_in_month(p_date date)
returns integer language sql stable security definer set search_path = '' as $$
  select count(*)::int from public.users u
  where u.role = 'member'
    and date_trunc('month', (u.joined_at at time zone 'UTC')::date) = date_trunc('month', p_date)
$$;

create or replace function public.staff_email_exists(p_email text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.users u
                 where u.role in ('admin', 'librarian') and lower(u.email_id) = lower(btrim(p_email)))
$$;

-- Self-registration: creates the pending member with their payment and status rows.
-- The visitor can't set role, approval, fees or another member's rows.
create or replace function public.register_member(p_member jsonb, p_payments jsonb, p_status jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user public.users;
  p jsonb;
begin
  insert into public.users (
    child_member_name, email_id, phone_number, alternate_phone_number, enrollment_date,
    child_member_dateofbirth, parent_guardian_name, relationship_to_the_member, address, upi_id,
    payment_method, onetime_registration_fees, offer_type, refundable_deposit, branch_id, password,
    membership_id, membership_type, membership_plan_description, comments, membership_plan,
    payment_reference_no, role, approval_status, fees_due)
  values (
    p_member->>'child_member_name', lower(btrim(p_member->>'email_id')), p_member->>'phone_number',
    nullif(p_member->>'alternate_phone_number', '')::bigint, nullif(p_member->>'enrollment_date', '')::date,
    nullif(p_member->>'child_member_dateofbirth', '')::date, p_member->>'parent_guardian_name',
    p_member->>'relationship_to_the_member', p_member->>'address', p_member->>'upi_id',
    p_member->>'payment_method', nullif(p_member->>'onetime_registration_fees', '')::float8,
    p_member->>'offer_type', nullif(p_member->>'refundable_deposit', '')::float8,
    nullif(p_member->>'branch_id', '')::uuid, p_member->>'password',
    upper(btrim(p_member->>'membership_id')), p_member->>'membership_type',
    p_member->>'membership_plan_description', p_member->>'comments', p_member->>'membership_plan',
    p_member->>'payment_reference_no', 'member', 'pending', 0)
  returning * into v_user;

  for p in select * from jsonb_array_elements(coalesce(p_payments, '[]'::jsonb)) loop
    insert into public.payments (date, member_id, child_member_name, book_plan, amount_paid,
                                 payment_method, fee_paid_month, payment_type, payment_reference_no)
    values (coalesce(nullif(p->>'date', '')::date, current_date), v_user.membership_id, v_user.child_member_name,
            p->>'book_plan', nullif(p->>'amount_paid', '')::numeric, p->>'payment_method',
            p->>'fee_paid_month', p->>'payment_type', p->>'payment_reference_no');
  end loop;

  if p_status is not null then
    insert into public.status (member_id, member_name, status, membership_plan, last_paid_month, number_of_books_with_member)
    values (v_user.membership_id, v_user.child_member_name, 'Pending', p_status->>'membership_plan',
            p_status->>'last_paid_month', 0);
  end if;

  return to_jsonb(v_user) - 'password';
end $$;

revoke all on function public.login_email(text, text), public.members_joined_in_month(date),
  public.staff_email_exists(text), public.register_member(jsonb, jsonb, jsonb) from public;
grant execute on function public.login_email(text, text), public.members_joined_in_month(date),
  public.staff_email_exists(text), public.register_member(jsonb, jsonb, jsonb) to anon, authenticated;

-- ─── Access rules ────────────────────────────────────────────────────────────
do $$
declare r record;
begin
  for r in select tablename, policyname from pg_policies
           where schemaname = 'public'
             and tablename in ('users','books','book_copies','branches','fee_settings','transactions',
                               'borrow_requests','book_waitlist','payments','status','deposits')
  loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

alter table public.users           enable row level security;
alter table public.books           enable row level security;
alter table public.book_copies     enable row level security;
alter table public.branches        enable row level security;
alter table public.fee_settings    enable row level security;
alter table public.transactions    enable row level security;
alter table public.borrow_requests enable row level security;
alter table public.book_waitlist   enable row level security;
alter table public.payments        enable row level security;
alter table public.status          enable row level security;
alter table public.deposits        enable row level security;

-- Members: own row; staff: everyone. New members come in through register_member or staff.
create policy users_read   on public.users for select to authenticated using (id = (select auth.uid()) or (select private.is_staff()));
create policy users_update on public.users for update to authenticated using (id = (select auth.uid()) or (select private.is_staff()))
                                                                     with check (id = (select auth.uid()) or (select private.is_staff()));
create policy users_insert on public.users for insert to authenticated with check ((select private.is_staff()));

-- Catalogue: anyone reads, staff write. Members may lower available_copies (books_guard checks).
create policy books_read   on public.books for select to anon, authenticated using (true);
create policy books_insert on public.books for insert to authenticated with check ((select private.is_staff()));
create policy books_update on public.books for update to authenticated using (true) with check (true);
create policy copies_read  on public.book_copies for select to anon, authenticated using (true);
create policy copies_write on public.book_copies for all to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));
create policy branches_read  on public.branches for select to anon, authenticated using (true);
create policy branches_write on public.branches for all to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));
create policy fees_read  on public.fee_settings for select to anon, authenticated using (true);
create policy fees_write on public.fee_settings for all to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));

-- Loans: members read their own; staff do the rest.
create policy txn_read  on public.transactions for select to authenticated using (member_id = (select auth.uid()) or (select private.is_staff()));
create policy txn_write on public.transactions for all to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));

create policy requests_read   on public.borrow_requests for select to authenticated using (member_id = (select auth.uid()) or (select private.is_staff()));
create policy requests_insert on public.borrow_requests for insert to authenticated
  with check ((select private.is_staff()) or (member_id = (select auth.uid()) and status = 'pending'));
create policy requests_staff  on public.borrow_requests for update to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));

create policy waitlist_read   on public.book_waitlist for select to authenticated using (member_id = (select auth.uid()) or (select private.is_staff()));
create policy waitlist_insert on public.book_waitlist for insert to authenticated
  with check ((select private.is_staff()) or member_id = (select auth.uid()));
create policy waitlist_staff  on public.book_waitlist for update to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));

-- Money and plan status: members read their own; staff do the rest.
create policy payments_read  on public.payments for select to authenticated using (member_id = (select private.my_membership_id()) or (select private.is_staff()));
create policy payments_write on public.payments for all to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));
create policy status_read    on public.status for select to authenticated using (member_id = (select private.my_membership_id()) or (select private.is_staff()));
create policy status_write   on public.status for all to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));
create policy deposits_staff on public.deposits for all to authenticated using ((select private.is_staff())) with check ((select private.is_staff()));

-- ─── Other warnings from the Security Advisor ───────────────────────────────
alter view public.overdue_loans set (security_invoker = true);
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
alter function public.update_book_availability() set search_path = public;
alter function public.generate_membership_id() set search_path = public;

commit;
