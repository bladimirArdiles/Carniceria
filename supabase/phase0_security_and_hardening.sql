-- ============================================================================
-- FASE 0: HARDENING DE SEGURIDAD, RLS Y RPCs CONSOLIDADAS (SINGLE-TENANT)
-- ============================================================================
-- Script idempotente y compatible tanto con columnas TEXT como con enums
-- personalizados (public.payment_method, public.measurement_unit, public.movement_type).
-- Resuelve el conflicto entre production_hardening.sql y fix_sync_enums_and_closings.sql.
--
-- Qué corrige:
--   1. Cierra brecha crítica: `cajero` ya NO puede alterar balance/credit_limit/allow_credit en customers vía REST.
--   2. Cierra brecha crítica: `stock` ya NO puede hacer UPDATE/DELETE directo en products vía REST.
--   3. Cierra INSERT directo en `cash_closings` (solo vía `rpc_create_cash_closing` con auditoría e idempotencia).
--   4. Fija `SET search_path = public, pg_temp` en todas las funciones SECURITY DEFINER.
--   5. `rpc_process_sale`: bloquea ventas con stock <= 0 o stock < cantidad (regla de negocio),
--      precios 100% desde servidor, bloqueo FOR UPDATE ordenado (sin deadlocks), valida efectivo recibido.
--   6. `rpc_void_sale`: bloqueo ordenado, devuelve stock con registro en inventory_movements.
--   7. `rpc_add_payment`: idempotente devolviendo `newBalance` real (sin NaN), bloquea sobrepagos.
--   8. `rpc_add_inventory_movement` y `rpc_add_cash_movement`: idempotentes y compatibles con enums.
-- ============================================================================

-- 1. Columnas faltantes en cash_closings (idempotente)
ALTER TABLE public.cash_closings
  ADD COLUMN IF NOT EXISTS user_id UUID REFERENCES auth.users(id),
  ADD COLUMN IF NOT EXISTS client_mutation_id UUID;

CREATE UNIQUE INDEX IF NOT EXISTS idx_cash_closings_client_mutation_id
  ON public.cash_closings (client_mutation_id)
  WHERE client_mutation_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_cash_closings_date_desc
  ON public.cash_closings (date DESC);

-- 2. Helper de rol endurecido con pg_temp explícito
CREATE OR REPLACE FUNCTION public.get_my_role()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT role::TEXT
  FROM public.profiles
  WHERE id = auth.uid()
    AND is_active = true
  LIMIT 1;
$$;

-- 3. Trigger de protección financiera sobre public.customers
-- Impide que un `cajero` manipule balance, credit_limit o allow_credit por PostgREST directo
CREATE OR REPLACE FUNCTION public.trg_guard_customers_financial_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_bypass TEXT := current_setting('app.bypass_financial_guard', true);
  v_role TEXT := public.get_my_role();
BEGIN
  -- Permitir cambios internos desde RPCs confiables o administradores
  IF v_bypass = 'on' OR v_role = 'admin' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF COALESCE(NEW.balance, 0) <> 0 THEN
      RAISE EXCEPTION 'No tenés permisos para crear clientes con saldo inicial distinto de 0.'
        USING ERRCODE = '42501';
    END IF;
    IF COALESCE(NEW.credit_limit, 0) > 0 OR COALESCE(NEW.allow_credit, false) = true THEN
      RAISE EXCEPTION 'Solo un administrador puede habilitar crédito o asignar límite de fiado.'
        USING ERRCODE = '42501';
    END IF;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.balance IS DISTINCT FROM OLD.balance
       OR NEW.credit_limit IS DISTINCT FROM OLD.credit_limit
       OR NEW.allow_credit IS DISTINCT FROM OLD.allow_credit THEN
      RAISE EXCEPTION 'Solo un administrador o una operación de caja autorizada puede modificar saldo o crédito del cliente.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_customers_financial_fields ON public.customers;
CREATE TRIGGER trg_guard_customers_financial_fields
  BEFORE INSERT OR UPDATE ON public.customers
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_guard_customers_financial_fields();

-- 4. Endurecer políticas RLS en products y cash_closings
DROP POLICY IF EXISTS products_write_staff ON public.products;
DROP POLICY IF EXISTS products_admin_all ON public.products;
CREATE POLICY products_admin_all ON public.products
  FOR ALL
  TO authenticated
  USING (public.get_my_role() = 'admin')
  WITH CHECK (public.get_my_role() = 'admin');

