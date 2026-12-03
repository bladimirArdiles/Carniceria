-- ============================================================================
-- REPARACIÓN DE SINCRONIZACIÓN: TRIGGERS DUPLICADOS, ENUMS Y cash_closings
-- Ejecutar en Supabase -> SQL Editor (New Query)
-- ============================================================================

-- 0. ELIMINAR TRIGGERS ANTIGUOS QUE DUPLICABAN DESCUENTOS DE SALDO / STOCK
-- (Evita que al pagar un fiado se descuente el doble: una vez en el RPC y otra vez en un trigger viejo)
DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN (
        SELECT t.tgname, c.relname
        FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public'
          AND NOT t.tgisinternal
          AND c.relname IN ('customer_payments', 'sales', 'sale_items', 'inventory_movements')
          AND t.tgname NOT LIKE '%updated_at%'
    ) LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I;', r.tgname, r.relname);
    END LOOP;
END $$;

-- 1. ASEGURAR COLUMNAS DE public.cash_closings
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS date TIMESTAMPTZ DEFAULT TIMEZONE('utc', NOW());
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS total_sales NUMERIC DEFAULT 0;
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS cash_in_drawer NUMERIC DEFAULT 0;
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS cash_difference NUMERIC DEFAULT 0;
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS sales_count INTEGER DEFAULT 0;
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS notes TEXT DEFAULT '';
ALTER TABLE IF EXISTS public.cash_closings ADD COLUMN IF NOT EXISTS client_mutation_id UUID UNIQUE;

-- 2. CORREGIR rpc_process_sale (CAST SEGURO DE payment_method)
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
    v_existing RECORD;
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
    v_method_udt TEXT;
    v_unit_udt TEXT;
