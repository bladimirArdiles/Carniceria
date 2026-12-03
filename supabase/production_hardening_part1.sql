-- ============================================================================
-- SCRIPT DE ENDURECIMIENTO DE PRODUCCIÓN (SEGURIDAD RLS, RPCS E ÍNDICES)
-- Carnicería Mostrador - Ejecutar en Supabase -> SQL Editor (New Query)
-- ============================================================================

-- 1. EVOLUCIÓN DE ESQUEMA: PLU/BALANZA, COSTO HISTÓRICO, IDEMPOTENCIA Y ESTADO ACTIVO
ALTER TABLE IF EXISTS public.products ADD COLUMN IF NOT EXISTS plu INTEGER;
ALTER TABLE IF EXISTS public.products ADD COLUMN IF NOT EXISTS barcode TEXT;
ALTER TABLE IF EXISTS public.sale_items ADD COLUMN IF NOT EXISTS unit_cost NUMERIC DEFAULT 0;
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS client_mutation_id UUID UNIQUE;
ALTER TABLE IF EXISTS public.profiles ADD COLUMN IF NOT EXISTS is_active BOOLEAN NOT NULL DEFAULT true;

-- 2. FUNCIÓN AUXILIAR SEGURA DE ROL (FAIL-CLOSED, SIN user_metadata NI RECURSIÓN EN RLS)
CREATE OR REPLACE FUNCTION public.get_my_role()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT p.role::text
    FROM public.profiles p
    WHERE p.id = auth.uid()
      AND COALESCE(p.is_active, false) = true
    LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_my_role() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_role() TO authenticated, service_role;

-- 3. REVOCAR POLÍTICAS ABIERTAS A ANON Y APLICAR RLS ESTRICTO POR ROL E INMUTABILIDAD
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

-- 3.1 Perfiles (sin user_metadata ni mutación REST directa; mutaciones solo por RPC)
DROP POLICY IF EXISTS "profiles_select_own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_admin_all" ON public.profiles;
DROP POLICY IF EXISTS "profiles_select_own_or_admin" ON public.profiles;

CREATE POLICY "profiles_select_own_or_admin" ON public.profiles
    FOR SELECT TO authenticated
    USING (id = auth.uid() OR public.get_my_role() = 'admin');

-- 3.2 Categorías y Productos (lectura solo usuarios activos; escritura admin/stock)
DROP POLICY IF EXISTS "categories_read_all" ON public.categories;
DROP POLICY IF EXISTS "categories_write_staff" ON public.categories;
CREATE POLICY "categories_read_all" ON public.categories
    FOR SELECT TO authenticated
    USING (public.get_my_role() IS NOT NULL);
CREATE POLICY "categories_write_staff" ON public.categories
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'stock'))
    WITH CHECK (public.get_my_role() IN ('admin', 'stock'));

DROP POLICY IF EXISTS "products_read_all" ON public.products;
DROP POLICY IF EXISTS "products_write_staff" ON public.products;
CREATE POLICY "products_read_all" ON public.products
    FOR SELECT TO authenticated
    USING (public.get_my_role() IS NOT NULL);
CREATE POLICY "products_write_staff" ON public.products
    FOR ALL TO authenticated
    USING (public.get_my_role() IN ('admin', 'stock'))
    WITH CHECK (public.get_my_role() IN ('admin', 'stock'));

-- 3.3 Clientes (lectura usuarios activos; alta/edición admin/cajero; sin DELETE físico)
DROP POLICY IF EXISTS "customers_read_all" ON public.customers;
DROP POLICY IF EXISTS "customers_write_staff" ON public.customers;
DROP POLICY IF EXISTS "customers_insert_staff" ON public.customers;
DROP POLICY IF EXISTS "customers_update_staff" ON public.customers;
CREATE POLICY "customers_read_all" ON public.customers
    FOR SELECT TO authenticated
    USING (public.get_my_role() IS NOT NULL);
CREATE POLICY "customers_insert_staff" ON public.customers
    FOR INSERT TO authenticated
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero'));
CREATE POLICY "customers_update_staff" ON public.customers
    FOR UPDATE TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'))
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero'));

-- 3.4 Pagos de Fiados (INMUTABLE por REST: solo SELECT; escrituras vía rpc_add_payment)
DROP POLICY IF EXISTS "payments_staff" ON public.customer_payments;
DROP POLICY IF EXISTS "payments_read_staff" ON public.customer_payments;
CREATE POLICY "payments_read_staff" ON public.customer_payments
    FOR SELECT TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'));