DROP POLICY IF EXISTS cash_closings_insert_staff ON public.cash_closings;

-- ============================================================================
-- 5. RPC: rpc_process_sale (Venta atómica con stock estricto > 0 y sin deadlocks)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN);
DROP FUNCTION IF EXISTS public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID);

CREATE OR REPLACE FUNCTION public.rpc_process_sale(
  p_customer_id UUID,
  p_method TEXT,
  p_items JSONB,
  p_tendered NUMERIC DEFAULT 0,
  p_change NUMERIC DEFAULT 0,
  p_client_mutation_id UUID DEFAULT NULL,
  p_override_credit_limit BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_sale_id UUID;
  v_ticket_number BIGINT;
  v_now TIMESTAMPTZ := NOW();
  v_total NUMERIC := 0;
  v_tendered NUMERIC;
  v_change NUMERIC;
  v_item RECORD;
  v_prod RECORD;
  v_cust RECORD;
  v_qty NUMERIC;
  v_line_total NUMERIC;
  v_existing RECORD;
  v_method_udt TEXT;
  v_unit_udt TEXT;
  v_resolved_items JSONB := '[]'::JSONB;
  v_res_item JSONB;
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
    RAISE EXCEPTION 'No autorizado para registrar ventas en mostrador.' USING ERRCODE = '42501';
  END IF;

  IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Tarjeta', 'Fiado') THEN
    RAISE EXCEPTION 'Método de pago inválido: %', COALESCE(p_method, 'NULL') USING ERRCODE = '20001';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'El ticket no puede estar vacío.' USING ERRCODE = '20002';
  END IF;

  -- Idempotencia atómica
  IF p_client_mutation_id IS NOT NULL THEN
    SELECT id, ticket_number, created_at, total, tendered, change_returned
      INTO v_existing
    FROM public.sales
    WHERE client_mutation_id = p_client_mutation_id
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id,
        'ticketNumber', v_existing.ticket_number,
        'date', v_existing.created_at,
        'total', v_existing.total,
        'tendered', v_existing.tendered,
        'change', v_existing.change_returned,
        'isIdempotentReplay', true
      );
    END IF;
  END IF;

  -- Validar y bloquear productos en orden determinístico de productId para evitar deadlocks (40P01)
  FOR v_item IN
    SELECT
      (elem->>'productId')::UUID AS product_id,
      SUM(ROUND(COALESCE((elem->>'qty')::NUMERIC, 0), 3)) AS total_qty
    FROM jsonb_array_elements(p_items) AS elem
    WHERE elem->>'productId' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    GROUP BY (elem->>'productId')::UUID
    ORDER BY (elem->>'productId')::UUID ASC
  LOOP
    v_qty := v_item.total_qty;
    IF v_qty IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'La cantidad de cada corte debe ser mayor a 0.' USING ERRCODE = '20003';
    END IF;

    SELECT id, name, unit::TEXT AS unit_text, price, COALESCE(cost, 0) AS cost, COALESCE(stock, 0) AS stock, is_active
      INTO v_prod
    FROM public.products
    WHERE id = v_item.product_id
    FOR UPDATE;

    IF NOT FOUND OR v_prod.is_active IS NOT TRUE THEN
      RAISE EXCEPTION 'Producto inválido o inactivo en el catálogo.' USING ERRCODE = '20006';
    END IF;

    -- Regla estricta de negocio: NO se puede vender con stock <= 0 ni superar el stock disponible
    IF v_prod.stock <= 0 OR v_prod.stock < v_qty THEN
      RAISE EXCEPTION 'Stock insuficiente para "%": disponible % %, solicitado % %.',
        v_prod.name, v_prod.stock, v_prod.unit_text, v_qty, v_prod.unit_text
        USING ERRCODE = '20053';
    END IF;

    v_line_total := ROUND(v_qty * v_prod.price);
    v_total := v_total + v_line_total;

    v_resolved_items := v_resolved_items || jsonb_build_array(
      jsonb_build_object(
        'product_id', v_prod.id,
        'product_name', v_prod.name,
        'unit', v_prod.unit_text,
        'unit_price', v_prod.price,
        'unit_cost', v_prod.cost,
        'quantity', v_qty,
        'total_price', v_line_total
      )
    );
  END LOOP;

  IF jsonb_array_length(v_resolved_items) = 0 OR v_total <= 0 THEN
    RAISE EXCEPTION 'Todos los ítems deben pertenecer al catálogo activo.' USING ERRCODE = '20006';
  END IF;

  -- Validar pago en efectivo
  IF p_method = 'Efectivo' THEN
    v_tendered := COALESCE(p_tendered, v_total);
    IF v_tendered < v_total THEN
      RAISE EXCEPTION 'El efectivo recibido ($%) es menor al total ($%).', v_tendered, v_total
        USING ERRCODE = '20007';
    END IF;
    v_change := ROUND(v_tendered - v_total, 2);
  ELSE
    v_tendered := v_total;
    v_change := 0;
  END IF;

  -- Validar cliente y límite de crédito si es Fiado
  IF p_method = 'Fiado' THEN
    IF p_customer_id IS NULL THEN
      RAISE EXCEPTION 'Debe seleccionar un cliente para vender a Fiado.' USING ERRCODE = '20051';
    END IF;

    SELECT id, name, COALESCE(balance, 0) AS balance, COALESCE(credit_limit, 0) AS credit_limit,
           COALESCE(allow_credit, true) AS allow_credit, is_active
      INTO v_cust
    FROM public.customers
    WHERE id = p_customer_id
    FOR UPDATE;

    IF NOT FOUND OR v_cust.is_active IS NOT TRUE THEN
      RAISE EXCEPTION 'Cliente no encontrado o inactivo.' USING ERRCODE = '20052';
    END IF;

    IF v_cust.allow_credit IS NOT TRUE THEN
      RAISE EXCEPTION 'El cliente "%" no tiene habilitada la cuenta corriente (Fiado).', v_cust.name
        USING ERRCODE = '20051';
    END IF;

    IF v_cust.credit_limit > 0
       AND (v_cust.balance + v_total) > v_cust.credit_limit
       AND NOT (v_role = 'admin' AND COALESCE(p_override_credit_limit, false) = true) THEN
      RAISE EXCEPTION 'Límite de fiado superado ($%). Deuda actual: $%, Venta: $%.',
        v_cust.credit_limit, v_cust.balance, v_total
        USING ERRCODE = '20050';
    END IF;
  END IF;

  -- Reservar número de ticket solo después de pasar todas las validaciones
  v_ticket_number := nextval('public.ticket_number_seq');

  -- Detectar tipo real de columnas enum/text
  SELECT udt_name INTO v_method_udt
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'sales' AND column_name = 'method';

  SELECT udt_name INTO v_unit_udt
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'sale_items' AND column_name = 'unit';

  IF v_method_udt = 'payment_method' THEN
    EXECUTE
      'INSERT INTO public.sales (ticket_number, customer_id, method, subtotal, total, tendered, change_returned, status, client_mutation_id, created_at)
       VALUES ($1, $2, $3::public.payment_method, $4, $5, $6, $7, ''completed'', $8, $9)
       RETURNING id'
      INTO v_sale_id
      USING v_ticket_number, p_customer_id, p_method, v_total, v_total, v_tendered, v_change, p_client_mutation_id, v_now;
  ELSE
    INSERT INTO public.sales (ticket_number, customer_id, method, subtotal, total, tendered, change_returned, status, client_mutation_id, created_at)
    VALUES (v_ticket_number, p_customer_id, p_method, v_total, v_total, v_tendered, v_change, 'completed', p_client_mutation_id, v_now)
    RETURNING id INTO v_sale_id;
  END IF;

  -- Insertar sale_items y descontar stock
  FOR v_res_item IN SELECT * FROM jsonb_array_elements(v_resolved_items)
  LOOP
    IF v_unit_udt = 'measurement_unit' THEN
      EXECUTE
        'INSERT INTO public.sale_items (sale_id, product_id, product_name, unit, unit_price, unit_cost, quantity, total_price)
         VALUES ($1, $2, $3, $4::public.measurement_unit, $5, $6, $7, $8)'
        USING v_sale_id,
              (v_res_item->>'product_id')::UUID,
              v_res_item->>'product_name',
              v_res_item->>'unit',
              (v_res_item->>'unit_price')::NUMERIC,
              (v_res_item->>'unit_cost')::NUMERIC,
              (v_res_item->>'quantity')::NUMERIC,
              (v_res_item->>'total_price')::NUMERIC;
    ELSE
      INSERT INTO public.sale_items (sale_id, product_id, product_name, unit, unit_price, unit_cost, quantity, total_price)
      VALUES (
        v_sale_id,
        (v_res_item->>'product_id')::UUID,
        v_res_item->>'product_name',
        v_res_item->>'unit',
        (v_res_item->>'unit_price')::NUMERIC,
        (v_res_item->>'unit_cost')::NUMERIC,
        (v_res_item->>'quantity')::NUMERIC,
        (v_res_item->>'total_price')::NUMERIC
      );
    END IF;

    UPDATE public.products
    SET stock = ROUND(COALESCE(stock, 0) - (v_res_item->>'quantity')::NUMERIC, 3),
        updated_at = v_now
    WHERE id = (v_res_item->>'product_id')::UUID;
  END LOOP;

  -- Actualizar deuda de cliente si es Fiado
  IF p_method = 'Fiado' AND p_customer_id IS NOT NULL THEN
    PERFORM set_config('app.bypass_financial_guard', 'on', true);
    UPDATE public.customers
    SET balance = ROUND(COALESCE(balance, 0) + v_total, 2),
        updated_at = v_now
    WHERE id = p_customer_id;
  END IF;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'SALE_COMPLETED',
    'sales',
    v_sale_id,
    jsonb_build_object(
      'ticket_number', v_ticket_number,
      'method', p_method,
      'total', v_total,
      'customer_id', p_customer_id,
      'items_count', jsonb_array_length(v_resolved_items)
    ),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_sale_id,
    'ticketNumber', v_ticket_number,
    'date', v_now,
    'total', v_total,
    'tendered', v_tendered,
    'change', v_change,
    'isIdempotentReplay', false
  );
