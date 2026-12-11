-- ============================================================
-- SO7BA | SUPABASE PRODUCTION FOUNDATION
-- PostgreSQL / Supabase
-- ============================================================

begin;

create extension if not exists pgcrypto with schema extensions;

-- ------------------------------------------------------------
-- 1. PRIVATE SCHEMA
-- ------------------------------------------------------------

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

-- ------------------------------------------------------------
-- 2. TABLES
-- ------------------------------------------------------------

create table if not exists public.leads (
    id uuid primary key default gen_random_uuid(),
    full_name text not null,
    email text not null,
    phone text not null,
    business_name text not null,
    service_type text not null,
    monthly_revenue numeric(12,2) not null default 0,
    projected_profit numeric(12,2) not null default 0,
    source text not null default 'website',
    status text not null default 'new'
        check (status in ('new','contacted','qualified','won','lost')),
    notes text,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);

create table if not exists public.orders (
    id uuid primary key default gen_random_uuid(),
    order_number bigint generated always as identity unique,
    table_id uuid,
    customer_name text not null default 'Guest',
    items jsonb not null,
    subtotal numeric(12,2) not null,
    total numeric(12,2) not null,
    status text not null default 'new'
        check (status in ('new','preparing','served','cancelled')),
    payment_status text not null default 'pending'
        check (payment_status in ('pending','paid','refunded')),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);

create table if not exists public.menu_items (
    id uuid primary key default gen_random_uuid(),
    name text not null,
    name_ar text not null,
    description text,
    category text not null,
    price numeric(10,2) not null check (price >= 0),
    image_url text,
    is_available boolean not null default true,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);

create table if not exists public.cafe_tables (
    id uuid primary key default gen_random_uuid(),
    table_number integer not null unique,
    capacity integer not null default 2 check (capacity between 1 and 20),
    status text not null default 'available'
        check (status in ('available','occupied','reserved')),
    created_at timestamptz not null default now()
);

create table if not exists public.audit_logs (
    id bigint generated always as identity primary key,
    actor uuid,
    action text not null,
    entity text not null,
    entity_id uuid,
    metadata jsonb not null default '{}'::jsonb,
    ip_address inet,
    created_at timestamptz not null default now()
);

do $$ begin
    if not exists (select 1 from pg_constraint where conname='orders_table_fk') then
        alter table public.orders
            add constraint orders_table_fk
            foreign key (table_id) references public.cafe_tables(id)
            on delete set null;
    end if;
end $$;

-- ------------------------------------------------------------
-- 3. INDEXES
-- ------------------------------------------------------------

create index if not exists idx_leads_created
    on public.leads(created_at desc);

create index if not exists idx_leads_status
    on public.leads(status);

create index if not exists idx_orders_created
    on public.orders(created_at desc);

create index if not exists idx_orders_status
    on public.orders(status);

create index if not exists idx_menu_category
    on public.menu_items(category);

create index if not exists idx_audit_created
    on public.audit_logs(created_at desc);

-- ------------------------------------------------------------
-- 4. DEFAULT DENY: RLS
-- ------------------------------------------------------------

alter table public.leads enable row level security;
alter table public.orders enable row level security;
alter table public.menu_items enable row level security;
alter table public.cafe_tables enable row level security;
alter table public.audit_logs enable row level security;

alter table public.leads force row level security;
alter table public.orders force row level security;
alter table public.menu_items force row level security;
alter table public.cafe_tables force row level security;
alter table public.audit_logs force row level security;

-- ------------------------------------------------------------
-- 5. PRIVATE AUDIT WRITER
-- ------------------------------------------------------------