BEGIN
    IF v_current_user_id IS NULL OR v_role IS NULL THEN
        RAISE EXCEPTION 'Sesión no autenticada o cuenta inactiva.' USING ERRCODE = '42501';
    END IF;

    v_can_override := p_override_credit_limit AND (v_role = 'admin');

    -- Idempotencia (usa registro separado para NO poner en NULL v_now ni v_total si no existe)
    IF p_client_mutation_id IS NOT NULL THEN
        SELECT id, ticket_number, total, tendered, change_returned, created_at
        INTO v_existing
        FROM public.sales
        WHERE client_mutation_id = p_client_mutation_id;

        IF FOUND THEN
            RETURN jsonb_build_object(
                'id', v_existing.id,
                'ticketNumber', v_existing.ticket_number,
                'total', v_existing.total,
                'tendered', v_existing.tendered,
                'change', v_existing.change_returned,
                'date', v_existing.created_at,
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

    v_method_udt := (
        SELECT c.udt_name FROM information_schema.columns c
        WHERE c.table_schema = 'public' AND c.table_name = 'sales' AND c.column_name = 'method'
        LIMIT 1
    );

    v_unit_udt := (
        SELECT c.udt_name FROM information_schema.columns c
        WHERE c.table_schema = 'public' AND c.table_name = 'sale_items' AND c.column_name = 'unit'
        LIMIT 1
    );

    -- Insertar cabecera compatible con enum payment_method o TEXT
    IF v_method_udt = 'payment_method' THEN
        EXECUTE '
            INSERT INTO public.sales (
                customer_id, method, subtotal, total, tendered, change_returned,
                status, ticket_number, client_mutation_id, created_at
            ) VALUES (
                $1, $2::public.payment_method, 0, 0, $3, $4,
                ''completed'', $5, $6, $7
            ) RETURNING id
        ' INTO v_sale_id
        USING p_customer_id, p_method, COALESCE(p_tendered, 0), COALESCE(p_change, 0), v_ticket_num, p_client_mutation_id, v_now;
    ELSE
        INSERT INTO public.sales (
            customer_id, method, subtotal, total, tendered, change_returned,
            status, ticket_number, client_mutation_id, created_at
        ) VALUES (
            p_customer_id, p_method, 0, 0, COALESCE(p_tendered, 0), COALESCE(p_change, 0),
            'completed', v_ticket_num, p_client_mutation_id, v_now
        ) RETURNING id INTO v_sale_id;
    END IF;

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

            IF v_unit_udt = 'measurement_unit' THEN
                EXECUTE '
                    INSERT INTO public.sale_items (
                        sale_id, product_id, product_name, unit, unit_price, unit_cost, quantity, total_price, created_at
                    ) VALUES (
                        $1, $2, $3, $4::public.measurement_unit, $5, $6, $7, $8, $9
                    )
                ' USING v_sale_id, v_item.productId, COALESCE(v_prod_name, v_item.name),
                        COALESCE(v_prod_unit::text, v_item.unit, 'kg'), v_effective_price, v_prod_cost, v_item.qty, v_line_total, v_now;
            ELSE
                INSERT INTO public.sale_items (
                    sale_id, product_id, product_name, unit, unit_price, unit_cost, quantity, total_price, created_at
                ) VALUES (
                    v_sale_id, v_item.productId, COALESCE(v_prod_name, v_item.name),
                    COALESCE(v_prod_unit, v_item.unit, 'kg'), v_effective_price, v_prod_cost, v_item.qty, v_line_total, v_now
                );
            END IF;
        ELSE
            IF v_item.price IS NULL OR v_item.price <= 0 THEN
                RAISE EXCEPTION 'Precio inválido para producto %.', v_item.name USING ERRCODE = '20004';
            END IF;
            v_line_total := ROUND(v_item.qty * v_item.price);
            v_total := v_total + v_line_total;

            IF v_unit_udt = 'measurement_unit' THEN
                EXECUTE '
                    INSERT INTO public.sale_items (
                        sale_id, product_name, unit, unit_price, unit_cost, quantity, total_price, created_at
                    ) VALUES (
                        $1, $2, $3::public.measurement_unit, $4, 0, $5, $6, $7
                    )
                ' USING v_sale_id, v_item.name, COALESCE(v_item.unit, 'kg'),
                        v_item.price, v_item.qty, v_line_total, v_now;
            ELSE
                INSERT INTO public.sale_items (
                    sale_id, product_name, unit, unit_price, unit_cost, quantity, total_price, created_at
                ) VALUES (
                    v_sale_id, v_item.name, COALESCE(v_item.unit, 'kg'),
                    v_item.price, 0, v_item.qty, v_line_total, v_now
                );
            END IF;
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

-- 3. CORREGIR rpc_add_inventory_movement (CAST SEGURO DE movement_type)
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
    v_prev_stock NUMERIC;
    v_delta NUMERIC;
    v_new_stock NUMERIC;
    v_mov_id UUID;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
    v_type_udt TEXT;
BEGIN
    IF v_current_user_id IS NULL OR v_role NOT IN ('admin', 'stock') THEN
        RAISE EXCEPTION 'Solo Administrador o Encargado de Stock puede registrar movimientos.' USING ERRCODE = '42501';
    END IF;

    IF p_qty IS NULL OR p_qty < 0 THEN
        RAISE EXCEPTION 'La cantidad no puede ser negativa.' USING ERRCODE = '20020';
    END IF;

    SELECT stock INTO v_prev_stock
    FROM public.products
    WHERE id = p_product_id
    FOR UPDATE;

    IF NOT FOUND THEN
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
        RAISE EXCEPTION 'Tipo de movimiento inválido: %', p_type USING ERRCODE = '20022';
    END IF;

    v_new_stock := ROUND((v_prev_stock + v_delta)::numeric, 3);

    UPDATE public.products
    SET stock = v_new_stock,
        updated_at = v_now
    WHERE id = p_product_id;

    v_type_udt := (
        SELECT c.udt_name FROM information_schema.columns c
        WHERE c.table_schema = 'public' AND c.table_name = 'inventory_movements' AND c.column_name = 'type'
        LIMIT 1
    );

    IF v_type_udt = 'movement_type' THEN
        EXECUTE '
            INSERT INTO public.inventory_movements (
                product_id, type, delta, previous_stock, resulting_stock,
                total_cost, note, client_mutation_id, created_at
            ) VALUES (
                $1, $2::public.movement_type, $3, $4, $5,
                $6, $7, $8, $9
            ) RETURNING id
        ' INTO v_mov_id
        USING p_product_id, p_type, v_delta, v_prev_stock, v_new_stock, COALESCE(p_cost, 0), p_note, p_client_mutation_id, v_now;
    ELSE
        INSERT INTO public.inventory_movements (
            product_id, type, delta, previous_stock, resulting_stock,
            total_cost, note, client_mutation_id, created_at
        ) VALUES (
            p_product_id, p_type, v_delta, v_prev_stock, v_new_stock,
            COALESCE(p_cost, 0), p_note, p_client_mutation_id, v_now
        ) RETURNING id INTO v_mov_id;
    END IF;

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

-- 4. CORREGIR rpc_add_payment (CAST SEGURO DE payment_method)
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
    v_prev_balance NUMERIC;
    v_new_balance NUMERIC;
    v_payment_id UUID;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
    v_method_udt TEXT;
BEGIN
    IF v_current_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
        RAISE EXCEPTION 'Solo Administrador o Cajero puede registrar cobros.' USING ERRCODE = '42501';
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'El importe de pago debe ser mayor a 0.' USING ERRCODE = '20030';
    END IF;

    SELECT balance INTO v_prev_balance
    FROM public.customers
    WHERE id = p_customer_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cliente no encontrado.' USING ERRCODE = '20031';
    END IF;

    v_prev_balance := COALESCE(v_prev_balance, 0);
    v_new_balance := GREATEST(0, ROUND((v_prev_balance - p_amount)::numeric, 2));

    UPDATE public.customers
    SET balance = v_new_balance,
        updated_at = v_now
    WHERE id = p_customer_id;

    v_method_udt := (
        SELECT c.udt_name FROM information_schema.columns c
        WHERE c.table_schema = 'public' AND c.table_name = 'customer_payments' AND c.column_name = 'method'
        LIMIT 1
    );

    IF v_method_udt = 'payment_method' THEN
        EXECUTE '
            INSERT INTO public.customer_payments (customer_id, amount, method, client_mutation_id, created_at)
            VALUES ($1, $2, $3::public.payment_method, $4, $5)
            RETURNING id
        ' INTO v_payment_id
        USING p_customer_id, p_amount, COALESCE(p_method, 'Efectivo'), p_client_mutation_id, v_now;
    ELSE
        INSERT INTO public.customer_payments (customer_id, amount, method, client_mutation_id, created_at)
        VALUES (p_customer_id, p_amount, COALESCE(p_method, 'Efectivo'), p_client_mutation_id, v_now)
        RETURNING id INTO v_payment_id;
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_current_user_id,
        'CUSTOMER_PAYMENT',
        'customer_payments',
        v_payment_id,
        jsonb_build_object(
            'customerId', p_customer_id,
            'amount', p_amount,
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

REVOKE ALL ON FUNCTION public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.rpc_add_inventory_movement(UUID, TEXT, NUMERIC, NUMERIC, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_add_inventory_movement(UUID, TEXT, NUMERIC, NUMERIC, TEXT, UUID) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.rpc_add_payment(UUID, NUMERIC, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_add_payment(UUID, NUMERIC, TEXT, UUID) TO authenticated, service_role;

-- 5. CORREGIR rpc_add_cash_movement (evitar que SELECT INTO nule v_now)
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
    v_existing RECORD;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
        RAISE EXCEPTION 'Solo Administrador o Cajero puede registrar movimientos de caja.' USING ERRCODE = '42501';
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'El importe debe ser mayor a 0.' USING ERRCODE = '20040';
    END IF;

    IF p_type NOT IN ('egreso', 'ingreso') THEN
        RAISE EXCEPTION 'Tipo de movimiento inválido: %', p_type USING ERRCODE = '20041';
    END IF;

    IF p_client_mutation_id IS NOT NULL THEN
        SELECT id, created_at INTO v_existing
        FROM public.cash_movements
        WHERE client_mutation_id = p_client_mutation_id;

        IF FOUND THEN
            RETURN jsonb_build_object(
                'id', v_existing.id,
                'type', p_type,
                'category', p_category,
                'amount', p_amount,
                'note', p_note,
                'createdAt', v_existing.created_at,
                'isIdempotentReplay', true
            );
        END IF;
    END IF;

    INSERT INTO public.cash_movements (type, category, amount, note, user_id, client_mutation_id, created_at)
    VALUES (p_type, COALESCE(p_category, 'Varios'), p_amount, COALESCE(p_note, ''), v_current_user_id, p_client_mutation_id, v_now)
    RETURNING id INTO v_mov_id;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_current_user_id,
        CASE WHEN p_type = 'egreso' THEN 'CASH_EXPENSE' ELSE 'CASH_INFLOW' END,
        'cash_movements',
        v_mov_id,
        jsonb_build_object('type', p_type, 'category', p_category, 'amount', p_amount, 'note', p_note)
    );

    RETURN jsonb_build_object('id', v_mov_id, 'type', p_type, 'category', p_category, 'amount', p_amount, 'note', p_note, 'createdAt', v_now);
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_add_cash_movement(TEXT, TEXT, NUMERIC, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_add_cash_movement(TEXT, TEXT, NUMERIC, TEXT, UUID) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
