-- ============================================================================
-- SCRIPT DE ENDURECIMIENTO DE PRODUCCIÓN (SEGURIDAD RLS, RPCS E ÍNDICES)
-- Carnicería Mostrador - Ejecutar en Supabase -> SQL Editor (New Query)
-- ============================================================================

-- 1. EVOLUCIÓN DE ESQUEMA: PLU/BALANZA, COSTO HISTÓRICO EN VENTA E IDEMPOTENCIA EN CIERRES Z
ALTER TABLE IF EXISTS public.products ADD COLUMN IF NOT EXISTS plu INTEGER;
ALTER TABLE IF EXISTS public.products ADD COLUMN IF NOT EXISTS barcode TEXT;
ALTER TABLE IF EXISTS public.sale_items ADD COLUMN IF NOT EXISTS unit_cost NUMERIC DEFAULT 0;
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS client_mutation_id UUID UNIQUE;

-- 2. FUNCIÓN AUXILIAR SEGURA DE ROL (SIN RECURSIÓN EN RLS)
CREATE OR REPLACE FUNCTION public.get_my_role()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT COALESCE(
        (SELECT p.role::text FROM public.profiles p WHERE p.id = auth.uid() LIMIT 1),
        (auth.jwt() -> 'user_metadata' ->> 'role'),
        'cajero'
    );
$$;

REVOKE ALL ON FUNCTION public.get_my_role() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_role() TO authenticated, service_role;

-- 3. REVOCAR POLÍTICAS ABIERTAS A ANON Y APLICAR RLS ESTRICTO POR ROL
DO $$
DECLARE
    t TEXT;
    tables TEXT[] := ARRAY[
        'categories', 'products', 'customers', 'sales', 'sale_items',
        'customer_payments', 'inventory_movements', 'cash_movements',
        'suppliers', 'supplier_purchases', 'supplier_payments',
        'cash_closings', 'audit_logs', 'profiles'
    ];
BEGIN
    FOREACH t IN ARRAY tables LOOP
        IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = t) THEN
            EXECUTE 'ALTER TABLE public.' || quote_ident(t) || ' ENABLE ROW LEVEL SECURITY;';
            EXECUTE 'DROP POLICY IF EXISTS "allow_all_ops_' || t || '" ON public.' || quote_ident(t) || ';';
        END IF;
    END LOOP;
END $$;

-- 3.1 Perfiles (sin recursión infinita)
DROP POLICY IF EXISTS "profiles_select_own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_admin_all" ON public.profiles;

CREATE POLICY "profiles_select_own" ON public.profiles
    FOR SELECT TO authenticated
    USING (id = auth.uid() OR (auth.jwt() -> 'user_metadata' ->> 'role') = 'admin');

CREATE POLICY "profiles_admin_all" ON public.profiles
    FOR ALL TO authenticated
    USING ((auth.jwt() -> 'user_metadata' ->> 'role') = 'admin')
    WITH CHECK ((auth.jwt() -> 'user_metadata' ->> 'role') = 'admin');

-- 3.2 Categorías y Productos
DROP POLICY IF EXISTS "categories_read_all" ON public.categories;
DROP POLICY IF EXISTS "categories_write_staff" ON public.categories;
CREATE POLICY "categories_read_all" ON public.categories
    FOR SELECT TO authenticated USING (true);
CREATE POLICY "categories_write_staff" ON public.categories
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'stock'))
    WITH CHECK (public.get_my_role() IN ('admin', 'stock'));

DROP POLICY IF EXISTS "products_read_all" ON public.products;
DROP POLICY IF EXISTS "products_write_staff" ON public.products;
CREATE POLICY "products_read_all" ON public.products
    FOR SELECT TO authenticated USING (true);
CREATE POLICY "products_write_staff" ON public.products
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'stock'))
    WITH CHECK (public.get_my_role() IN ('admin', 'stock'));

-- 3.3 Clientes y Pagos de Fiados
DROP POLICY IF EXISTS "customers_read_all" ON public.customers;
DROP POLICY IF EXISTS "customers_write_staff" ON public.customers;
CREATE POLICY "customers_read_all" ON public.customers
    FOR SELECT TO authenticated USING (true);