-- 3.5 Ventas y Líneas de Ticket (INMUTABLE por REST: solo SELECT; alta/anulación vía RPC)
DROP POLICY IF EXISTS "sales_staff" ON public.sales;
DROP POLICY IF EXISTS "sales_read_staff" ON public.sales;
CREATE POLICY "sales_read_staff" ON public.sales
    FOR SELECT TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero', 'stock'));

DROP POLICY IF EXISTS "sale_items_staff" ON public.sale_items;
DROP POLICY IF EXISTS "sale_items_read_staff" ON public.sale_items;
CREATE POLICY "sale_items_read_staff" ON public.sale_items
    FOR SELECT TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero', 'stock'));

-- 3.6 Inventario, Movimientos de Caja y Cierres Z (INMUTABLES contra UPDATE/DELETE por REST)
DROP POLICY IF EXISTS "inventory_movements_staff" ON public.inventory_movements;
DROP POLICY IF EXISTS "inventory_movements_read_staff" ON public.inventory_movements;
CREATE POLICY "inventory_movements_read_staff" ON public.inventory_movements
    FOR SELECT TO authenticated
    USING (public.get_my_role() IN ('admin', 'stock'));

DROP POLICY IF EXISTS "cash_movements_staff" ON public.cash_movements;
DROP POLICY IF EXISTS "cash_movements_read_staff" ON public.cash_movements;
CREATE POLICY "cash_movements_read_staff" ON public.cash_movements
    FOR SELECT TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'));

DROP POLICY IF EXISTS "cash_closings_staff" ON public.cash_closings;
DROP POLICY IF EXISTS "cash_closings_read_staff" ON public.cash_closings;
DROP POLICY IF EXISTS "cash_closings_insert_staff" ON public.cash_closings;
CREATE POLICY "cash_closings_read_staff" ON public.cash_closings
    FOR SELECT TO authenticated
    USING (public.get_my_role() IN ('admin', 'cajero'));
CREATE POLICY "cash_closings_insert_staff" ON public.cash_closings
    FOR INSERT TO authenticated
    WITH CHECK (public.get_my_role() IN ('admin', 'cajero'));

-- 3.7 Proveedores (Solo Administrador; compras y pagos solo SELECT por REST, escrituras vía RPC)
DROP POLICY IF EXISTS "suppliers_admin_only" ON public.suppliers;
CREATE POLICY "suppliers_admin_only" ON public.suppliers
    FOR ALL TO authenticated
    USING (public.get_my_role() = 'admin')
    WITH CHECK (public.get_my_role() = 'admin');

DROP POLICY IF EXISTS "supplier_purchases_admin_only" ON public.supplier_purchases;
DROP POLICY IF EXISTS "supplier_purchases_admin_read" ON public.supplier_purchases;
CREATE POLICY "supplier_purchases_admin_read" ON public.supplier_purchases
    FOR SELECT TO authenticated
    USING (public.get_my_role() = 'admin');

DROP POLICY IF EXISTS "supplier_payments_admin_only" ON public.supplier_payments;
DROP POLICY IF EXISTS "supplier_payments_admin_read" ON public.supplier_payments;
CREATE POLICY "supplier_payments_admin_read" ON public.supplier_payments
    FOR SELECT TO authenticated
    USING (public.get_my_role() = 'admin');

-- 3.8 Bitácora de Auditoría (ESTRICTAMENTE INMUTABLE: solo SELECT para admin)
DROP POLICY IF EXISTS "audit_logs_admin_read" ON public.audit_logs;
CREATE POLICY "audit_logs_admin_read" ON public.audit_logs
    FOR SELECT TO authenticated
    USING (public.get_my_role() = 'admin');

-- ============================================================================
-- 4. RPCS ENDURECIDOS (RBAC ESTRICTO + SET search_path = public + VALIDACIÓN)
-- ============================================================================

-- 4.1 Procesar Venta Atómica (Roles: admin, cajero, stock activos)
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
    v_prod_active BOOLEAN;
    v_line_total NUMERIC;
    v_cust_balance NUMERIC;
    v_credit_limit NUMERIC;
    v_allow_credit BOOLEAN := TRUE;
    v_cust_active BOOLEAN := TRUE;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
    v_can_override BOOLEAN := FALSE;
    v_row RECORD;
    v_found BOOLEAN;
