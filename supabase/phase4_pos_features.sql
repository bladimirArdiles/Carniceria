-- ============================================================================
-- FASE 4: TURNOS DE CAJA, PAGOS MIXTOS Y DESCUENTOS / RECARGOS
-- ============================================================================
-- Script idempotente (single-tenant, compatible con columnas TEXT y enums).
-- Incluye:
--   1. public.cash_shifts (apertura/cierre de turno con fondo inicial y arqueo ciego)
--   2. public.sale_payments (pagos mixtos / divididos)
--   3. Descuento efectivo y recargo tarjeta en business_settings y sales
--   4. rpc_open_cash_shift, rpc_close_cash_shift, rpc_process_sale y rpc_void_sale actualizadas
-- ============================================================================

-- 1. Tabla de Turnos de Caja (cash_shifts)
CREATE TABLE IF NOT EXISTS public.cash_shifts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  opened_by UUID REFERENCES auth.users(id) NOT NULL,
  closed_by UUID REFERENCES auth.users(id),
  opened_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  closed_at TIMESTAMPTZ,
  opening_cash NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (opening_cash >= 0),
  expected_cash NUMERIC(12,2),
  counted_cash NUMERIC(12,2) CHECK (counted_cash IS NULL OR counted_cash >= 0),
  difference NUMERIC(12,2),
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
  notes TEXT DEFAULT ''
);

-- Garantizar que solo pueda existir UN turno abierto a la vez
CREATE UNIQUE INDEX IF NOT EXISTS uq_one_open_cash_shift
  ON public.cash_shifts ((true))
  WHERE status = 'open';

CREATE INDEX IF NOT EXISTS idx_cash_shifts_opened_at_desc
  ON public.cash_shifts (opened_at DESC);

ALTER TABLE public.cash_shifts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS cash_shifts_select_staff ON public.cash_shifts;
CREATE POLICY cash_shifts_select_staff ON public.cash_shifts
  FOR SELECT
  TO authenticated
  USING (public.get_my_role() IN ('admin', 'cajero'));

