-- TrackApart Security Hardening Migration (2026-11-30)
-- Safe to run once in Supabase SQL Editor. Idempotent.
--
-- Covers:
--   1. [C-1] Replaces open orders/order_items INSERT policies with transactional
--            `public.place_order(...)` RPC (server-derived prices, atomic stock check
--            & decrement, forced status = 'pending', auth.uid() binding).
--   2. [H-3] Version-controls `listing-images` & `product-images` bucket MIME/size
--            limits (5 MB, raster images only — no SVG!) + strict storage.objects RLS.
--   3. [H-4] Purges any previously poisoned MyMemory error rows from translations_cache.
--   4. [M-1] Blocks owners from editing or deleting admin-`removed` listings.
--   5. [M-2] Restricts `reviews` INSERT to real sellers, caps `get_public_profiles`,
--            and adds admin DELETE policy on `reviews`.
--   6. [M-3] Requires authentication in `get_listing_seller` before returning phone.
--   7. [M-4] Locks `delete_own_account()` to `authenticated` + `aal2` when MFA is active.
--   8. [L-4] Tightens `SECURITY DEFINER` functions with `set search_path = public, pg_temp`.

-- 1. Orders & Order Items integrity ([C-1])
alter table public.order_items
  drop constraint if exists order_items_price_non_negative,
  add constraint order_items_price_non_negative check (price >= 0);

alter table public.order_items
  drop constraint if exists order_items_quantity_positive,
  add constraint order_items_quantity_positive check (quantity > 0);

drop policy if exists "Anyone can create an order" on public.orders;
drop policy if exists "Anyone can create order items" on public.order_items;

create or replace function public.place_order(
  p_buyer_name text,
  p_buyer_email text,
  p_buyer_phone text,
  p_buyer_address text,
  p_notes text,
  p_items jsonb
)
returns table (
  order_id bigint,
  total numeric,
  status text
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_name text := trim(coalesce(p_buyer_name, ''));
  v_email text := trim(coalesce(p_buyer_email, ''));
  v_phone text := trim(coalesce(p_buyer_phone, ''));
  v_address text := trim(coalesce(p_buyer_address, ''));
  v_notes text := trim(coalesce(p_notes, ''));
  v_order_id bigint;
  v_total numeric := 0;
  v_item record;
  v_product record;
begin
  if v_name = '' or char_length(v_name) > 120 then
    raise exception 'Invalid buyer name';
  end if;
  if v_email = '' or char_length(v_email) > 254 or v_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then
    raise exception 'Invalid buyer email';
  end if;
  if char_length(v_phone) > 40 or char_length(v_address) = 0 or char_length(v_address) > 300 or char_length(v_notes) > 1000 then
    raise exception 'Invalid shipping details';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 50 then
    raise exception 'Order must contain between 1 and 50 items';
  end if;

  insert into public.orders (user_id, buyer_name, buyer_email, buyer_phone, buyer_address, notes, total, status)
  values (auth.uid(), v_name, v_email, v_phone, v_address, v_notes, 0, 'pending')
  returning id into v_order_id;

  for v_item in
    select
      elem->>'product_id' as product_id,
      sum((elem->>'quantity')::int) as qty
    from jsonb_array_elements(p_items) as elem
    group by elem->>'product_id'
    order by elem->>'product_id'
  loop
    if v_item.product_id is null or v_item.qty is null or v_item.qty <= 0 then
      raise exception 'Invalid order item quantity';
    end if;

    select id, name, price, stock
    into v_product
    from public.products
    where id = v_item.product_id
    for update;

    if not found then
      raise exception 'Product % not found', v_item.product_id;
    end if;

    if coalesce(v_product.stock, 0) < v_item.qty then
      raise exception 'Insufficient stock for %', v_product.name;
    end if;

    update public.products
    set stock = stock - v_item.qty
    where id = v_product.id;

    insert into public.order_items (order_id, product_id, product_name, price, quantity)
    values (v_order_id, v_product.id, v_product.name, v_product.price, v_item.qty);

    v_total := v_total + (v_product.price * v_item.qty);
  end loop;

  update public.orders
  set total = v_total
  where id = v_order_id;

  return query select v_order_id, v_total, 'pending'::text;
end;
$$;

revoke all on function public.place_order(text, text, text, text, text, jsonb) from public;
grant execute on function public.place_order(text, text, text, text, text, jsonb) to anon, authenticated;

-- 2. Storage bucket MIME & size limits ([H-3], [L-3])
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'product-images',
  'product-images',
  true,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif']
)
on conflict (id) do update
set file_size_limit = 5242880,
    allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif'];

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'listing-images',
  'listing-images',
  true,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif']
)
on conflict (id) do update
set file_size_limit = 5242880,
    allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif'];