END;
$$;

-- ============================================================================
-- 6. RPC: rpc_void_sale (Anulación atómica, bloqueo ordenado y devolución de stock)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_void_sale(UUID, TEXT);

CREATE OR REPLACE FUNCTION public.rpc_void_sale(
  p_sale_id UUID,
  p_reason TEXT DEFAULT 'Anulación desde mostrador'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_sale RECORD;
  v_item RECORD;
  v_prod RECORD;
  v_now TIMESTAMPTZ := NOW();
  v_clean_reason TEXT := LEFT(COALESCE(NULLIF(TRIM(p_reason), ''), 'Anulación desde mostrador'), 300);
  v_mov_udt TEXT;
BEGIN
  IF v_user_id IS NULL OR v_role <> 'admin' THEN
    RAISE EXCEPTION 'Solo un administrador puede anular ventas.' USING ERRCODE = '42501';
  END IF;

  SELECT id, ticket_number, customer_id, method::TEXT AS method_text, total, status
    INTO v_sale
  FROM public.sales
  WHERE id = p_sale_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Venta no encontrada.' USING ERRCODE = '20010';
  END IF;

  IF v_sale.status = 'voided' THEN
    RETURN jsonb_build_object('success', true, 'alreadyVoided', true);
  END IF;

  UPDATE public.sales
  SET status = 'voided',
      voided_at = v_now
  WHERE id = p_sale_id;

  SELECT udt_name INTO v_mov_udt
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'inventory_movements' AND column_name = 'type';

  -- Restaurar stock en orden determinístico por product_id para evitar deadlocks
  FOR v_item IN
    SELECT product_id, SUM(quantity) AS qty
    FROM public.sale_items
    WHERE sale_id = p_sale_id AND product_id IS NOT NULL
    GROUP BY product_id
    ORDER BY product_id ASC
  LOOP
    SELECT id, COALESCE(stock, 0) AS stock
      INTO v_prod
    FROM public.products
    WHERE id = v_item.product_id
    FOR UPDATE;

    IF FOUND THEN
      UPDATE public.products
      SET stock = ROUND(v_prod.stock + v_item.qty, 3),
          updated_at = v_now
      WHERE id = v_item.product_id;

      IF v_mov_udt = 'movement_type' THEN
        EXECUTE
          'INSERT INTO public.inventory_movements (product_id, type, delta, previous_stock, resulting_stock, total_cost, note, created_at)
           VALUES ($1, ''ajuste''::public.movement_type, $2, $3, $4, 0, $5, $6)'
          USING v_item.product_id, v_item.qty, v_prod.stock, ROUND(v_prod.stock + v_item.qty, 3),
                'Devolución por anulación ticket #' || COALESCE(v_sale.ticket_number::TEXT, p_sale_id::TEXT), v_now;
      ELSE
        INSERT INTO public.inventory_movements (product_id, type, delta, previous_stock, resulting_stock, total_cost, note, created_at)
        VALUES (
          v_item.product_id,
          'ajuste',
          v_item.qty,
          v_prod.stock,
          ROUND(v_prod.stock + v_item.qty, 3),
          0,
          'Devolución por anulación ticket #' || COALESCE(v_sale.ticket_number::TEXT, p_sale_id::TEXT),
          v_now
        );
      END IF;
    END IF;
  END LOOP;

  -- Revertir saldo adeudado si fue Fiado
  IF v_sale.method_text = 'Fiado' AND v_sale.customer_id IS NOT NULL THEN
    PERFORM set_config('app.bypass_financial_guard', 'on', true);
    UPDATE public.customers
    SET balance = GREATEST(0, ROUND(COALESCE(balance, 0) - v_sale.total, 2)),
        updated_at = v_now
    WHERE id = v_sale.customer_id;
  END IF;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'SALE_VOIDED',
    'sales',
    p_sale_id,
    jsonb_build_object(
      'ticket_number', v_sale.ticket_number,
      'total', v_sale.total,
      'method', v_sale.method_text,
      'reason', v_clean_reason
    ),
    v_now
  );

  RETURN jsonb_build_object('success', true, 'alreadyVoided', false);