-- Vincular shift_id a ventas, cobros de fiados y movimientos de caja
ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS shift_id UUID REFERENCES public.cash_shifts(id),
  ADD COLUMN IF NOT EXISTS discount_amount NUMERIC(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS surcharge_amount NUMERIC(12,2) NOT NULL DEFAULT 0;

ALTER TABLE public.customer_payments
  ADD COLUMN IF NOT EXISTS shift_id UUID REFERENCES public.cash_shifts(id);

ALTER TABLE public.cash_movements
  ADD COLUMN IF NOT EXISTS shift_id UUID REFERENCES public.cash_shifts(id);

CREATE INDEX IF NOT EXISTS idx_sales_shift_id ON public.sales (shift_id) WHERE shift_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_customer_payments_shift_id ON public.customer_payments (shift_id) WHERE shift_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_cash_movements_shift_id ON public.cash_movements (shift_id) WHERE shift_id IS NOT NULL;

-- 2. Tabla de Pagos Mixtos / Divididos (sale_payments)
CREATE TABLE IF NOT EXISTS public.sale_payments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sale_id UUID NOT NULL REFERENCES public.sales(id) ON DELETE CASCADE,
  method TEXT NOT NULL CHECK (method IN ('Efectivo', 'Transferencia', 'Tarjeta', 'Fiado')),
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sale_payments_sale_id ON public.sale_payments (sale_id);
CREATE INDEX IF NOT EXISTS idx_sale_payments_method_created ON public.sale_payments (method, created_at DESC);

ALTER TABLE public.sale_payments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS sale_payments_select_staff ON public.sale_payments;
CREATE POLICY sale_payments_select_staff ON public.sale_payments
  FOR SELECT
  TO authenticated
  USING (public.get_my_role() IN ('admin', 'cajero'));

-- 3. Configuración de Descuento Efectivo y Recargo Tarjeta en business_settings
ALTER TABLE public.business_settings
  ADD COLUMN IF NOT EXISTS cash_discount_pct NUMERIC(5,2) NOT NULL DEFAULT 0 CHECK (cash_discount_pct >= 0 AND cash_discount_pct <= 50),
  ADD COLUMN IF NOT EXISTS card_surcharge_pct NUMERIC(5,2) NOT NULL DEFAULT 0 CHECK (card_surcharge_pct >= 0 AND card_surcharge_pct <= 50);

-- ============================================================================
-- 4. RPC: rpc_open_cash_shift (Abrir turno con fondo inicial)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_open_cash_shift(NUMERIC, TEXT);

CREATE OR REPLACE FUNCTION public.rpc_open_cash_shift(
  p_opening_cash NUMERIC DEFAULT 0,
  p_notes TEXT DEFAULT ''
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
  v_shift_id UUID;
  v_now TIMESTAMPTZ := NOW();
  v_clean_cash NUMERIC := ROUND(COALESCE(p_opening_cash, 0), 2);
  v_clean_notes TEXT := LEFT(COALESCE(TRIM(p_notes), ''), 500);
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
    RAISE EXCEPTION 'No autorizado para abrir turno de caja.' USING ERRCODE = '42501';
  END IF;

  IF v_clean_cash < 0 THEN
    RAISE EXCEPTION 'El fondo inicial no puede ser negativo.' USING ERRCODE = '20004';
  END IF;

  SELECT id, opened_at, opening_cash, opened_by INTO v_existing
  FROM public.cash_shifts
  WHERE status = 'open'
  LIMIT 1;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'id', v_existing.id,
      'openedAt', v_existing.opened_at,
      'openingCash', v_existing.opening_cash,
      'openedBy', v_existing.opened_by,
      'status', 'open',
      'alreadyOpen', true
    );
  END IF;

  INSERT INTO public.cash_shifts (opened_by, opened_at, opening_cash, status, notes)
  VALUES (v_user_id, v_now, v_clean_cash, 'open', v_clean_notes)
  RETURNING id INTO v_shift_id;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'CASH_SHIFT_OPENED',
    'cash_shifts',
    v_shift_id,
    jsonb_build_object('opening_cash', v_clean_cash, 'notes', v_clean_notes),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_shift_id,
    'openedAt', v_now,
    'openingCash', v_clean_cash,
    'openedBy', v_user_id,
    'status', 'open',
    'alreadyOpen', false
  );
END;
$$;

-- ============================================================================
-- 5. RPC: rpc_close_cash_shift (Cierre de turno con cálculo server-side)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_close_cash_shift(UUID, NUMERIC, TEXT);

