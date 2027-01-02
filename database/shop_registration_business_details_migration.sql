-- Add physical business details to customer shop applications.
-- Existing rows remain valid and unchanged; applicants can update pending applications.
ALTER TABLE public.shop_registration_requests
  ADD COLUMN IF NOT EXISTS physical_address text,
  ADD COLUMN IF NOT EXISTS business_type text;

-- Backfill approved applications from their already-linked business records.
-- Existing shop records and approval status are not changed.
UPDATE public.shop_registration_requests AS request
SET physical_address = COALESCE(request.physical_address, business.physical_address),
    business_type = COALESCE(request.business_type, business.business_type)
FROM public.businesses AS business
WHERE request.approved_business_id = business.id
  AND (request.physical_address IS NULL OR request.business_type IS NULL);

CREATE OR REPLACE FUNCTION public.admin_review_shop_registration(
  p_request_id uuid,
  p_admin_user_id uuid,
  p_decision text,
  p_reason text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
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

  if char_length(trim(coalesce(v_request.physical_address,''))) < 5
     or char_length(trim(v_request.physical_address)) > 300 then
    raise exception using errcode='22023', message='A valid physical business address is required before approval. Ask the applicant to update the application.';
  end if;

  if coalesce(v_request.business_type,'') not in
     ('Grocery / Supermarket','Pharmacy','Clothing','Hardware','Restaurant','Other') then
    raise exception using errcode='22023', message='A valid business type is required before approval. Ask the applicant to update the application.';
  end if;

  select * into v_user from auth.users where id=v_request.auth_user_id;
  if not found or v_user.email_confirmed_at is null
     or lower(coalesce(v_user.email,'')) <> lower(v_request.email) then
    raise exception using errcode='42501', message='The applicant email has not been verified or no longer matches the application.';
  end if;

  if exists(select 1 from public.business_members bm where bm.user_id=v_request.auth_user_id and bm.role='owner') then
    raise exception using errcode='23505', message='This account is already an owner of a shop.';
  end if;

  insert into public.businesses(name,trading_name,email,phone,physical_address,business_type,country_code,currency_code,timezone)
  values (
    trim(v_request.business_name), trim(v_request.business_name),
    lower(v_request.email), trim(v_request.phone),
    trim(v_request.physical_address), trim(v_request.business_type),
    'SZ','SZL','Africa/Mbabane'
  )
  returning id into v_business_id;

  insert into public.business_members(business_id,user_id,role)
  values(v_business_id,v_request.auth_user_id,'owner');

  insert into public.owner_profiles(user_id,full_name)
  values(v_request.auth_user_id,trim(v_request.owner_full_name))
  on conflict (user_id) do update
    set full_name=excluded.full_name, updated_at=now();

  insert into public.branches(business_id,name,code,is_active,phone,email,physical_address)
  values(v_business_id,'Main Branch','MAIN',true,trim(v_request.phone),lower(v_request.email),trim(v_request.physical_address))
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

-- Preserve the existing function execution permissions.
REVOKE ALL ON FUNCTION public.admin_review_shop_registration(uuid, uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_review_shop_registration(uuid, uuid, text, text) TO service_role;