END;
$$;

-- ============================================================================
-- 7. RPC: rpc_add_payment (Cobro de fiado idempotente, sin NaN y sin sobrepago)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_add_payment(UUID, NUMERIC, TEXT, UUID);

CREATE OR REPLACE FUNCTION public.rpc_add_payment(
  p_customer_id UUID,
  p_amount NUMERIC,
  p_method TEXT DEFAULT 'Efectivo',
  p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_existing RECORD;
  v_cust RECORD;
  v_pay_id UUID;
  v_now TIMESTAMPTZ := NOW();
  v_clean_amount NUMERIC := ROUND(COALESCE(p_amount, 0), 2);
  v_new_balance NUMERIC;
  v_method_udt TEXT;
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
    RAISE EXCEPTION 'No autorizado para registrar cobros de clientes.' USING ERRCODE = '42501';
  END IF;

  IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Tarjeta') THEN
    RAISE EXCEPTION 'Método de pago inválido para cobro de deuda.' USING ERRCODE = '20001';
  END IF;

  IF v_clean_amount <= 0 THEN
    RAISE EXCEPTION 'El monto del pago debe ser mayor a 0.' USING ERRCODE = '20004';
  END IF;

  -- Idempotencia devolviendo SIEMPRE newBalance actual (evita NaN en frontend)
  IF p_client_mutation_id IS NOT NULL THEN
    SELECT id, customer_id, amount, method::TEXT AS method_text, created_at
      INTO v_existing
    FROM public.customer_payments
    WHERE client_mutation_id = p_client_mutation_id
    LIMIT 1;

    IF FOUND THEN
      SELECT COALESCE(balance, 0) INTO v_new_balance
      FROM public.customers WHERE id = v_existing.customer_id;

      RETURN jsonb_build_object(
        'id', v_existing.id,
        'date', v_existing.created_at,
        'amount', v_existing.amount,
        'method', v_existing.method_text,
        'newBalance', COALESCE(v_new_balance, 0),
        'isIdempotentReplay', true
      );
    END IF;
  END IF;

  SELECT id, name, COALESCE(balance, 0) AS balance, is_active
    INTO v_cust
  FROM public.customers
  WHERE id = p_customer_id
  FOR UPDATE;

  IF NOT FOUND OR v_cust.is_active IS NOT TRUE THEN
    RAISE EXCEPTION 'Cliente no encontrado o inactivo.' USING ERRCODE = '20052';
  END IF;

  IF v_cust.balance <= 0 THEN
    RAISE EXCEPTION 'El cliente "%" no registra deuda pendiente.', v_cust.name USING ERRCODE = '20054';
  END IF;

  IF v_clean_amount > v_cust.balance THEN
    RAISE EXCEPTION 'El pago ($%) supera la deuda actual del cliente ($%).', v_clean_amount, v_cust.balance
      USING ERRCODE = '20054';
  END IF;

  SELECT udt_name INTO v_method_udt
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'customer_payments' AND column_name = 'method';

  IF v_method_udt = 'payment_method' THEN
    EXECUTE
      'INSERT INTO public.customer_payments (customer_id, amount, method, client_mutation_id, created_at)
       VALUES ($1, $2, $3::public.payment_method, $4, $5)
       RETURNING id'
      INTO v_pay_id
      USING p_customer_id, v_clean_amount, p_method, p_client_mutation_id, v_now;
  ELSE
    INSERT INTO public.customer_payments (customer_id, amount, method, client_mutation_id, created_at)
    VALUES (p_customer_id, v_clean_amount, p_method, p_client_mutation_id, v_now)
    RETURNING id INTO v_pay_id;
  END IF;

  v_new_balance := ROUND(v_cust.balance - v_clean_amount, 2);

  PERFORM set_config('app.bypass_financial_guard', 'on', true);
  UPDATE public.customers
  SET balance = v_new_balance,
      updated_at = v_now
  WHERE id = p_customer_id;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'CUSTOMER_PAYMENT',
    'customer_payments',
    v_pay_id,
    jsonb_build_object(
      'customer_id', p_customer_id,
      'amount', v_clean_amount,
      'method', p_method,
      'previous_balance', v_cust.balance,
      'new_balance', v_new_balance
    ),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_pay_id,
    'date', v_now,
    'amount', v_clean_amount,
    'method', p_method,
    'newBalance', v_new_balance,
    'isIdempotentReplay', false
  );