CREATE POLICY "customers_write_staff" ON public.customers
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'))
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero'));

DROP POLICY IF EXISTS "payments_staff" ON public.customer_payments;
CREATE POLICY "payments_staff" ON public.customer_payments
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'))
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero'));

-- 3.4 Ventas y Líneas de Ticket
DROP POLICY IF EXISTS "sales_staff" ON public.sales;
CREATE POLICY "sales_staff" ON public.sales
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero', 'stock'))
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero', 'stock'));

DROP POLICY IF EXISTS "sale_items_staff" ON public.sale_items;
CREATE POLICY "sale_items_staff" ON public.sale_items
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero', 'stock'))
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero', 'stock'));

-- 3.5 Inventario y Movimientos de Caja / Cierres Z
DROP POLICY IF EXISTS "inventory_movements_staff" ON public.inventory_movements;
CREATE POLICY "inventory_movements_staff" ON public.inventory_movements
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'stock'))
    WITH CHECK (public.get_my_role() IN ('admin', 'stock'));

DROP POLICY IF EXISTS "cash_movements_staff" ON public.cash_movements;
CREATE POLICY "cash_movements_staff" ON public.cash_movements
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'))
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero'));

DROP POLICY IF EXISTS "cash_closings_staff" ON public.cash_closings;
CREATE POLICY "cash_closings_staff" ON public.cash_closings
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'))
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero'));

-- 3.6 Proveedores (Solo Administrador)
DROP POLICY IF EXISTS "suppliers_admin_only" ON public.suppliers;
CREATE POLICY "suppliers_admin_only" ON public.suppliers
    FOR ALL TO authenticated
    USING (public.get_my_role() = 'admin')
    WITH CHECK (public.get_my_role() = 'admin');

DROP POLICY IF EXISTS "supplier_purchases_admin_only" ON public.supplier_purchases;
CREATE POLICY "supplier_purchases_admin_only" ON public.supplier_purchases
    FOR ALL TO authenticated
    USING (public.get_my_role() = 'admin')
    WITH CHECK (public.get_my_role() = 'admin');

DROP POLICY IF EXISTS "supplier_payments_admin_only" ON public.supplier_payments;
CREATE POLICY "supplier_payments_admin_only" ON public.supplier_payments
    FOR ALL TO authenticated
    USING (public.get_my_role() = 'admin')
    WITH CHECK (public.get_my_role() = 'admin');

-- 3.7 Bitácora de Auditoría (ESTRICTAMENTE INMUTABLE: solo SELECT para admin, INSERT vía RPC, sin UPDATE/DELETE)
DROP POLICY IF EXISTS "audit_logs_admin_read" ON public.audit_logs;
CREATE POLICY "audit_logs_admin_read" ON public.audit_logs
    FOR SELECT TO authenticated
    USING (public.get_my_role() = 'admin');