BEGIN
    IF v_current_user_id IS NULL OR v_role IS NULL OR v_role NOT IN ('admin', 'cajero', 'stock') THEN
        RAISE EXCEPTION 'Acceso denegado: cuenta inactiva o sin permisos para registrar ventas.' USING ERRCODE = '42501';
    END IF;

    IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Tarjeta', 'Débito', 'Crédito', 'QR', 'Fiado') THEN
        RAISE EXCEPTION 'Medio de pago inválido.' USING ERRCODE = '20007';
    END IF;

    v_can_override := COALESCE(p_override_credit_limit, FALSE) AND (v_role = 'admin');

    -- Idempotencia
    IF p_client_mutation_id IS NOT NULL THEN
        FOR v_row IN
            SELECT id, ticket_number, total, tendered, change_returned, created_at
            FROM public.sales
            WHERE client_mutation_id = p_client_mutation_id
            LIMIT 1
        LOOP
            RETURN jsonb_build_object(
                'id', v_row.id,
                'ticketNumber', v_row.ticket_number,
                'total', v_row.total,
                'tendered', v_row.tendered,
                'change', v_row.change_returned,
                'date', v_row.created_at,
                'isIdempotentReplay', true
            );
        END LOOP;
    END IF;

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'El ticket no puede estar vacío.' USING ERRCODE = '20001';
    END IF;

    IF p_method = 'Fiado' AND p_customer_id IS NULL THEN
        RAISE EXCEPTION 'Para ventas a Fiado es obligatorio asignar un cliente.' USING ERRCODE = '20002';
    END IF;

    v_ticket_num := nextval('public.ticket_number_seq');

    INSERT INTO public.sales (
        customer_id, method, subtotal, total, tendered, change_returned,
        status, ticket_number, client_mutation_id, created_at
    ) VALUES (
        p_customer_id, p_method, 0, 0, COALESCE(p_tendered, 0), COALESCE(p_change, 0),
        'completed', v_ticket_num, p_client_mutation_id, v_now
    ) RETURNING id INTO v_sale_id;

    -- Procesar ítems exigiendo existencia en catálogo y precio oficial del servidor
    FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS x(
        productId UUID, qty NUMERIC, price NUMERIC, name TEXT, unit TEXT
    )
    LOOP
        IF v_item.productId IS NULL THEN
            RAISE EXCEPTION 'Cada ítem debe referenciar un producto válido del catálogo.' USING ERRCODE = '20006';
        END IF;

        IF v_item.qty IS NULL OR v_item.qty <= 0 THEN
            RAISE EXCEPTION 'Cantidad inválida para producto %.', COALESCE(v_item.name, v_item.productId::text) USING ERRCODE = '20003';
        END IF;

        v_found := FALSE;
        FOR v_row IN
            SELECT stock, name, unit, price, COALESCE(cost, 0) AS cost, COALESCE(is_active, true) AS is_active
            FROM public.products
            WHERE id = v_item.productId
            FOR UPDATE
        LOOP
            v_found := TRUE;
            v_prod_stock := v_row.stock;
            v_prod_name := v_row.name;
            v_prod_unit := v_row.unit;
            v_prod_price := v_row.price;
            v_prod_cost := v_row.cost;
            v_prod_active := v_row.is_active;
        END LOOP;

        IF NOT v_found OR v_prod_active = false THEN
            RAISE EXCEPTION 'Producto no encontrado o inactivo en el catálogo.' USING ERRCODE = '20006';
        END IF;

        IF v_prod_price IS NULL OR v_prod_price <= 0 THEN
            RAISE EXCEPTION 'Precio inválido en catálogo para %.', v_prod_name USING ERRCODE = '20004';
        END IF;

        v_line_total := ROUND(v_item.qty * v_prod_price);
        v_total := v_total + v_line_total;

        UPDATE public.products
        SET stock = ROUND((stock - v_item.qty)::numeric, 3),
            updated_at = v_now
        WHERE id = v_item.productId;

        INSERT INTO public.sale_items (
            sale_id, product_id, product_name, unit, unit_price, unit_cost, quantity, total_price, created_at
        ) VALUES (
            v_sale_id, v_item.productId, v_prod_name,
            COALESCE(v_prod_unit, 'kg'), v_prod_price, v_prod_cost, v_item.qty, v_line_total, v_now
        );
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

    -- Validación estricta de fiado (cliente obligatorio existente y activo)
    IF p_method = 'Fiado' AND p_customer_id IS NOT NULL THEN
        v_found := FALSE;
        FOR v_row IN
            SELECT balance, credit_limit, COALESCE(allow_credit, true) AS allow_credit, COALESCE(is_active, true) AS is_active
            FROM public.customers
            WHERE id = p_customer_id
            FOR UPDATE
        LOOP
            v_found := TRUE;
            v_cust_balance := v_row.balance;
            v_credit_limit := v_row.credit_limit;
            v_allow_credit := v_row.allow_credit;
            v_cust_active := v_row.is_active;
        END LOOP;

        IF NOT v_found OR v_cust_active = false THEN
            RAISE EXCEPTION 'El cliente seleccionado para Fiado no existe o está inactivo.' USING ERRCODE = '20052';
        END IF;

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

