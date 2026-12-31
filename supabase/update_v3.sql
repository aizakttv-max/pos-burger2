-- Tipo de pedido y numeración que se reinicia al cerrar caja.
-- Ejecutar UNA vez en Supabase > SQL Editor.
alter table sales add column if not exists order_type text not null default 'Mesa';

create table if not exists order_counters (
  branch_id uuid primary key references branches on delete cascade,
  last_number int not null default 0
);
alter table order_counters enable row level security; -- solo se usa desde las funciones

drop function if exists create_sale(jsonb, text);
create or replace function create_sale(p_items jsonb, p_payment text, p_type text default 'Mesa') returns jsonb
language plpgsql security definer set search_path = public as $$
declare it jsonb; p products; st stock; s sales; b branches; me profiles; r record;
        tot numeric := 0; q int; n int;
begin
  select * into me from profiles where id = auth.uid();
  if me.branch_id is null then raise exception 'SIN_SUCURSAL'; end if;
  select * into b from branches where id = me.branch_id;
  insert into order_counters as c (branch_id, last_number) values (me.branch_id, 1)
    on conflict (branch_id) do update set last_number = c.last_number + 1
    returning last_number into n;
  insert into sales(number, branch_id, cashier, payment, total, order_type)
    values (n, me.branch_id, me.username, p_payment, 0, p_type) returning * into s;
  for it in select * from jsonb_array_elements(p_items) loop
    q := (it->>'qty')::int;
    if q <= 0 then raise exception 'Cantidad inválida'; end if;
    select * into p from products where id = (it->>'product_id')::uuid and active;
    if not found then raise exception 'SIN_STOCK:producto no disponible'; end if;
    if p.track_stock then
      select * into st from stock where branch_id = me.branch_id and product_id = p.id for update;
      if not found or st.qty < q then raise exception 'SIN_STOCK:%', p.name; end if;
      update stock set qty = qty - q where branch_id = me.branch_id and product_id = p.id;
    end if;
    for r in select rc.supply_id, rc.qty as rq, sp.name as sname
             from recipes rc join products sp on sp.id = rc.supply_id
             where rc.product_id = p.id loop
      select * into st from stock where branch_id = me.branch_id and product_id = r.supply_id for update;
      if not found or st.qty < r.rq * q then
        raise exception 'SIN_STOCK:% (falta %)', p.name, r.sname;
      end if;
      update stock set qty = qty - r.rq * q
        where branch_id = me.branch_id and product_id = r.supply_id;
    end loop;
    insert into sale_items(sale_id, product_id, name, qty, unit_price)
      values (s.id, p.id, p.name, q, p.price);
    tot := tot + p.price * q;
  end loop;
  update sales set total = tot where id = s.id returning * into s;
  return to_jsonb(s) || jsonb_build_object('branch_name', b.name, 'branch_phone', b.phone);
end $$;
revoke execute on function create_sale(jsonb, text, text) from public, anon;
grant execute on function create_sale(jsonb, text, text) to authenticated;

create or replace function close_register() returns void language sql
security definer set search_path = public as $$
  update order_counters set last_number = 0 where branch_id = my_branch() $$;
revoke execute on function close_register() from public, anon;
grant execute on function close_register() to authenticated;