-- 4. ENDURECIMIENTO DE RPC CRÍTICO: rpc_process_sale
-- - SET search_path = public
-- - Precio unitario y costo histórico leídos desde catálogo en BD (evita manipulación desde cliente)
-- - p_override_credit_limit solo permitido para rol 'admin'
CREATE OR REPLACE FUNCTION public.rpc_process_sale(
    p_customer_id UUID DEFAULT NULL,
    p_method TEXT DEFAULT 'Efectivo',
    p_items JSONB DEFAULT '[]'::jsonb,
    p_tendered NUMERIC DEFAULT NULL,
    p_change NUMERIC DEFAULT 0,
    p_client_mutation_id UUID DEFAULT NULL,
    p_override_credit_limit BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_sale_id UUID;
    v_ticket_num BIGINT;
    v_total NUMERIC := 0;
    v_item RECORD;
    v_prod_stock NUMERIC;
    v_prod_name TEXT;
    v_prod_price NUMERIC;
    v_prod_cost NUMERIC;
    v_prod_unit TEXT;
    v_effective_price NUMERIC;
    v_line_total NUMERIC;
    v_cust_balance NUMERIC;
    v_credit_limit NUMERIC;
    v_allow_credit BOOLEAN := TRUE;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
    v_can_override BOOLEAN := FALSE;
BEGIN
    IF v_current_user_id IS NULL THEN
        RAISE EXCEPTION 'Sesión no autenticada.' USING ERRCODE = '42501';
    END IF;

    v_can_override := p_override_credit_limit AND (v_role = 'admin');

    -- Idempotencia
    IF p_client_mutation_id IS NOT NULL THEN
        SELECT id, ticket_number, total, tendered, change_returned, created_at
        INTO v_sale_id, v_ticket_num, v_total, p_tendered, p_change, v_now
        FROM public.sales
        WHERE client_mutation_id = p_client_mutation_id;

        IF FOUND THEN
            RETURN jsonb_build_object(
                'id', v_sale_id,
                'ticketNumber', v_ticket_num,
                'total', v_total,
                'tendered', p_tendered,
                'change', p_change,
                'date', v_now,
                'isIdempotentReplay', true
            );
        END IF;
    END IF;

    IF jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'El ticket no puede estar vacío.' USING ERRCODE = '20001';
    END IF;

    IF p_method = 'Fiado' AND p_customer_id IS NULL THEN
        RAISE EXCEPTION 'Para ventas a Fiado es obligatorio asignar un cliente.' USING ERRCODE = '20002';
    END IF;

    v_ticket_num := nextval('public.ticket_number_seq');

    -- Insertar cabecera provisional (total se actualiza exacto tras calcular líneas con precios del servidor)
    INSERT INTO public.sales (
        customer_id, method, subtotal, total, tendered, change_returned,
        status, ticket_number, client_mutation_id, created_at
    ) VALUES (
        p_customer_id, p_method, 0, 0, COALESCE(p_tendered, 0), COALESCE(p_change, 0),
        'completed', v_ticket_num, p_client_mutation_id, v_now
    ) RETURNING id INTO v_sale_id;

    -- Procesar ítems con bloqueo de fila y precio/costo oficial del catálogo
    FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS x(
        productId UUID, qty NUMERIC, price NUMERIC, name TEXT, unit TEXT
    )
    LOOP
        IF v_item.qty IS NULL OR v_item.qty <= 0 THEN
            RAISE EXCEPTION 'Cantidad inválida para producto %: %', v_item.name, v_item.qty USING ERRCODE = '20003';
        END IF;

        SELECT stock, name, unit, price, COALESCE(cost, 0)
        INTO v_prod_stock, v_prod_name, v_prod_unit, v_prod_price, v_prod_cost
        FROM public.products
        WHERE id = v_item.productId
        FOR UPDATE;

        IF FOUND THEN
            v_effective_price := COALESCE(v_prod_price, v_item.price);
            IF v_effective_price IS NULL OR v_effective_price <= 0 THEN
                RAISE EXCEPTION 'Precio inválido para producto %.', v_prod_name USING ERRCODE = '20004';
            END IF;

            v_line_total := ROUND(v_item.qty * v_effective_price);
            v_total := v_total + v_line_total;

            UPDATE public.products
            SET stock = ROUND((stock - v_item.qty)::numeric, 3),
                updated_at = v_now
            WHERE id = v_item.productId;

            INSERT INTO public.sale_items (
                sale_id, product_id, product_name, unit, unit_price, unit_cost, quantity, total_price, created_at
            ) VALUES (
                v_sale_id, v_item.productId, COALESCE(v_prod_name, v_item.name),
                COALESCE(v_prod_unit, v_item.unit, 'kg'), v_effective_price, v_prod_cost, v_item.qty, v_line_total, v_now
            );
        ELSE
            IF v_item.price IS NULL OR v_item.price <= 0 THEN
                RAISE EXCEPTION 'Precio inválido para producto %.', v_item.name USING ERRCODE = '20004';
            END IF;
            v_line_total := ROUND(v_item.qty * v_item.price);
            v_total := v_total + v_line_total;

            INSERT INTO public.sale_items (
                sale_id, product_name, unit, unit_price, unit_cost, quantity, total_price, created_at
            ) VALUES (
                v_sale_id, v_item.name, COALESCE(v_item.unit, 'kg'),
                v_item.price, 0, v_item.qty, v_line_total, v_now
            );
        END IF;
    END LOOP;

    IF v_total <= 0 THEN
        RAISE EXCEPTION 'El importe total de la venta debe ser mayor a 0.' USING ERRCODE = '20005';
    END IF;

    IF p_tendered IS NULL OR p_tendered <= 0 THEN
        p_tendered := v_total;
    END IF;

    UPDATE public.sales
    SET subtotal = v_total,
        total = v_total,
        tendered = p_tendered,
        change_returned = GREATEST(0, p_tendered - v_total)
    WHERE id = v_sale_id;

    -- Validación estricta de fiado
    IF p_method = 'Fiado' AND p_customer_id IS NOT NULL THEN
        SELECT balance, credit_limit, COALESCE(allow_credit, true)
        INTO v_cust_balance, v_credit_limit, v_allow_credit
        FROM public.customers
        WHERE id = p_customer_id
        FOR UPDATE;

        IF FOUND THEN
            IF v_allow_credit = false AND NOT v_can_override THEN
                RAISE EXCEPTION 'Este cliente tiene las ventas a fiado inhabilitadas. Requiere autorización de un Administrador.'
                    USING ERRCODE = '20051';
            END IF;

            IF COALESCE(v_credit_limit, 0) > 0
               AND (COALESCE(v_cust_balance, 0) + v_total) > v_credit_limit
               AND NOT v_can_override THEN
                RAISE EXCEPTION 'Límite de fiado excedido (Límite: $%, Deuda actual: $%, Venta: $%). Requiere autorización de un Administrador.',
                    v_credit_limit, COALESCE(v_cust_balance, 0), v_total
                    USING ERRCODE = '20050';
            END IF;

            UPDATE public.customers
            SET balance = ROUND((COALESCE(balance, 0) + v_total)::numeric, 2),
                updated_at = v_now
            WHERE id = p_customer_id;
        END IF;
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_current_user_id,
        'CREATE_SALE',
        'sales',
        v_sale_id,
        jsonb_build_object(
            'ticketNumber', v_ticket_num,
            'total', v_total,
            'method', p_method,
            'customerId', p_customer_id,
            'creditOverrideByAdmin', v_can_override
        )
    );

    RETURN jsonb_build_object(
        'id', v_sale_id,
        'ticketNumber', v_ticket_num,
        'total', v_total,
        'tendered', p_tendered,
        'change', GREATEST(0, p_tendered - v_total),
        'date', v_now
    );