CREATE OR REPLACE FUNCTION public.rpc_close_cash_shift(
  p_shift_id UUID,
  p_counted_cash NUMERIC DEFAULT 0,
  p_notes TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_shift RECORD;
  v_now TIMESTAMPTZ := NOW();
  v_counted NUMERIC := ROUND(COALESCE(p_counted_cash, 0), 2);
  v_clean_notes TEXT := LEFT(COALESCE(TRIM(p_notes), ''), 500);
  v_cash_sales NUMERIC := 0;
  v_transfer_sales NUMERIC := 0;
  v_card_sales NUMERIC := 0;
  v_credit_sales NUMERIC := 0;
  v_total_sales NUMERIC := 0;
  v_sales_count INTEGER := 0;
  v_cash_payments NUMERIC := 0;
  v_inflows NUMERIC := 0;
  v_expenses NUMERIC := 0;
  v_expected_cash NUMERIC := 0;
  v_diff NUMERIC := 0;
  v_closing_id UUID;
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
    RAISE EXCEPTION 'No autorizado para cerrar turno de caja.' USING ERRCODE = '42501';
  END IF;

  IF v_counted < 0 THEN
    RAISE EXCEPTION 'El efectivo contado no puede ser negativo.' USING ERRCODE = '20004';
  END IF;

  SELECT * INTO v_shift
  FROM public.cash_shifts
  WHERE id = p_shift_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Turno de caja no encontrado.' USING ERRCODE = '20010';
  END IF;

  IF v_shift.status = 'closed' THEN
    RETURN jsonb_build_object(
      'id', v_shift.id,
      'status', 'closed',
      'openingCash', v_shift.opening_cash,
      'expectedCash', v_shift.expected_cash,
      'countedCash', v_shift.counted_cash,
      'difference', v_shift.difference,
      'closedAt', v_shift.closed_at,
      'alreadyClosed', true
    );
  END IF;

  -- Ventas del turno (usando sale_payments si existen, o sales.method para compatibilidad)
  SELECT COUNT(*), COALESCE(SUM(total), 0)
    INTO v_sales_count, v_total_sales
  FROM public.sales
  WHERE status <> 'voided'
    AND (shift_id = p_shift_id OR (shift_id IS NULL AND created_at >= v_shift.opened_at));

  SELECT
    COALESCE(SUM(CASE WHEN sp.method = 'Efectivo' THEN sp.amount ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN sp.method = 'Transferencia' THEN sp.amount ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN sp.method = 'Tarjeta' THEN sp.amount ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN sp.method = 'Fiado' THEN sp.amount ELSE 0 END), 0)
  INTO v_cash_sales, v_transfer_sales, v_card_sales, v_credit_sales
  FROM public.sales s
  LEFT JOIN public.sale_payments sp ON sp.sale_id = s.id
  WHERE s.status <> 'voided'
    AND (s.shift_id = p_shift_id OR (s.shift_id IS NULL AND s.created_at >= v_shift.opened_at));

  -- Fallback para ventas sin filas en sale_payments
  IF (v_cash_sales + v_transfer_sales + v_card_sales + v_credit_sales) = 0 AND v_total_sales > 0 THEN
    SELECT
      COALESCE(SUM(CASE WHEN method::TEXT = 'Efectivo' THEN total ELSE 0 END), 0),
      COALESCE(SUM(CASE WHEN method::TEXT = 'Transferencia' THEN total ELSE 0 END), 0),
      COALESCE(SUM(CASE WHEN method::TEXT = 'Tarjeta' THEN total ELSE 0 END), 0),
      COALESCE(SUM(CASE WHEN method::TEXT = 'Fiado' THEN total ELSE 0 END), 0)
    INTO v_cash_sales, v_transfer_sales, v_card_sales, v_credit_sales
    FROM public.sales
    WHERE status <> 'voided'
      AND (shift_id = p_shift_id OR (shift_id IS NULL AND created_at >= v_shift.opened_at));
  END IF;

  -- Cobros de fiados en efectivo del turno
  SELECT COALESCE(SUM(amount), 0)
    INTO v_cash_payments
  FROM public.customer_payments
  WHERE method::TEXT = 'Efectivo'
    AND (shift_id = p_shift_id OR (shift_id IS NULL AND created_at >= v_shift.opened_at));

  -- Ingresos y egresos de caja del turno
  SELECT
    COALESCE(SUM(CASE WHEN type = 'ingreso' THEN amount ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN type = 'egreso' THEN amount ELSE 0 END), 0)
  INTO v_inflows, v_expenses
  FROM public.cash_movements
  WHERE (shift_id = p_shift_id OR (shift_id IS NULL AND created_at >= v_shift.opened_at));

  v_expected_cash := ROUND(v_shift.opening_cash + v_cash_sales + v_cash_payments + v_inflows - v_expenses, 2);
  v_diff := ROUND(v_counted - v_expected_cash, 2);

  UPDATE public.cash_shifts
  SET closed_by = v_user_id,
      closed_at = v_now,
      expected_cash = v_expected_cash,
      counted_cash = v_counted,
      difference = v_diff,
      status = 'closed',
      notes = CASE WHEN v_clean_notes <> '' THEN v_clean_notes ELSE notes END
  WHERE id = p_shift_id;

  -- Registrar también en cash_closings para historial unificado
  INSERT INTO public.cash_closings (user_id, date, total_sales, cash_in_drawer, cash_difference, sales_count, notes)
  VALUES (
    v_user_id,
    v_now,
    ROUND(v_total_sales, 2),
    v_counted,
    v_diff,
    v_sales_count,
    'Cierre de turno | Fondo inicial: $' || ROUND(v_shift.opening_cash) || ' | Esperado: $' || ROUND(v_expected_cash) ||
      CASE WHEN v_clean_notes <> '' THEN ' | ' || v_clean_notes ELSE '' END
  )
  RETURNING id INTO v_closing_id;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'CASH_SHIFT_CLOSED',
    'cash_shifts',
    p_shift_id,
    jsonb_build_object(
      'opening_cash', v_shift.opening_cash,
      'expected_cash', v_expected_cash,
      'counted_cash', v_counted,
      'difference', v_diff,
      'total_sales', v_total_sales,
      'sales_count', v_sales_count,
      'closing_id', v_closing_id
    ),
    v_now
  );

  RETURN jsonb_build_object(
    'id', p_shift_id,
    'closingId', v_closing_id,
    'status', 'closed',
    'openedAt', v_shift.opened_at,
    'closedAt', v_now,
    'openingCash', v_shift.opening_cash,
    'cashSales', v_cash_sales,
    'transferSales', v_transfer_sales,
    'cardSales', v_card_sales,
    'creditSales', v_credit_sales,
    'cashPayments', v_cash_payments,
    'inflows', v_inflows,
    'expenses', v_expenses,
    'expectedCash', v_expected_cash,
    'countedCash', v_counted,
    'difference', v_diff,
    'totalSales', v_total_sales,
    'salesCount', v_sales_count,
    'alreadyClosed', false
  );
