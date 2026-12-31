-- Emergency rollback (only with the old app code redeployed). Puts the old open setup back.
begin;
update public.users u set password = b.password from private.password_backup_20270101 b where b.id = u.id;
drop trigger if exists users_password_to_auth on public.users;
drop trigger if exists users_guard on public.users;
drop trigger if exists books_guard on public.books;
drop trigger if exists waitlist_set_position on public.book_waitlist;
alter table public.users disable row level security;
alter table public.books disable row level security;
alter table public.book_copies disable row level security;
alter table public.fee_settings disable row level security;
alter table public.transactions disable row level security;
alter table public.borrow_requests disable row level security;
alter table public.book_waitlist disable row level security;
create policy rollback_open on public.payments for all to anon, authenticated using (true) with check (true);
create policy rollback_open on public.status for all to anon, authenticated using (true) with check (true);
create policy rollback_open on public.branches for all to anon, authenticated using (true) with check (true);
commit;