END;
$$;

-- ============================================================================
-- 8. RPC: rpc_add_inventory_movement (Idempotente + compatible con enums)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_add_inventory_movement(UUID, TEXT, NUMERIC, NUMERIC, TEXT, UUID);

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
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_existing RECORD;
  v_prod RECORD;
  v_delta NUMERIC;
  v_new_stock NUMERIC;
  v_mov_id UUID;
  v_now TIMESTAMPTZ := NOW();
  v_clean_cost NUMERIC := ROUND(COALESCE(p_cost, 0), 2);
  v_clean_note TEXT := LEFT(COALESCE(TRIM(p_note), ''), 500);
  v_mov_udt TEXT;
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'stock') THEN
    RAISE EXCEPTION 'No autorizado para registrar movimientos de stock.' USING ERRCODE = '42501';
  END IF;

  IF p_type IS NULL OR p_type NOT IN ('compra', 'merma', 'ajuste') THEN
    RAISE EXCEPTION 'Tipo de movimiento inválido.' USING ERRCODE = '20001';
  END IF;

  IF p_qty IS NULL OR (p_type = 'ajuste' AND p_qty < 0) OR (p_type <> 'ajuste' AND p_qty <= 0) THEN
    RAISE EXCEPTION 'Cantidad inválida para el movimiento de inventario.' USING ERRCODE = '20003';
  END IF;

  IF v_clean_cost < 0 THEN
    RAISE EXCEPTION 'El costo no puede ser negativo.' USING ERRCODE = '20004';
  END IF;

  IF p_client_mutation_id IS NOT NULL THEN
    SELECT id, delta, resulting_stock, created_at
      INTO v_existing
    FROM public.inventory_movements
    WHERE client_mutation_id = p_client_mutation_id
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id,
        'delta', v_existing.delta,
        'resultingStock', v_existing.resulting_stock,
        'createdAt', v_existing.created_at,
        'isIdempotentReplay', true
      );
    END IF;
  END IF;

  SELECT id, name, COALESCE(stock, 0) AS stock, is_active
    INTO v_prod
  FROM public.products
  WHERE id = p_product_id
  FOR UPDATE;

  IF NOT FOUND OR v_prod.is_active IS NOT TRUE THEN
    RAISE EXCEPTION 'Producto no encontrado o inactivo.' USING ERRCODE = '20006';
  END IF;

  IF p_type = 'compra' THEN
    v_delta := ROUND(p_qty, 3);
    v_new_stock := ROUND(v_prod.stock + v_delta, 3);
  ELSIF p_type = 'merma' THEN
    v_delta := -ROUND(p_qty, 3);
    v_new_stock := GREATEST(0, ROUND(v_prod.stock + v_delta, 3));
  ELSE
    v_new_stock := ROUND(p_qty, 3);
    v_delta := ROUND(v_new_stock - v_prod.stock, 3);
  END IF;

  UPDATE public.products
  SET stock = v_new_stock,
      updated_at = v_now
  WHERE id = p_product_id;

  SELECT udt_name INTO v_mov_udt
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'inventory_movements' AND column_name = 'type';

  IF v_mov_udt = 'movement_type' THEN
    EXECUTE
      'INSERT INTO public.inventory_movements (product_id, type, delta, previous_stock, resulting_stock, total_cost, note, client_mutation_id, created_at)
       VALUES ($1, $2::public.movement_type, $3, $4, $5, $6, $7, $8, $9)
       RETURNING id'
      INTO v_mov_id
      USING p_product_id, p_type, v_delta, v_prod.stock, v_new_stock, v_clean_cost, v_clean_note, p_client_mutation_id, v_now;
  ELSE
    INSERT INTO public.inventory_movements (product_id, type, delta, previous_stock, resulting_stock, total_cost, note, client_mutation_id, created_at)
    VALUES (p_product_id, p_type, v_delta, v_prod.stock, v_new_stock, v_clean_cost, v_clean_note, p_client_mutation_id, v_now)
    RETURNING id INTO v_mov_id;
  END IF;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'INVENTORY_MOVEMENT',
    'inventory_movements',
    v_mov_id,
    jsonb_build_object(
      'product_id', p_product_id,
      'type', p_type,
      'delta', v_delta,
      'previous_stock', v_prod.stock,
      'resulting_stock', v_new_stock,
      'cost', v_clean_cost
    ),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_mov_id,
    'delta', v_delta,
    'resultingStock', v_new_stock,
    'createdAt', v_now,
    'isIdempotentReplay', false
  );
