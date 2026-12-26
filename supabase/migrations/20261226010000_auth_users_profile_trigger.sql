create schema if not exists private;

create or replace function private.smsm_create_profile_for_auth_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_username text;
  v_display_name text;
  v_role text;
  v_branch_id text;
begin
  v_username := lower(coalesce(new.raw_user_meta_data ->> 'username', split_part(coalesce(new.email, ''), '@', 1)));
  v_display_name := coalesce(nullif(btrim(new.raw_user_meta_data ->> 'display_name'), ''), v_username);
  v_role := nullif(new.raw_app_meta_data ->> 'smsm_role', '');
  v_branch_id := nullif(new.raw_app_meta_data ->> 'smsm_branch_id', '');

  if v_username !~ '^[a-zA-Z0-9_.-]{3,40}$' then
    raise exception 'Invalid Smsm username';
  end if;

  if v_role is null then
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('smsm_first_owner'));
    if not exists (select 1 from public.users) then
      v_role := 'owner';
    else
      v_role := 'employee';
    end if;
  end if;

  if v_role not in ('owner', 'business_manager', 'branch_manager', 'employee') then
    v_role := 'employee';
  end if;

  insert into public.users (id, username, display_name, password_hash, role, branch_id, is_active)
  values (new.id::text, v_username, v_display_name, 'supabase-auth', v_role, v_branch_id, 1);

  return new;
end;
$function$;

revoke all on function private.smsm_create_profile_for_auth_user() from public, anon, authenticated;
drop trigger if exists smsm_auth_user_profile_created on auth.users;
create trigger smsm_auth_user_profile_created after insert on auth.users
for each row execute function private.smsm_create_profile_for_auth_user();

create unique index if not exists users_single_owner_idx on public.users (role) where role = 'owner';
