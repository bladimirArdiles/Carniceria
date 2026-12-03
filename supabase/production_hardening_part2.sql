-- 4.6 Lectura Segura de Bitácora de Auditoría (Solo Administrador + límite acotado)
CREATE OR REPLACE FUNCTION public.rpc_get_audit_logs(p_limit INT DEFAULT 60)
RETURNS TABLE (
    id UUID,
    user_id UUID,
    action TEXT,
    entity_name TEXT,
    entity_id UUID,
    details JSONB,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_role TEXT := public.get_my_role();
    v_safe_limit INT := LEAST(GREATEST(COALESCE(p_limit, 60), 1), 200);
BEGIN
    IF auth.uid() IS NULL OR v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador activo puede consultar la bitácora de auditoría.' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT a.id, a.user_id, a.action, a.entity_name, a.entity_id, a.details, a.created_at
    FROM public.audit_logs a
    ORDER BY a.created_at DESC
    LIMIT v_safe_limit;
END;
$$;

-- 4.7 Actualización Masiva de Precios (Solo Administrador)
CREATE OR REPLACE FUNCTION public.rpc_bulk_update_prices(
    p_category_name TEXT DEFAULT 'Todas',
    p_type TEXT DEFAULT 'percentage',
    p_value NUMERIC DEFAULT 0,
    p_round_to INTEGER DEFAULT 10,
    p_target_field TEXT DEFAULT 'price'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_updated_count INTEGER := 0;
    v_prod RECORD;
    v_new_price NUMERIC;
    v_new_cost NUMERIC;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
    v_round_factor NUMERIC;
    v_audit_details JSONB;
    v_changes JSONB := '[]'::jsonb;
BEGIN
    IF v_current_user_id IS NULL OR v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador activo puede actualizar precios masivamente.' USING ERRCODE = '42501';
    END IF;

    IF p_value IS NULL OR p_value = 0 THEN
        RAISE EXCEPTION 'El valor de ajuste no puede ser cero.' USING ERRCODE = '20060';
    END IF;

    IF p_type NOT IN ('percentage', 'fixed') THEN
        RAISE EXCEPTION 'Tipo de ajuste inválido.' USING ERRCODE = '20061';
    END IF;

    IF p_target_field NOT IN ('price', 'cost', 'both') THEN
        RAISE EXCEPTION 'Campo objetivo inválido.' USING ERRCODE = '20062';
    END IF;

    v_round_factor := CASE
        WHEN p_round_to > 1 THEN p_round_to::numeric
        ELSE 1.0
    END;

    FOR v_prod IN (
        SELECT p.id, p.name, p.price, p.cost, COALESCE(c.name, 'Vaca') AS cat_name
        FROM public.products p
        LEFT JOIN public.categories c ON p.category_id = c.id
        WHERE p.is_active = true
          AND (p_category_name IS NULL OR p_category_name = 'Todas' OR LOWER(COALESCE(c.name, 'Vaca')) = LOWER(p_category_name))
        FOR UPDATE OF p
    ) LOOP
        v_new_price := v_prod.price;
        v_new_cost := v_prod.cost;

        IF p_target_field IN ('price', 'both') THEN
            IF p_type = 'percentage' THEN
                v_new_price := v_prod.price * (1.0 + (p_value / 100.0));
            ELSE
                v_new_price := v_prod.price + p_value;
            END IF;
            v_new_price := GREATEST(1, ROUND(v_new_price / v_round_factor) * v_round_factor);
        END IF;

        IF p_target_field IN ('cost', 'both') THEN
            IF p_type = 'percentage' THEN
                v_new_cost := v_prod.cost * (1.0 + (p_value / 100.0));
            ELSE
                v_new_cost := v_prod.cost + p_value;
            END IF;
            v_new_cost := GREATEST(0, ROUND(v_new_cost / v_round_factor) * v_round_factor);
        END IF;

        UPDATE public.products
        SET price = v_new_price,
            cost = v_new_cost,
            updated_at = v_now
        WHERE id = v_prod.id;

        v_updated_count := v_updated_count + 1;

        IF v_updated_count <= 50 THEN
            v_changes := v_changes || jsonb_build_object(
                'id', v_prod.id,
                'name', v_prod.name,
                'oldPrice', v_prod.price,
                'newPrice', v_new_price,
                'oldCost', v_prod.cost,
                'newCost', v_new_cost
            );
        END IF;
    END LOOP;

    v_audit_details := jsonb_build_object(
        'category', p_category_name,
        'type', p_type,
        'value', p_value,
        'roundTo', p_round_to,
        'targetField', p_target_field,
        'updatedCount', v_updated_count,
        'sampleChanges', v_changes
    );

    INSERT INTO public.audit_logs (user_id, action, entity_name, details, created_at)
    VALUES (v_current_user_id, 'BULK_PRICE_UPDATE', 'products', v_audit_details, v_now);

    RETURN jsonb_build_object(
        'success', true,
        'updatedCount', v_updated_count,
        'category', p_category_name,
        'type', p_type,
        'value', p_value,
        'roundTo', p_round_to
    );
END;
$$;

-- 4.8 Módulo de Proveedores (Solo Administrador)
CREATE OR REPLACE FUNCTION public.rpc_save_supplier(
    p_name TEXT,
    p_cuit_dni TEXT DEFAULT '',
    p_phone TEXT DEFAULT '',
    p_category TEXT DEFAULT 'Frigorífico',
    p_notes TEXT DEFAULT '',
    p_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_id UUID := p_id;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador activo puede gestionar proveedores.' USING ERRCODE = '42501';
    END IF;

    IF p_name IS NULL OR TRIM(p_name) = '' OR char_length(TRIM(p_name)) > 120 THEN
        RAISE EXCEPTION 'El nombre del proveedor es obligatorio (máx. 120 caracteres).' USING ERRCODE = '20070';
    END IF;

    IF v_id IS NOT NULL THEN
        UPDATE public.suppliers
        SET name = TRIM(p_name),
            cuit_dni = left(TRIM(COALESCE(p_cuit_dni, '')), 30),
            phone = left(TRIM(COALESCE(p_phone, '')), 40),
            category = left(COALESCE(NULLIF(TRIM(p_category), ''), 'Frigorífico'), 60),
            notes = left(TRIM(COALESCE(p_notes, '')), 300),
            updated_at = v_now
        WHERE id = v_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Proveedor no encontrado.' USING ERRCODE = '20073';
        END IF;
    ELSE
        INSERT INTO public.suppliers (
            name, cuit_dni, phone, category, notes, created_at, updated_at
        ) VALUES (
            TRIM(p_name),
            left(TRIM(COALESCE(p_cuit_dni, '')), 30),
            left(TRIM(COALESCE(p_phone, '')), 40),
            left(COALESCE(NULLIF(TRIM(p_category), ''), 'Frigorífico'), 60),
            left(TRIM(COALESCE(p_notes, '')), 300),
            v_now,
            v_now
        ) RETURNING id INTO v_id;
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
    VALUES (
        v_current_user_id,
        'SAVE_SUPPLIER',
        'suppliers',
        v_id,
        jsonb_build_object('name', TRIM(p_name), 'category', left(COALESCE(p_category, 'Frigorífico'), 60)),
        v_now
    );

    RETURN jsonb_build_object('id', v_id, 'name', TRIM(p_name), 'success', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_add_supplier_purchase(
    p_supplier_id UUID,
    p_invoice_number TEXT DEFAULT '',
    p_total NUMERIC DEFAULT 0,
    p_paid_amount NUMERIC DEFAULT 0,
    p_method TEXT DEFAULT 'Efectivo',
    p_notes TEXT DEFAULT '',
    p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_purchase_id UUID;
    v_supplier_id UUID;
    v_supplier_name TEXT;
    v_unpaid NUMERIC;
    v_status TEXT;
    v_row RECORD;
    v_found BOOLEAN := FALSE;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador activo puede registrar compras a proveedores.' USING ERRCODE = '42501';
    END IF;

    IF p_client_mutation_id IS NOT NULL THEN
        FOR v_row IN
            SELECT id, created_at
            FROM public.supplier_purchases
            WHERE client_mutation_id = p_client_mutation_id
            LIMIT 1
        LOOP
            RETURN jsonb_build_object(
                'id', v_row.id,
                'total', p_total,
                'paidAmount', p_paid_amount,
                'createdAt', v_row.created_at,
                'isIdempotentReplay', true
            );
        END LOOP;
    END IF;

    IF p_total IS NULL OR p_total <= 0 THEN
        RAISE EXCEPTION 'El total de la compra debe ser mayor a 0.' USING ERRCODE = '20071';
    END IF;

    IF p_paid_amount IS NULL OR p_paid_amount < 0 THEN
        p_paid_amount := 0;
    END IF;

    IF p_paid_amount > p_total THEN
        RAISE EXCEPTION 'El pago inicial no puede superar el total de la compra.' USING ERRCODE = '20072';
    END IF;

    IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Cheque', 'Débito', 'Crédito') THEN
        RAISE EXCEPTION 'Medio de pago inválido.' USING ERRCODE = '20076';
    END IF;

    FOR v_row IN
        SELECT id, name
        FROM public.suppliers
        WHERE id = p_supplier_id
        FOR UPDATE
    LOOP
        v_found := TRUE;
        v_supplier_id := v_row.id;
        v_supplier_name := v_row.name;
    END LOOP;

    IF NOT v_found THEN
        RAISE EXCEPTION 'Proveedor no encontrado.' USING ERRCODE = '20073';
    END IF;

    v_unpaid := p_total - p_paid_amount;
    v_status := CASE
        WHEN p_paid_amount = p_total THEN 'paid'
        WHEN p_paid_amount > 0 THEN 'partial'
        ELSE 'pending'
    END;

    INSERT INTO public.supplier_purchases (
        supplier_id, invoice_number, date, total, paid_amount, status, notes, client_mutation_id, created_at
    ) VALUES (
        p_supplier_id, left(TRIM(COALESCE(p_invoice_number, '')), 60), v_now,
        p_total, p_paid_amount, v_status, left(TRIM(COALESCE(p_notes, '')), 300), p_client_mutation_id, v_now
    ) RETURNING id INTO v_purchase_id;

    IF v_unpaid > 0 THEN
        UPDATE public.suppliers
        SET balance = ROUND((balance + v_unpaid)::numeric, 2),
            updated_at = v_now
        WHERE id = p_supplier_id;
    END IF;

    IF p_paid_amount > 0 THEN
        INSERT INTO public.supplier_payments (
            supplier_id, purchase_id, amount, method, date, notes, created_at
        ) VALUES (
            p_supplier_id, v_purchase_id, p_paid_amount, p_method, v_now,
            'Pago inicial factura ' || COALESCE(NULLIF(TRIM(p_invoice_number), ''), 'S/N'),
            v_now
        );

        IF p_method = 'Efectivo' THEN
            INSERT INTO public.cash_movements (
                type, category, amount, note, user_id, created_at
            ) VALUES (
                'egreso', 'Proveedores', p_paid_amount,
                'Pago inicial a ' || v_supplier_name || ' (Fact: ' || COALESCE(NULLIF(TRIM(p_invoice_number), ''), 'S/N') || ')',
                v_current_user_id, v_now
            );
        END IF;
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
    VALUES (
        v_current_user_id,
        'ADD_SUPPLIER_PURCHASE',
        'supplier_purchases',
        v_purchase_id,
        jsonb_build_object(
            'supplierName', v_supplier_name,
            'total', p_total,
            'paidAmount', p_paid_amount,
            'unpaidDebt', v_unpaid,
            'invoice', left(COALESCE(p_invoice_number, ''), 60)
        ),
        v_now
    );

    RETURN jsonb_build_object(
        'id', v_purchase_id,
        'total', p_total,
        'paidAmount', p_paid_amount,
        'unpaid', v_unpaid,
        'status', v_status,
        'createdAt', v_now
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_add_supplier_payment(
    p_supplier_id UUID,
    p_purchase_id UUID DEFAULT NULL,
    p_amount NUMERIC DEFAULT 0,
    p_method TEXT DEFAULT 'Efectivo',
    p_notes TEXT DEFAULT '',
    p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_payment_id UUID;
    v_supplier_name TEXT;
    v_supplier_balance NUMERIC;
    v_row RECORD;
    v_found BOOLEAN := FALSE;
    v_now TIMESTAMPTZ := TIMEZONE('utc', NOW());
    v_current_user_id UUID := auth.uid();
    v_role TEXT := public.get_my_role();
BEGIN
    IF v_current_user_id IS NULL OR v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador activo puede registrar pagos a proveedores.' USING ERRCODE = '42501';
    END IF;

    IF p_client_mutation_id IS NOT NULL THEN
        FOR v_row IN
            SELECT id, created_at
            FROM public.supplier_payments
            WHERE client_mutation_id = p_client_mutation_id
            LIMIT 1
        LOOP
            RETURN jsonb_build_object(
                'id', v_row.id,
                'amount', p_amount,
                'createdAt', v_row.created_at,
                'isIdempotentReplay', true
            );
        END LOOP;
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'El monto del pago debe ser mayor a 0.' USING ERRCODE = '20074';
    END IF;

    IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Cheque', 'Débito', 'Crédito') THEN
        RAISE EXCEPTION 'Medio de pago inválido.' USING ERRCODE = '20076';
    END IF;

    FOR v_row IN
        SELECT name, COALESCE(balance, 0) AS balance
        FROM public.suppliers
        WHERE id = p_supplier_id
        FOR UPDATE
    LOOP
        v_found := TRUE;
        v_supplier_name := v_row.name;
        v_supplier_balance := v_row.balance;
    END LOOP;

    IF NOT v_found THEN
        RAISE EXCEPTION 'Proveedor no encontrado.' USING ERRCODE = '20075';
    END IF;

    -- Validar pertenencia de la factura al proveedor (previene IDOR lógico entre proveedores)
    IF p_purchase_id IS NOT NULL THEN
        PERFORM 1
        FROM public.supplier_purchases
        WHERE id = p_purchase_id
          AND supplier_id = p_supplier_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'La factura especificada no pertenece al proveedor indicado.' USING ERRCODE = '20077';
        END IF;
    END IF;

    INSERT INTO public.supplier_payments (
        supplier_id, purchase_id, amount, method, date, notes, client_mutation_id, created_at
    ) VALUES (
        p_supplier_id, p_purchase_id, p_amount, p_method, v_now,
        left(TRIM(COALESCE(p_notes, '')), 300), p_client_mutation_id, v_now
    ) RETURNING id INTO v_payment_id;

    UPDATE public.suppliers
    SET balance = ROUND(GREATEST(balance - p_amount, 0)::numeric, 2),
        updated_at = v_now
    WHERE id = p_supplier_id;

    IF p_purchase_id IS NOT NULL THEN
        UPDATE public.supplier_purchases
        SET paid_amount = ROUND((paid_amount + p_amount)::numeric, 2),
            status = CASE
                WHEN (paid_amount + p_amount) >= total THEN 'paid'
                ELSE 'partial'
            END
        WHERE id = p_purchase_id
          AND supplier_id = p_supplier_id;
    END IF;

    IF p_method = 'Efectivo' THEN
        INSERT INTO public.cash_movements (
            type, category, amount, note, user_id, created_at
        ) VALUES (
            'egreso', 'Proveedores', p_amount,
            'Pago deuda a ' || v_supplier_name || ' (' || left(COALESCE(p_notes, ''), 180) || ')',
            v_current_user_id, v_now
        );
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
    VALUES (
        v_current_user_id,
        'ADD_SUPPLIER_PAYMENT',
        'supplier_payments',
        v_payment_id,
        jsonb_build_object(
            'supplierName', v_supplier_name,
            'amount', p_amount,
            'method', p_method,
            'previousBalance', v_supplier_balance,
            'newBalance', GREATEST(v_supplier_balance - p_amount, 0)
        ),
        v_now
    );

    RETURN jsonb_build_object(
        'id', v_payment_id,
        'supplierId', p_supplier_id,
        'amount', p_amount,
        'createdAt', v_now
    );
END;
$$;

-- 5. FIJAR search_path Y REVOCAR PERMISOS DE PUBLIC Y ANON EN TODOS LOS RPCS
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
            'rpc_add_supplier_payment',
            'rpc_manage_employee_profile'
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