END;
$$;

-- ============================================================================
-- 6. RPC: rpc_process_sale (soporta pagos mixtos, turno activo y desc/recargo)
-- ============================================================================
DROP FUNCTION IF EXISTS public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN, JSONB, UUID, NUMERIC, NUMERIC);
DROP FUNCTION IF EXISTS public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN);

CREATE OR REPLACE FUNCTION public.rpc_process_sale(
  p_customer_id UUID,
  p_method TEXT,
  p_items JSONB,
  p_tendered NUMERIC DEFAULT 0,
  p_change NUMERIC DEFAULT 0,
  p_client_mutation_id UUID DEFAULT NULL,
  p_override_credit_limit BOOLEAN DEFAULT false,
  p_payments JSONB DEFAULT NULL,
  p_shift_id UUID DEFAULT NULL,
  p_discount_amount NUMERIC DEFAULT 0,
  p_surcharge_amount NUMERIC DEFAULT 0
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
  v_subtotal NUMERIC := 0;
  v_discount NUMERIC := ROUND(GREATEST(0, COALESCE(p_discount_amount, 0)), 2);
  v_surcharge NUMERIC := ROUND(GREATEST(0, COALESCE(p_surcharge_amount, 0)), 2);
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
  v_pay_elem JSONB;
  v_payments_sum NUMERIC := 0;
  v_fiado_amount NUMERIC := 0;
  v_cash_portion NUMERIC := 0;
  v_primary_method TEXT := p_method;
  v_active_shift_id UUID := p_shift_id;
BEGIN
  IF v_user_id IS NULL OR v_role NOT IN ('admin', 'cajero') THEN
    RAISE EXCEPTION 'No autorizado para registrar ventas en mostrador.' USING ERRCODE = '42501';
  END IF;

  IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Tarjeta', 'Fiado', 'Mixto') THEN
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

  -- Vincular turno abierto automáticamente si no vino explícito
  IF v_active_shift_id IS NULL THEN
    SELECT id INTO v_active_shift_id FROM public.cash_shifts WHERE status = 'open' LIMIT 1;
  END IF;

  -- Validar y bloquear productos en orden determinístico (sin deadlocks)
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

    IF v_prod.stock <= 0 OR v_prod.stock < v_qty THEN
      RAISE EXCEPTION 'Stock insuficiente para "%": disponible % %, solicitado % %.',
        v_prod.name, v_prod.stock, v_prod.unit_text, v_qty, v_prod.unit_text
        USING ERRCODE = '20053';
    END IF;

    v_line_total := ROUND(v_qty * v_prod.price);
    v_subtotal := v_subtotal + v_line_total;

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

  IF jsonb_array_length(v_resolved_items) = 0 OR v_subtotal <= 0 THEN
    RAISE EXCEPTION 'Todos los ítems deben pertenecer al catálogo activo.' USING ERRCODE = '20006';
  END IF;

  -- Validar que el descuento no supere el 50% del subtotal
  IF v_discount > ROUND(v_subtotal * 0.5, 2) THEN
    RAISE EXCEPTION 'El descuento supera el máximo permitido (50%%).' USING ERRCODE = '20004';
  END IF;

  v_total := ROUND(v_subtotal - v_discount + v_surcharge);
  IF v_total <= 0 THEN
    RAISE EXCEPTION 'El total final de la venta debe ser mayor a $0.' USING ERRCODE = '20004';
  END IF;

  -- Evaluar pagos mixtos vs pago único
  IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array' AND jsonb_array_length(p_payments) > 0 THEN
    FOR v_pay_elem IN SELECT * FROM jsonb_array_elements(p_payments)
    LOOP
      IF (v_pay_elem->>'method') NOT IN ('Efectivo', 'Transferencia', 'Tarjeta', 'Fiado') THEN
        RAISE EXCEPTION 'Medio de pago inválido en pago mixto.' USING ERRCODE = '20001';
      END IF;
      IF COALESCE((v_pay_elem->>'amount')::NUMERIC, 0) <= 0 THEN
        RAISE EXCEPTION 'Cada monto de pago mixto debe ser mayor a $0.' USING ERRCODE = '20004';
      END IF;
      v_payments_sum := v_payments_sum + ROUND((v_pay_elem->>'amount')::NUMERIC, 2);
      IF (v_pay_elem->>'method') = 'Fiado' THEN
        v_fiado_amount := v_fiado_amount + ROUND((v_pay_elem->>'amount')::NUMERIC, 2);
      ELSIF (v_pay_elem->>'method') = 'Efectivo' THEN
        v_cash_portion := v_cash_portion + ROUND((v_pay_elem->>'amount')::NUMERIC, 2);
      END IF;
    END LOOP;

    IF ABS(v_payments_sum - v_total) > 1 THEN
      RAISE EXCEPTION 'La suma de los pagos ($%) no coincide con el total de la venta ($%).', v_payments_sum, v_total
        USING ERRCODE = '20007';
    END IF;

    -- Elegir método principal compatible con enum (el de mayor monto)
    SELECT elem->>'method' INTO v_primary_method
    FROM jsonb_array_elements(p_payments) AS elem
    ORDER BY (elem->>'amount')::NUMERIC DESC
    LIMIT 1;
  ELSE
    IF p_method = 'Mixto' THEN
      RAISE EXCEPTION 'Debe detallar los pagos en una venta con pago mixto.' USING ERRCODE = '20001';
    END IF;
    IF p_method = 'Fiado' THEN
      v_fiado_amount := v_total;
    ELSIF p_method = 'Efectivo' THEN
      v_cash_portion := v_total;
    END IF;
  END IF;

  -- Validar efectivo recibido
  IF v_cash_portion > 0 AND (p_payments IS NULL OR jsonb_array_length(p_payments) = 1) THEN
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

  -- Validar cliente y límite de fiado si hubo porción fiada
  IF v_fiado_amount > 0 THEN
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
       AND (v_cust.balance + v_fiado_amount) > v_cust.credit_limit
       AND NOT (v_role = 'admin' AND COALESCE(p_override_credit_limit, false) = true) THEN
      RAISE EXCEPTION 'Límite de fiado superado ($%). Deuda actual: $%, Porción fiada: $%.',
        v_cust.credit_limit, v_cust.balance, v_fiado_amount
        USING ERRCODE = '20050';
    END IF;
  END IF;

  v_ticket_number := nextval('public.ticket_number_seq');

  SELECT udt_name INTO v_method_udt
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'sales' AND column_name = 'method';

  SELECT udt_name INTO v_unit_udt
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'sale_items' AND column_name = 'unit';

  IF v_method_udt = 'payment_method' THEN
    EXECUTE
      'INSERT INTO public.sales (ticket_number, customer_id, method, subtotal, discount_amount, surcharge_amount, total, tendered, change_returned, status, client_mutation_id, shift_id, created_at)
       VALUES ($1, $2, $3::public.payment_method, $4, $5, $6, $7, $8, $9, ''completed'', $10, $11, $12)
       RETURNING id'
      INTO v_sale_id
      USING v_ticket_number, p_customer_id, v_primary_method, v_subtotal, v_discount, v_surcharge, v_total, v_tendered, v_change, p_client_mutation_id, v_active_shift_id, v_now;
  ELSE
    INSERT INTO public.sales (ticket_number, customer_id, method, subtotal, discount_amount, surcharge_amount, total, tendered, change_returned, status, client_mutation_id, shift_id, created_at)
    VALUES (v_ticket_number, p_customer_id, p_method, v_subtotal, v_discount, v_surcharge, v_total, v_tendered, v_change, 'completed', p_client_mutation_id, v_active_shift_id, v_now)
    RETURNING id INTO v_sale_id;
  END IF;

  -- Persistir desglose de pagos en sale_payments
  IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array' AND jsonb_array_length(p_payments) > 0 THEN
    FOR v_pay_elem IN SELECT * FROM jsonb_array_elements(p_payments)
    LOOP
      INSERT INTO public.sale_payments (sale_id, method, amount, created_at)
      VALUES (v_sale_id, v_pay_elem->>'method', ROUND((v_pay_elem->>'amount')::NUMERIC, 2), v_now);
    END LOOP;
  ELSE
    INSERT INTO public.sale_payments (sale_id, method, amount, created_at)
    VALUES (v_sale_id, v_primary_method, v_total, v_now);
  END IF;

  -- Insertar ítems y descontar stock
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

  -- Actualizar deuda del cliente por la porción fiada exacta
  IF v_fiado_amount > 0 AND p_customer_id IS NOT NULL THEN
    PERFORM set_config('app.bypass_financial_guard', 'on', true);
    UPDATE public.customers
    SET balance = ROUND(COALESCE(balance, 0) + v_fiado_amount, 2),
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
      'subtotal', v_subtotal,
      'discount', v_discount,
      'surcharge', v_surcharge,
      'total', v_total,
      'fiado_amount', v_fiado_amount,
      'shift_id', v_active_shift_id,
      'customer_id', p_customer_id
    ),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_sale_id,
    'ticketNumber', v_ticket_number,
    'date', v_now,
    'subtotal', v_subtotal,
    'discountAmount', v_discount,
    'surchargeAmount', v_surcharge,
    'total', v_total,
    'tendered', v_tendered,
    'change', v_change,
    'shiftId', v_active_shift_id,
    'isIdempotentReplay', false
  );