-- 4.2 Anulación de Venta (Solo Administrador)
CREATE OR REPLACE FUNCTION public.rpc_void_sale(
    p_sale_id UUID,
    p_reason TEXT DEFAULT 'Anulación solicitada en mostrador'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_sale_status TEXT;
    v_sale_method TEXT;
    v_sale_customer_id UUID;
    v_sale_total NUMERIC;
    v_sale_ticket_num BIGINT;
    v_item RECORD;
    v_row RECORD;
    v_found BOOLEAN := FALSE;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador activo puede anular ventas.' USING ERRCODE = '42501';
    END IF;

    FOR v_row IN
        SELECT status, method, customer_id, total, ticket_number
        FROM public.sales
        WHERE id = p_sale_id
        FOR UPDATE
    LOOP
        v_found := TRUE;
        v_sale_status := v_row.status;
        v_sale_method := v_row.method;
        v_sale_customer_id := v_row.customer_id;
        v_sale_total := v_row.total;
        v_sale_ticket_num := v_row.ticket_number;
    END LOOP;

    IF NOT v_found THEN
        RAISE EXCEPTION 'Venta no encontrada.' USING ERRCODE = '20010';
    END IF;

    IF v_sale_status = 'voided' THEN
        RETURN jsonb_build_object(
            'success', true,
            'alreadyVoided', true,
            'saleId', p_sale_id
        );
    END IF;

    UPDATE public.sales
    SET status = 'voided',
        voided_at = v_now,
        void_reason = left(COALESCE(NULLIF(TRIM(p_reason), ''), 'Anulación solicitada por Administrador'), 200),
        voided_by = v_current_user_id
    WHERE id = p_sale_id;

    FOR v_item IN SELECT product_id, quantity FROM public.sale_items WHERE sale_id = p_sale_id
    LOOP
        IF v_item.product_id IS NOT NULL THEN
            UPDATE public.products
            SET stock = ROUND((stock + v_item.quantity)::numeric, 3),
                updated_at = v_now
            WHERE id = v_item.product_id;
        END IF;
    END LOOP;

    IF v_sale_method = 'Fiado' AND v_sale_customer_id IS NOT NULL THEN
        UPDATE public.customers
        SET balance = GREATEST(0, ROUND((COALESCE(balance, 0) - v_sale_total)::numeric, 2)),
            updated_at = v_now
        WHERE id = v_sale_customer_id;
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_current_user_id,
        'VOID_SALE',
        'sales',
        p_sale_id,
        jsonb_build_object(
            'ticketNumber', v_sale_ticket_num,
            'totalReversed', v_sale_total,
            'method', v_sale_method,
            'reason', left(COALESCE(p_reason, ''), 200)
        )
    );

    RETURN jsonb_build_object(
        'success', true,
        'saleId', p_sale_id,
        'voidedAt', v_now
    );
END;
$$;

