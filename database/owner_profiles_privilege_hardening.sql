-- Tighten owner_profiles table privileges after its initial creation.
-- Owners may read, create and update their own profile; deleting profiles is not exposed.
revoke all on table public.owner_profiles from anon, authenticated;
grant select, insert, update on table public.owner_profiles to authenticated;