END;
$$;

-- ============================================================================
-- 9. RPC: rpc_add_cash_movement (Idempotente con valores persistidos)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_add_cash_movement(TEXT, TEXT, NUMERIC, TEXT, UUID);

CREATE OR REPLACE FUNCTION public.rpc_add_cash_movement(
  p_type TEXT,
  p_category TEXT DEFAULT 'Varios',
  p_amount NUMERIC DEFAULT 0,
  p_note TEXT DEFAULT '',
  p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_existing RECORD;
  v_mov_id UUID;
  v_now TIMESTAMPTZ := NOW();
  v_clean_amount NUMERIC := ROUND(COALESCE(p_amount, 0), 2);
  v_clean_cat TEXT := LEFT(COALESCE(NULLIF(TRIM(p_category), ''), 'Varios'), 60);
  v_clean_note TEXT := LEFT(COALESCE(TRIM(p_note), ''), 500);
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
    RAISE EXCEPTION 'No autorizado para registrar movimientos de caja.' USING ERRCODE = '42501';
  END IF;

  IF p_type IS NULL OR p_type NOT IN ('ingreso', 'egreso') THEN
    RAISE EXCEPTION 'Tipo de movimiento de caja inválido.' USING ERRCODE = '20001';
  END IF;

  IF v_clean_amount <= 0 THEN
    RAISE EXCEPTION 'El monto debe ser mayor a 0.' USING ERRCODE = '20004';
  END IF;

  IF p_client_mutation_id IS NOT NULL THEN
    SELECT id, type, category, amount, note, created_at
      INTO v_existing
    FROM public.cash_movements
    WHERE client_mutation_id = p_client_mutation_id
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id,
        'type', v_existing.type,
        'category', v_existing.category,
        'amount', v_existing.amount,
        'note', v_existing.note,
        'createdAt', v_existing.created_at,
        'isIdempotentReplay', true
      );
    END IF;
  END IF;

  INSERT INTO public.cash_movements (user_id, type, category, amount, note, client_mutation_id, created_at)
  VALUES (v_user_id, p_type, v_clean_cat, v_clean_amount, v_clean_note, p_client_mutation_id, v_now)
  RETURNING id INTO v_mov_id;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'CASH_MOVEMENT',
    'cash_movements',
    v_mov_id,
    jsonb_build_object('type', p_type, 'category', v_clean_cat, 'amount', v_clean_amount, 'note', v_clean_note),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_mov_id,
    'type', p_type,
    'category', v_clean_cat,
    'amount', v_clean_amount,
    'note', v_clean_note,
    'createdAt', v_now,
    'isIdempotentReplay', false
  );
