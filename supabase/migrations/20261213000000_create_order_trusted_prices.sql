-- create_order() previously took the line price from the client-submitted
-- variant (`variant.price`), so a caller could set any price they liked.
-- This version resolves the variant against products.variants in the DB and
-- only ever uses prices stored there. It also validates quantity and stock.
create or replace function public.create_order(
  p_items jsonb,              -- [{product_id, quantity, variant: {size?, strength?}}]
  p_shipping_address jsonb,
  p_payment_method text
) returns public.orders
language plpgsql security definer set search_path = public as $$
declare
  v_order public.orders;
  v_item jsonb;
  v_product public.products;
  v_variant jsonb;
  v_quantity int;
  v_total numeric(12,2) := 0;
  v_line_price numeric(12,2);
begin
  if auth.uid() is null then raise exception 'Not authenticated'; end if;

  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Order must contain at least one item';
  end if;

  insert into public.orders (user_id, total_price, payment_method, shipping_address)
  values (auth.uid(), 0, p_payment_method, p_shipping_address)
  returning * into v_order;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_quantity := (v_item->>'quantity')::int;
    if v_quantity is null or v_quantity < 1 or v_quantity > 99 then
      raise exception 'Invalid quantity for product %', v_item->>'product_id';
    end if;

    select * into v_product from public.products where id = (v_item->>'product_id')::uuid;
    if v_product is null then raise exception 'Product not found: %', v_item->>'product_id'; end if;

    if v_product.stock < v_quantity then
      raise exception 'Insufficient stock for %', v_product.name;
    end if;

    -- Resolve the variant by its identity (size/strength) against the DB copy.
    -- Any client-sent price is ignored.
    v_variant := null;
    if jsonb_typeof(v_item->'variant') = 'object' and v_item->'variant' <> '{}'::jsonb then
      select elem into v_variant
      from jsonb_array_elements(v_product.variants) as elem
      where elem->>'size' is not distinct from v_item->'variant'->>'size'
        and elem->>'strength' is not distinct from v_item->'variant'->>'strength'
      limit 1;

      if v_variant is null then
        raise exception 'Unknown variant for %', v_product.name;
      end if;
    end if;

    v_line_price := coalesce((v_variant->>'price')::numeric, v_product.price);

    insert into public.order_items (order_id, product_id, name, image, price, quantity, variant)
    values (v_order.id, v_product.id, v_product.name, coalesce(v_product.images[1], ''),
            v_line_price, v_quantity, v_variant);

    v_total := v_total + v_line_price * v_quantity;
  end loop;

  update public.orders set total_price = v_total where id = v_order.id returning * into v_order;
  return v_order;
end; $$;

grant execute on function public.create_order(jsonb, jsonb, text) to authenticated;