-- 4.3 Movimiento de Stock (Roles: admin, stock; con idempotencia)
CREATE OR REPLACE FUNCTION public.rpc_add_inventory_movement(
    p_product_id UUID,
    p_type TEXT,
    p_qty NUMERIC,
    p_cost NUMERIC DEFAULT 0,
    p_note TEXT DEFAULT '',
    p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_prod_id UUID;
    v_prev_stock NUMERIC;
    v_delta NUMERIC;
    v_new_stock NUMERIC;
    v_mov_id UUID;
    v_existing RECORD;
    v_row RECORD;
    v_found BOOLEAN := FALSE;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role IS NULL OR v_role NOT IN ('admin', 'stock') THEN
        RAISE EXCEPTION 'Acceso denegado: solo Administrador o Encargado de Stock puede registrar movimientos.' USING ERRCODE = '42501';
    END IF;

    IF p_client_mutation_id IS NOT NULL THEN
        FOR v_existing IN
            SELECT id, product_id, type, delta, resulting_stock, created_at
            FROM public.inventory_movements
            WHERE client_mutation_id = p_client_mutation_id
            LIMIT 1
        LOOP
            RETURN jsonb_build_object(
                'id', v_existing.id,
                'productId', v_existing.product_id,
                'type', v_existing.type,
                'delta', v_existing.delta,
                'resultingStock', v_existing.resulting_stock,
                'createdAt', v_existing.created_at,
                'isIdempotentReplay', true
            );
        END LOOP;
    END IF;

    IF p_qty IS NULL OR p_qty < 0 THEN
        RAISE EXCEPTION 'La cantidad no puede ser negativa.' USING ERRCODE = '20020';
    END IF;

    IF p_cost IS NOT NULL AND p_cost < 0 THEN
        RAISE EXCEPTION 'El costo no puede ser negativo.' USING ERRCODE = '20023';
    END IF;

    FOR v_row IN
        SELECT id, stock
        FROM public.products
        WHERE id = p_product_id
        FOR UPDATE
    LOOP
        v_found := TRUE;
        v_prod_id := v_row.id;
        v_prev_stock := v_row.stock;
    END LOOP;

    IF NOT v_found THEN
        RAISE EXCEPTION 'Producto no encontrado.' USING ERRCODE = '20021';
    END IF;

    v_prev_stock := COALESCE(v_prev_stock, 0);

    IF p_type = 'compra' THEN
        v_delta := p_qty;
    ELSIF p_type = 'merma' THEN
        v_delta := -p_qty;
    ELSIF p_type = 'ajuste' THEN
        v_delta := ROUND((p_qty - v_prev_stock)::numeric, 3);
    ELSE
        RAISE EXCEPTION 'Tipo de movimiento inválido.' USING ERRCODE = '20022';
    END IF;

    v_new_stock := ROUND((v_prev_stock + v_delta)::numeric, 3);

    UPDATE public.products
    SET stock = v_new_stock,
        updated_at = v_now
    WHERE id = p_product_id;

    INSERT INTO public.inventory_movements (
        product_id, type, delta, previous_stock, resulting_stock,
        total_cost, note, client_mutation_id, created_at
    ) VALUES (
        p_product_id, p_type, v_delta, v_prev_stock, v_new_stock,
        COALESCE(p_cost, 0), left(COALESCE(p_note, ''), 250), p_client_mutation_id, v_now
    ) RETURNING id INTO v_mov_id;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_current_user_id,
        'STOCK_MOVEMENT',
        'inventory_movements',
        v_mov_id,
        jsonb_build_object(
            'productId', p_product_id,
            'type', p_type,
            'delta', v_delta,
            'previousStock', v_prev_stock,
            'resultingStock', v_new_stock
        )
    );

    RETURN jsonb_build_object(
        'id', v_mov_id,
        'productId', p_product_id,
        'type', p_type,
        'delta', v_delta,
        'resultingStock', v_new_stock,
        'createdAt', v_now
    );
END;
$$;