drop policy if exists "Admins can update product images" on storage.objects;
create policy "Admins can update product images" on storage.objects
  for update
  using (bucket_id = 'product-images' and public.is_admin())
  with check (bucket_id = 'product-images' and public.is_admin());

drop policy if exists "Users can upload own listing images" on storage.objects;
create policy "Users can upload own listing images" on storage.objects
  for insert
  with check (
    bucket_id = 'listing-images'
    and auth.uid() is not null
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "Users can delete own listing images" on storage.objects;
create policy "Users can delete own listing images" on storage.objects
  for delete
  using (
    bucket_id = 'listing-images'
    and (
      public.is_admin()
      or (auth.uid() is not null and (storage.foldername(name))[1] = auth.uid()::text)
    )
  );

-- 3. Purge any poisoned MyMemory error rows ([H-4])
delete from public.translations_cache
where translated_text ilike 'QUERY LENGTH LIMIT EXCEEDED%'
   or translated_text ilike 'MYMEMORY WARNING:%';

-- 4. Prevent owners from editing or deleting admin-removed listings ([M-1])
drop policy if exists "Users can update their listings" on public.listings;
create policy "Users can update their listings" on public.listings
  for update
  using (auth.uid() = user_id and status <> 'removed')
  with check (
    auth.uid() = user_id
    and status <> 'removed'
    and (status <> 'active' or public.get_listing_status(id) = 'active')
  );

drop policy if exists "Users can delete their listings" on public.listings;
create policy "Users can delete their listings" on public.listings
  for delete
  using (auth.uid() = user_id and status <> 'removed');

-- 5. Reviews & public profiles hardening ([M-2])
drop policy if exists "Users can leave reviews" on public.reviews;
create policy "Users can leave reviews" on public.reviews
  for insert
  with check (
    auth.uid() = reviewer_id
    and auth.uid() <> seller_id
    and exists (
      select 1 from public.listings l
      where l.user_id = seller_id
        and l.status in ('active', 'reserved', 'sold')
    )
  );

drop policy if exists "Admins can delete reviews" on public.reviews;
create policy "Admins can delete reviews" on public.reviews
  for delete using (public.is_admin());

create or replace function public.get_public_profiles(user_ids uuid[])
returns table (
  id uuid,
  display_name text,
  city text,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.id, p.display_name, p.city, p.created_at
  from public.profiles p
  where p.id = any(user_ids[1:100])
    and (
      exists (
        select 1 from public.listings l
        where l.user_id = p.id and l.status in ('active', 'reserved', 'sold')
      )
      or exists (
        select 1 from public.reviews r
        where r.reviewer_id = p.id or r.seller_id = p.id
      )
    )
$$;

-- 6. Gate seller phone behind authentication in get_listing_seller ([M-3])
create or replace function public.get_listing_seller(target_listing_id bigint)
returns table (
  seller_id uuid,
  display_name text,
  phone text
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    p.id as seller_id,
    p.display_name,
    case when auth.uid() is not null then p.phone else null end as phone
  from public.listings l
  join public.profiles p on p.id = l.user_id
  where l.id = target_listing_id
    and (l.status = 'active' or l.user_id = auth.uid() or public.is_admin())
  limit 1
$$;

-- 7. Harden delete_own_account() with null-uid + aal2 check & revoke anon ([M-4])
create or replace function public.delete_own_account()
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;
  if exists (
    select 1 from auth.mfa_factors
    where user_id = auth.uid() and status = 'verified'
  ) and coalesce((auth.jwt() ->> 'aal'), '') <> 'aal2' then
    raise exception '2FA verification required to delete account';
  end if;
  delete from auth.users where id = auth.uid();
end;
$$;

revoke all on function public.delete_own_account() from public, anon;
grant execute on function public.delete_own_account() to authenticated;