create or replace function private.write_audit(
    p_action text,
    p_entity text,
    p_entity_id uuid,
    p_metadata jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
    insert into public.audit_logs (
        actor, action, entity, entity_id, metadata
    )
    values (
        auth.uid(),
        left(p_action, 80),
        left(p_entity, 80),
        p_entity_id,
        coalesce(p_metadata, '{}'::jsonb)
    );
end;
$$;

revoke all on function private.write_audit(text,text,uuid,jsonb)
from public, anon, authenticated;

-- ------------------------------------------------------------
-- 6. RPC: PUBLIC AGENCY LEAD SUBMISSION
-- ------------------------------------------------------------

create or replace function public.submit_agency_lead(
    p_full_name text,
    p_email text,
    p_phone text,
    p_business_name text,
    p_service_type text,
    p_monthly_revenue numeric default 0,
    p_projected_profit numeric default 0
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_id uuid;
begin
    if p_full_name is null or length(trim(p_full_name)) not between 2 and 100
       or p_email is null or length(trim(p_email)) > 254
       or p_email !~* '^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$'
       or p_phone is null or p_phone !~ '^[+0-9 ()-]{7,25}$'
       or p_business_name is null
       or length(trim(p_business_name)) not between 2 and 120
       or p_service_type not in (
           'website','mobile_app','qr_pos','digital_ecosystem'
       )
       or coalesce(p_monthly_revenue,-1) not between 0 and 100000000
       or coalesce(p_projected_profit,-1) not between 0 and 100000000
    then
        raise exception 'Invalid lead information'
            using errcode = '22023';
    end if;

    insert into public.leads (
        full_name,email,phone,business_name,service_type,
        monthly_revenue,projected_profit
    )
    values (
        trim(p_full_name),
        lower(trim(p_email)),
        trim(p_phone),
        trim(p_business_name),
        p_service_type,
        p_monthly_revenue,
        p_projected_profit
    )
    returning id into v_id;

    perform private.write_audit(
        'lead.submitted','leads',v_id,
        jsonb_build_object('source','public_website')
    );

    return jsonb_build_object(
        'success',true,
        'message','Your request has been received.',
        'lead_id',v_id
    );
end;
$$;

-- ------------------------------------------------------------
-- 7. RPC: DEMO ORDER CREATION
-- ------------------------------------------------------------

create or replace function public.create_demo_order(
    p_table_number integer,
    p_customer_name text,
    p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_table uuid;
    v_id uuid;
    v_total numeric(12,2);
    v_subtotal numeric(12,2);
    v_count integer;
    v_item jsonb;
    v_product record;
    v_order_items jsonb := '[]'::jsonb;
begin
    if p_table_number is null or p_table_number not between 1 and 500
       or p_customer_name is null
       or length(trim(p_customer_name)) not between 1 and 80
       or jsonb_typeof(p_items) <> 'array'
       or jsonb_array_length(p_items) not between 1 and 20
    then
        raise exception 'Invalid order input'
            using errcode = '22023';
    end if;

    -- Public endpoint only accepts demo table 4.
    if p_table_number <> 4 then
        raise exception 'Demo ordering is restricted to table 4'
            using errcode = '42501';
    end if;

    select id into v_table
    from public.cafe_tables
    where table_number = p_table_number
    for update;

    if v_table is null then
        raise exception 'Table not found';
    end if;

    v_subtotal := 0;
    v_count := 0;

    for v_item in select value from jsonb_array_elements(p_items)
    loop
        v_count := v_count + 1;

        if jsonb_typeof(v_item) <> 'object'
           or not (v_item ? 'id')
           or not (v_item ? 'quantity')
           or (v_item->>'quantity') !~ '^[0-9]+$'
           or (v_item->>'quantity')::integer not between 1 and 10
        then
            raise exception 'Invalid order item'
                using errcode = '22023';
        end if;

        select id,name,name_ar,price
        into v_product
        from public.menu_items
        where id = (v_item->>'id')::uuid
          and is_available = true;

        if not found then
            raise exception 'Unavailable menu item';
        end if;

        v_subtotal := v_subtotal +
            v_product.price * (v_item->>'quantity')::integer;

        v_order_items := v_order_items || jsonb_build_array(
            jsonb_build_object(
                'id',v_product.id,
                'name',v_product.name,
                'name_ar',v_product.name_ar,
                'price',v_product.price,
                'quantity',(v_item->>'quantity')::integer
            )
        );
    end loop;

    if v_count = 0 or v_subtotal > 100000 then
        raise exception 'Order total exceeds permitted limit';
    end if;

    v_total := v_subtotal;

    insert into public.orders (
        table_id,customer_name,items,subtotal,total
    )
    values (
        v_table,trim(p_customer_name),v_order_items,
        v_subtotal,v_total
    )
    returning id into v_id;

    perform private.write_audit(
        'order.created','orders',v_id,
        jsonb_build_object(
            'table_number',p_table_number,
            'total',v_total
        )
    );

    return jsonb_build_object(
        'success',true,
        'order_id',v_id,
        'total',v_total,
        'status','new',
        'message','Order sent to the barista.'
    );
end;
$$;

-- ------------------------------------------------------------
-- 8. RPC: PRIVATE DASHBOARD METRICS
-- ------------------------------------------------------------

create or replace function public.get_dashboard_metrics()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_role text;
begin
    if auth.uid() is null then
        raise exception 'Authentication required'
            using errcode = '42501';
    end if;

    v_role := coalesce(auth.jwt()->'app_metadata'->>'role','');

    if v_role not in ('so7ba_admin','cafe_manager') then
        raise exception 'Insufficient privileges'
            using errcode = '42501';
    end if;

    return jsonb_build_object(
        'orders_today',(
            select count(*) from public.orders
            where created_at >= date_trunc('day',now())
        ),
        'revenue_today',(
            select coalesce(sum(total),0)
            from public.orders
            where created_at >= date_trunc('day',now())
              and payment_status = 'paid'
        ),
        'active_orders',(
            select count(*) from public.orders
            where status in ('new','preparing')
        ),
        'new_leads',(
            select count(*) from public.leads
            where status = 'new'
        ),
        'menu_items',(
            select count(*) from public.menu_items
            where is_available = true
        ),
        'updated_at',now()
    );
end;
$$;

-- ------------------------------------------------------------
-- 9. RPC PRIVILEGES
-- ------------------------------------------------------------

revoke all on function public.submit_agency_lead(
    text,text,text,text,text,numeric,numeric
) from public;

revoke all on function public.create_demo_order(
    integer,text,jsonb
) from public;

revoke all on function public.get_dashboard_metrics()
from public;

grant execute on function public.submit_agency_lead(
    text,text,text,text,text,numeric,numeric
) to anon, authenticated;

grant execute on function public.create_demo_order(
    integer,text,jsonb
) to anon, authenticated;

grant execute on function public.get_dashboard_metrics()
to authenticated;

-- ------------------------------------------------------------
-- 10. SEED DATA
-- ------------------------------------------------------------

insert into public.menu_items
(name,name_ar,description,category,price,image_url)
values
(
 'Ethiopia Yirgacheffe',
 'إثيوبيا يرغاشيف',
 'Floral, bergamot, jasmine and citrus.',
 'Coffee',145,
 'https://images.unsplash.com/photo-1447933601403-0c6688de566e?w=800'
),
(
 'Colombia Huila',
 'كولومبيا هويلا',
 'Caramel, red apple and balanced acidity.',
 'Coffee',135,
 'https://images.unsplash.com/photo-1495474472287-4d71bcdd2085?w=800'
),
(
 'Flat White',
 'فلات وايت',
 'Double espresso with silky microfoam.',
 'Espresso Bar',110,
 'https://images.unsplash.com/photo-1461023058943-07fcbe16d735?w=800'
),
(
 'Spanish Latte',
 'سبانيش لاتيه',
 'Espresso, milk and condensed milk.',
 'Espresso Bar',125,
 'https://images.unsplash.com/photo-1461023058943-07fcbe16d735?w=800'
),
(
 'V60 Pour Over',
 'قهوة مقطرة V60',
 'Hand-brewed specialty single origin.',
 'Manual Brew',160,
 'https://images.unsplash.com/photo-1442512595331-e89e73853f31?w=800'
),
(
 'Pistachio Croissant',
 'كرواسون بالفستق',
 'Butter pastry with pistachio cream.',
 'Bakery',95,
 'https://images.unsplash.com/photo-1555507036-ab1f4038808a?w=800'
)
on conflict do nothing;

insert into public.cafe_tables(table_number,capacity)
values (1,2),(2,2),(3,4),(4,2),(5,4),(6,6)
on conflict(table_number) do nothing;

insert into public.leads (
 full_name,email,phone,business_name,service_type,
 monthly_revenue,projected_profit,status
)
values
(
 'Omar Hassan','omar@example.com','+201000000001',
 'Noir Coffee House','qr_pos',85000,12500,'new'
),
(
 'Mariam Adel','mariam@example.com','+201000000002',
 'Maison Roastery','digital_ecosystem',120000,18000,'contacted'
)
on conflict do nothing;

-- Historical sample orders are inserted only once.
insert into public.orders (
 table_id,customer_name,items,subtotal,total,status,payment_status
)
select
 t.id,
 'Demo Guest',
 '[{"name":"Flat White","quantity":2,"price":110}]'::jsonb,
 220,220,'served','paid'
from public.cafe_tables t
where t.table_number = 1
and not exists (select 1 from public.orders);

-- ============================================================
-- SO7BA | STAFF OPERATIONS RPC EXTENSION
-- ============================================================

create or replace function private.require_staff()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_role text;
begin
    if auth.uid() is null then
        raise exception 'Authentication required'
            using errcode = '42501';
    end if;

    v_role := coalesce(auth.jwt()->'app_metadata'->>'role','');

    if v_role not in ('so7ba_admin','cafe_manager') then
        raise exception 'Staff access required'
            using errcode = '42501';
    end if;
end;
$$;

revoke all on function private.require_staff()
from public, anon, authenticated;

create or replace function public.staff_get_orders()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
    perform private.require_staff();

    return coalesce((
        select jsonb_agg(to_jsonb(x) order by x.created_at desc)
        from (
            select id,order_number,customer_name,items,
                   subtotal,total,status,payment_status,
                   created_at,table_id
            from public.orders
            order by created_at desc
            limit 200
        ) x
    ),'[]'::jsonb);
end;
$$;

create or replace function public.staff_get_leads()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
    perform private.require_staff();

    return coalesce((
        select jsonb_agg(to_jsonb(x) order by x.created_at desc)
        from (
            select id,full_name,email,phone,business_name,
                   service_type,monthly_revenue,projected_profit,
                   source,status,created_at
            from public.leads
            order by created_at desc
            limit 200
        ) x
    ),'[]'::jsonb);
end;
$$;

create or replace function public.staff_get_menu()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
    perform private.require_staff();

    return coalesce((
        select jsonb_agg(to_jsonb(x) order by x.category,x.name)
        from (
            select id,name,name_ar,description,category,
                   price,image_url,is_available
            from public.menu_items
            order by category,name
        ) x
    ),'[]'::jsonb);
end;
$$;

create or replace function public.staff_update_order(
    p_order_id uuid,
    p_status text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_id uuid;
begin
    perform private.require_staff();

    if p_status not in ('new','preparing','served','cancelled') then
        raise exception 'Invalid order status';
    end if;

    update public.orders
    set status=p_status,updated_at=now()
    where id=p_order_id
    returning id into v_id;

    if v_id is null then
        raise exception 'Order not found';
    end if;

    perform private.write_audit(
        'order.status_updated','orders',v_id,
        jsonb_build_object('status',p_status)
    );

    return jsonb_build_object('success',true,'id',v_id,'status',p_status);
end;
$$;

create or replace function public.staff_update_lead(
    p_lead_id uuid,
    p_status text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_id uuid;
begin
    perform private.require_staff();

    if p_status not in ('new','contacted','qualified','won','lost') then
        raise exception 'Invalid lead status';
    end if;

    update public.leads
    set status=p_status,updated_at=now()
    where id=p_lead_id
    returning id into v_id;

    if v_id is null then
        raise exception 'Lead not found';
    end if;

    perform private.write_audit(
        'lead.status_updated','leads',v_id,
        jsonb_build_object('status',p_status)
    );

    return jsonb_build_object('success',true,'id',v_id,'status',p_status);
end;
$$;

create or replace function public.staff_save_menu_item(
    p_id uuid,
    p_name text,
    p_name_ar text,
    p_description text,
    p_category text,
    p_price numeric,
    p_image_url text,
    p_is_available boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_id uuid;
begin
    perform private.require_staff();

    if p_name is null or length(trim(p_name)) not between 2 and 100
       or p_name_ar is null or length(trim(p_name_ar)) not between 2 and 100
       or p_category is null or length(trim(p_category)) not between 2 and 60
       or p_price is null or p_price not between 0 and 100000
       or p_description is not null and length(p_description)>500
       or p_image_url is not null and
          (length(p_image_url)>2048 or p_image_url !~ '^https://')
    then
        raise exception 'Invalid menu item';
    end if;

    if p_id is null then
        insert into public.menu_items(
            name,name_ar,description,category,price,image_url,is_available
        )
        values(
            trim(p_name),trim(p_name_ar),p_description,trim(p_category),
            p_price,p_image_url,p_is_available
        )
        returning id into v_id;
    else
        update public.menu_items
        set name=trim(p_name),
            name_ar=trim(p_name_ar),
            description=p_description,
            category=trim(p_category),
            price=p_price,
            image_url=p_image_url,
            is_available=p_is_available,
            updated_at=now()
        where id=p_id
        returning id into v_id;

        if v_id is null then raise exception 'Menu item not found'; end if;
    end if;

    perform private.write_audit(
        'menu.saved','menu_items',v_id,'{}'::jsonb
    );

    return jsonb_build_object('success',true,'id',v_id);
end;
$$;

create or replace function public.staff_delete_menu_item(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
    perform private.require_staff();

    update public.menu_items
    set is_available=false,updated_at=now()
    where id=p_id;

    if not found then raise exception 'Menu item not found'; end if;

    perform private.write_audit(
        'menu.archived','menu_items',p_id,'{}'::jsonb
    );

    return jsonb_build_object('success',true);
end;
$$;

do $$ begin
    if not exists (select 1 from pg_publication_tables
                   where pubname='supabase_realtime' and tablename='orders') then
        alter publication supabase_realtime add table orders;
    end if;
end $$;

create or replace function public.get_demo_menu()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
    return coalesce((
        select jsonb_agg(to_jsonb(x) order by x.name)
        from (
            select id,name,name_ar,price,image_url
            from public.menu_items
            where is_available = true
            order by name
        ) x
    ),'[]'::jsonb);
end;
$$;

revoke all on function public.get_demo_menu() from public;
grant execute on function public.get_demo_menu() to anon, authenticated;

revoke all on function public.staff_get_orders() from public,anon;
revoke all on function public.staff_get_leads() from public,anon;
revoke all on function public.staff_get_menu() from public,anon;
revoke all on function public.staff_update_order(uuid,text) from public,anon;
revoke all on function public.staff_update_lead(uuid,text) from public,anon;
revoke all on function public.staff_save_menu_item(uuid,text,text,text,text,numeric,text,boolean) from public,anon;
revoke all on function public.staff_delete_menu_item(uuid) from public,anon;

grant execute on function public.staff_get_orders() to authenticated;
grant execute on function public.staff_get_leads() to authenticated;
grant execute on function public.staff_get_menu() to authenticated;
grant execute on function public.staff_update_order(uuid,text) to authenticated;
grant execute on function public.staff_update_lead(uuid,text) to authenticated;
grant execute on function public.staff_save_menu_item(uuid,text,text,text,text,numeric,text,boolean) to authenticated;
grant execute on function public.staff_delete_menu_item(uuid) to authenticated;

-- ------------------------------------------------------------
-- 11. FINAL PRIVILEGE HARDENING
-- ------------------------------------------------------------

revoke create on schema public from public, anon, authenticated;

commit;

-- IMPORTANT:
-- 1. Configure Auth users with app_metadata.role = so7ba_admin.
-- 2. Keep service_role credentials server-side only.
-- 3. Add rate limiting / CAPTCHA at the API edge for public RPCs.
-- 4. For production restaurant deployments, replace the demo-only
--    table-4 rule with tenant-scoped authorization and QR tokens.