-- 4.4 Cobro a Cliente / Fiados (Roles: admin, cajero; con idempotencia)
CREATE OR REPLACE FUNCTION public.rpc_add_payment(
    p_customer_id UUID,
    p_amount NUMERIC,
    p_method TEXT DEFAULT 'Efectivo',
    p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cust_id UUID;
    v_prev_balance NUMERIC;
    v_new_balance NUMERIC;
    v_payment_id UUID;
    v_existing RECORD;
    v_row RECORD;
    v_found BOOLEAN := FALSE;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
        RAISE EXCEPTION 'Acceso denegado: solo Administrador o Cajero puede registrar pagos de clientes.' USING ERRCODE = '42501';
    END IF;

    IF p_client_mutation_id IS NOT NULL THEN
        FOR v_existing IN
            SELECT id, customer_id, amount, method, created_at
            FROM public.customer_payments
            WHERE client_mutation_id = p_client_mutation_id
            LIMIT 1
        LOOP
            RETURN jsonb_build_object(
                'id', v_existing.id,
                'customerId', v_existing.customer_id,
                'amount', v_existing.amount,
                'method', v_existing.method,
                'date', v_existing.created_at,
                'isIdempotentReplay', true
            );
        END LOOP;
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'El importe de pago debe ser mayor a 0.' USING ERRCODE = '20030';
    END IF;

    IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Tarjeta', 'Débito', 'Crédito', 'QR') THEN
        RAISE EXCEPTION 'Medio de pago inválido.' USING ERRCODE = '20032';
    END IF;

    FOR v_row IN
        SELECT id, balance
        FROM public.customers
        WHERE id = p_customer_id
        FOR UPDATE
    LOOP
        v_found := TRUE;
        v_cust_id := v_row.id;
        v_prev_balance := v_row.balance;
    END LOOP;

    IF NOT v_found THEN
        RAISE EXCEPTION 'Cliente no encontrado.' USING ERRCODE = '20031';
    END IF;

    v_prev_balance := COALESCE(v_prev_balance, 0);
    v_new_balance := GREATEST(0, ROUND((v_prev_balance - p_amount)::numeric, 2));

    UPDATE public.customers
    SET balance = v_new_balance,
        updated_at = v_now
    WHERE id = p_customer_id;

    INSERT INTO public.customer_payments (
        customer_id, amount, method, client_mutation_id, created_at
    ) VALUES (
        p_customer_id, p_amount, p_method, p_client_mutation_id, v_now
    ) RETURNING id INTO v_payment_id;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_current_user_id,
        'CUSTOMER_PAYMENT',
        'customer_payments',
        v_payment_id,
        jsonb_build_object(
            'customerId', p_customer_id,
            'amount', p_amount,
            'method', p_method,
            'previousBalance', v_prev_balance,
            'newBalance', v_new_balance
        )
    );

    RETURN jsonb_build_object(
        'id', v_payment_id,
        'customerId', p_customer_id,
        'amount', p_amount,
        'method', p_method,
        'newBalance', v_new_balance,
        'date', v_now
    );
END;
$$;

-- 4.5 Movimientos/Egresos de Caja (Roles: admin, cajero)
CREATE OR REPLACE FUNCTION public.rpc_add_cash_movement(
    p_type TEXT,
    p_category TEXT DEFAULT 'Varios',
    p_amount NUMERIC DEFAULT NULL,
    p_note TEXT DEFAULT '',
    p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_mov_id UUID;
    v_row RECORD;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
        RAISE EXCEPTION 'Acceso denegado: solo Administrador o Cajero puede registrar movimientos de caja.' USING ERRCODE = '42501';
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'El importe debe ser mayor a 0.' USING ERRCODE = '20040';
    END IF;

    IF p_type NOT IN ('egreso', 'ingreso') THEN
        RAISE EXCEPTION 'Tipo de movimiento inválido.' USING ERRCODE = '20041';
    END IF;

    IF p_client_mutation_id IS NOT NULL THEN
        FOR v_row IN
            SELECT id, created_at
            FROM public.cash_movements
            WHERE client_mutation_id = p_client_mutation_id
            LIMIT 1
        LOOP
            RETURN jsonb_build_object(
                'id', v_row.id,
                'type', p_type,
                'category', p_category,
                'amount', p_amount,
                'note', p_note,
                'createdAt', v_row.created_at,
                'isIdempotentReplay', true
            );
        END LOOP;
    END IF;

    INSERT INTO public.cash_movements (
        type, category, amount, note, user_id, client_mutation_id, created_at
    ) VALUES (
        p_type, left(COALESCE(NULLIF(TRIM(p_category), ''), 'Varios'), 60),
        p_amount, left(COALESCE(p_note, ''), 250), v_current_user_id, p_client_mutation_id, v_now
    ) RETURNING id INTO v_mov_id;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_current_user_id,
        CASE WHEN p_type = 'egreso' THEN 'CASH_EXPENSE' ELSE 'CASH_INFLOW' END,
        'cash_movements',
        v_mov_id,
        jsonb_build_object(
            'type', p_type,
            'category', left(COALESCE(p_category, 'Varios'), 60),
            'amount', p_amount,
            'note', left(COALESCE(p_note, ''), 250)
        )
    );

    RETURN jsonb_build_object(
        'id', v_mov_id,
        'type', p_type,
        'category', left(COALESCE(p_category, 'Varios'), 60),
        'amount', p_amount,
        'note', left(COALESCE(p_note, ''), 250),
        'createdAt', v_now
    );
END;
$$;