END;
$$;

-- 5. FIJAR search_path Y REVOCAR PERMISOS DE ANON EN TODOS LOS RPCS
DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN (
        SELECT oid::regprocedure AS func_signature
        FROM pg_proc
        WHERE proname IN (
            'rpc_process_sale',
            'rpc_void_sale',
            'rpc_add_inventory_movement',
            'rpc_add_payment',
            'rpc_add_cash_movement',
            'rpc_get_audit_logs',
            'rpc_bulk_update_prices',
            'rpc_save_supplier',
            'rpc_add_supplier_purchase',
            'rpc_add_supplier_payment'
        )
        AND pronamespace = 'public'::regnamespace
    ) LOOP
        EXECUTE 'ALTER FUNCTION ' || r.func_signature || ' SET search_path = public;';
        EXECUTE 'REVOKE ALL ON FUNCTION ' || r.func_signature || ' FROM PUBLIC, anon;';
        EXECUTE 'GRANT EXECUTE ON FUNCTION ' || r.func_signature || ' TO authenticated, service_role;';
    END LOOP;
END $$;

-- 6. ÍNDICES COMPUESTOS PARA REPORTES, MOSTRADOR Y BALANZA
CREATE INDEX IF NOT EXISTS idx_sales_status_created ON public.sales (status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_sale_items_sale_id ON public.sale_items (sale_id);
CREATE INDEX IF NOT EXISTS idx_products_plu_active ON public.products (plu) WHERE is_active = true;
CREATE INDEX IF NOT EXISTS idx_customer_payments_created ON public.customer_payments (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_inventory_movements_created ON public.inventory_movements (created_at DESC);

NOTIFY pgrst, 'reload schema';