END;
$$;

-- ============================================================================
-- 7. RPC: rpc_void_sale (revierte exactamente la porción Fiado en pagos mixtos)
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
  v_fiado_to_revert NUMERIC := 0;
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

  -- Calcular porción Fiado exacta desde sale_payments (o total si fue venta legacy)
  SELECT COALESCE(SUM(amount), 0) INTO v_fiado_to_revert
  FROM public.sale_payments
  WHERE sale_id = p_sale_id AND method = 'Fiado';

  IF v_fiado_to_revert = 0 AND v_sale.method_text = 'Fiado' THEN
    v_fiado_to_revert := v_sale.total;
  END IF;

  IF v_fiado_to_revert > 0 AND v_sale.customer_id IS NOT NULL THEN
    PERFORM set_config('app.bypass_financial_guard', 'on', true);
    UPDATE public.customers
    SET balance = GREATEST(0, ROUND(COALESCE(balance, 0) - v_fiado_to_revert, 2)),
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
      'fiado_reverted', v_fiado_to_revert,
      'reason', v_clean_reason
    ),
    v_now
  );

  RETURN jsonb_build_object('success', true, 'alreadyVoided', false);
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_open_cash_shift(NUMERIC, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_open_cash_shift(NUMERIC, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_close_cash_shift(UUID, NUMERIC, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_close_cash_shift(UUID, NUMERIC, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN, JSONB, UUID, NUMERIC, NUMERIC) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_process_sale(UUID, TEXT, JSONB, NUMERIC, NUMERIC, UUID, BOOLEAN, JSONB, UUID, NUMERIC, NUMERIC) TO authenticated;

REVOKE ALL ON FUNCTION public.rpc_void_sale(UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_void_sale(UUID, TEXT) TO authenticated;