END;
$$;

-- ============================================================================
-- 10. RPC: rpc_create_cash_closing (Cierre Z auditable e idempotente)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_create_cash_closing(TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, INTEGER, TEXT, UUID);

CREATE OR REPLACE FUNCTION public.rpc_create_cash_closing(
  p_date TIMESTAMPTZ DEFAULT NOW(),
  p_total_sales NUMERIC DEFAULT 0,
  p_cash_in_drawer NUMERIC DEFAULT 0,
  p_cash_difference NUMERIC DEFAULT 0,
  p_sales_count INTEGER DEFAULT 0,
  p_notes TEXT DEFAULT '',
  p_client_mutation_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_existing RECORD;
  v_id UUID;
  v_now TIMESTAMPTZ := NOW();
  v_clean_notes TEXT := LEFT(COALESCE(TRIM(p_notes), ''), 1000);
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
    RAISE EXCEPTION 'No autorizado para registrar cierres de caja.' USING ERRCODE = '42501';
  END IF;

  IF COALESCE(p_total_sales, 0) < 0 OR COALESCE(p_cash_in_drawer, 0) < 0 OR COALESCE(p_sales_count, 0) < 0 THEN
    RAISE EXCEPTION 'Los valores de cierre de caja no pueden ser negativos.' USING ERRCODE = '20004';
  END IF;

  IF p_client_mutation_id IS NOT NULL THEN
    SELECT id, date, total_sales, cash_in_drawer, cash_difference, sales_count, notes
      INTO v_existing
    FROM public.cash_closings
    WHERE client_mutation_id = p_client_mutation_id
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id,
        'date', v_existing.date,
        'total_sales', v_existing.total_sales,
        'cash_in_drawer', v_existing.cash_in_drawer,
        'cash_difference', v_existing.cash_difference,
        'sales_count', v_existing.sales_count,
        'notes', v_existing.notes,
        'isIdempotentReplay', true
      );
    END IF;
  END IF;

  INSERT INTO public.cash_closings (
    user_id, date, total_sales, cash_in_drawer, cash_difference, sales_count, notes, client_mutation_id
  )
  VALUES (
    v_user_id,
    COALESCE(p_date, v_now),
    ROUND(COALESCE(p_total_sales, 0), 2),
    ROUND(COALESCE(p_cash_in_drawer, 0), 2),
    ROUND(COALESCE(p_cash_difference, 0), 2),
    COALESCE(p_sales_count, 0),
    v_clean_notes,
    p_client_mutation_id
  )
  RETURNING id INTO v_id;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'CASH_CLOSING_Z',
    'cash_closings',
    v_id,
    jsonb_build_object(
      'total_sales', ROUND(COALESCE(p_total_sales, 0), 2),
      'cash_in_drawer', ROUND(COALESCE(p_cash_in_drawer, 0), 2),
      'cash_difference', ROUND(COALESCE(p_cash_difference, 0), 2),
      'sales_count', COALESCE(p_sales_count, 0)
    ),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_id,
    'date', COALESCE(p_date, v_now),
    'total_sales', ROUND(COALESCE(p_total_sales, 0), 2),
    'cash_in_drawer', ROUND(COALESCE(p_cash_in_drawer, 0), 2),
    'cash_difference', ROUND(COALESCE(p_cash_difference, 0), 2),
    'sales_count', COALESCE(p_sales_count, 0),
    'notes', v_clean_notes,
    'isIdempotentReplay', false
  );
END;
$$;

-- Permisos de ejecución explícitos
REVOKE ALL ON FUNCTION public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_void_sale(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_void_sale(UUID, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_add_payment(UUID, NUMERIC, TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_add_payment(UUID, NUMERIC, TEXT, UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_add_inventory_movement(UUID, TEXT, NUMERIC, NUMERIC, TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_add_inventory_movement(UUID, TEXT, NUMERIC, NUMERIC, TEXT, UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_add_cash_movement(TEXT, TEXT, NUMERIC, TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_add_cash_movement(TEXT, TEXT, NUMERIC, TEXT, UUID) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_create_cash_closing(TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, INTEGER, TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_create_cash_closing(TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, INTEGER, TEXT, UUID) TO authenticated;
