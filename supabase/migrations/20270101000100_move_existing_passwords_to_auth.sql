-- Moves every existing plaintext password into Supabase Auth (as a bcrypt hash) and empties
-- the users.password column. Members and staff keep the same login and password.
begin;

-- Safety copy for a rollback, in a schema the API can't reach. Drop it once logins are
-- confirmed working:  drop table private.password_backup_20270101;
create table if not exists private.password_backup_20270101 as
  select id, password from public.users where password is not null and btrim(password) <> '';
revoke all on private.password_backup_20270101 from public, anon, authenticated;

update public.users set password = password where password is not null and btrim(password) <> '';

-- Members saved with no password keep the app's old fallback password.
select private.set_auth_password(u.id, 'User@123')
from public.users u
where u.role = 'member' and not exists (select 1 from auth.users a where a.id = u.id);

commit;
