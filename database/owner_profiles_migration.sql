-- Ndaba POS owner profile storage
-- Review and apply this SQL once to the Supabase project before enabling the Owner Details form.

create table if not exists public.owner_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null check (char_length(btrim(full_name)) between 2 and 160),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.owner_profiles enable row level security;
revoke all on public.owner_profiles from anon, authenticated;
grant select, insert, update on public.owner_profiles to authenticated;

drop policy if exists "Owners can view their own profile" on public.owner_profiles;
create policy "Owners can view their own profile"
  on public.owner_profiles for select to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Owners can insert their own profile" on public.owner_profiles;
create policy "Owners can insert their own profile"
  on public.owner_profiles for insert to authenticated
  with check ((select auth.uid()) = user_id);

drop policy if exists "Owners can update their own profile" on public.owner_profiles;
create policy "Owners can update their own profile"
  on public.owner_profiles for update to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);

-- Backfill approved applications so previously approved owners keep their submitted names.
insert into public.owner_profiles(user_id, full_name)
select distinct on (r.auth_user_id)
  r.auth_user_id, btrim(r.owner_full_name)
from public.shop_registration_requests r
where r.status = 'approved'
  and r.auth_user_id is not null
  and char_length(btrim(coalesce(r.owner_full_name, ''))) between 2 and 160
order by r.auth_user_id, r.reviewed_at desc nulls last, r.created_at desc
on conflict (user_id) do nothing;

-- Preserve the existing approval workflow and add permanent owner-profile storage.
create or replace function public.admin_review_shop_registration(
  p_request_id uuid,
  p_admin_user_id uuid,
  p_decision text,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_request public.shop_registration_requests%rowtype;
  v_user auth.users%rowtype;
  v_business_id uuid;
  v_branch_id uuid;
  v_decision text := lower(trim(coalesce(p_decision,'')));
  v_reason text := trim(coalesce(p_reason,''));
  v_trial jsonb;
begin
  if not exists (
    select 1 from auth.users u
    where u.id = p_admin_user_id
      and u.raw_app_meta_data ->> 'role' = 'super_admin'
  ) then
    raise exception using errcode='42501', message='Super Admin access is required.';
  end if;

  if p_request_id is null or v_decision not in ('approve','reject') then
    raise exception using errcode='22023', message='A valid application and decision are required.';
  end if;

  if v_decision = 'reject' and (length(v_reason) < 3 or length(v_reason) > 500) then
    raise exception using errcode='22023', message='Enter a rejection reason between 3 and 500 characters.';
  end if;

  select * into v_request
  from public.shop_registration_requests
  where id = p_request_id
  for update;

  if not found then
    raise exception using errcode='P0002', message='Registration application not found.';
  end if;

  if v_request.status <> 'pending' then
    raise exception using errcode='23505', message='This application has already been reviewed.';
  end if;

  if v_decision = 'reject' then
    update public.shop_registration_requests
      set status='rejected', reviewed_by=p_admin_user_id,
          reviewed_at=now(), rejection_reason=v_reason, updated_at=now()
    where id=p_request_id;
    return jsonb_build_object('ok',true,'status','rejected','request_id',p_request_id);
  end if;

  if char_length(trim(v_request.business_name)) > 120 then
    raise exception using errcode='22023', message='Business name must not exceed 120 characters. Ask the applicant to correct it before approval.';
  end if;

  if char_length(trim(coalesce(v_request.owner_full_name,''))) < 2
     or char_length(trim(v_request.owner_full_name)) > 160 then
    raise exception using errcode='22023', message='A valid owner full name is required before approval.';
  end if;

  select * into v_user from auth.users where id=v_request.auth_user_id;
  if not found or v_user.email_confirmed_at is null
     or lower(coalesce(v_user.email,'')) <> lower(v_request.email) then
    raise exception using errcode='42501', message='The applicant email has not been verified or no longer matches the application.';
  end if;

  if exists(select 1 from public.business_members bm where bm.user_id=v_request.auth_user_id and bm.role='owner') then
    raise exception using errcode='23505', message='This account is already an owner of a shop.';
  end if;

  insert into public.businesses(name,trading_name,email,phone,country_code,currency_code,timezone)
  values (
    trim(v_request.business_name), trim(v_request.business_name),
    lower(v_request.email), trim(v_request.phone),
    'SZ','SZL','Africa/Mbabane'
  )
  returning id into v_business_id;

  insert into public.business_members(business_id,user_id,role)
  values(v_business_id,v_request.auth_user_id,'owner');

  insert into public.owner_profiles(user_id,full_name)
  values(v_request.auth_user_id,trim(v_request.owner_full_name))
  on conflict (user_id) do update
    set full_name=excluded.full_name, updated_at=now();

  insert into public.branches(business_id,name,code,is_active,phone,email)
  values(v_business_id,'Main Branch','MAIN',true,trim(v_request.phone),lower(v_request.email))
  returning id into v_branch_id;

  insert into public.tills(business_id,branch_id,till_code,till_name,is_active)
  values(v_business_id,v_branch_id,'TILL-01','Main Till',true);

  insert into public.business_access_controls(business_id,is_suspended,updated_by)
  values(v_business_id,false,p_admin_user_id);

  v_trial := public.super_admin_approve_business_trial(
    v_business_id,
    'Initial 7-day trial granted when the customer shop registration was approved.',
    p_admin_user_id
  );

  update public.shop_registration_requests
    set status='approved', reviewed_by=p_admin_user_id,
        reviewed_at=now(), approved_business_id=v_business_id, updated_at=now()
  where id=p_request_id;

  return jsonb_build_object(
    'ok',true,'status','approved','request_id',p_request_id,
    'business_id',v_business_id,'branch_id',v_branch_id,'trial',v_trial
  );
end;
$function$;

revoke all on function public.admin_review_shop_registration(uuid,uuid,text,text) from public, anon, authenticated;
grant execute on function public.admin_review_shop_registration(uuid,uuid,text,text) to service_role;
