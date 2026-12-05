-- ============================================================================
-- FASE 1: ÍNDICES DE RENDIMIENTO, RESTRICCIONES DE INTEGRIDAD Y RPCs PROVEEDORES
-- ============================================================================
-- Script idempotente (puede ejecutarse más de una vez de forma segura).
-- ============================================================================

-- 1. Índices faltantes en claves foráneas y columnas de consulta frecuente
CREATE INDEX IF NOT EXISTS idx_sales_customer_id ON public.sales (customer_id);
CREATE INDEX IF NOT EXISTS idx_sales_ticket_number ON public.sales (ticket_number DESC);
CREATE INDEX IF NOT EXISTS idx_sales_method ON public.sales (method);
CREATE INDEX IF NOT EXISTS idx_sales_created_at_desc ON public.sales (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_sale_items_product_id ON public.sale_items (product_id);
CREATE INDEX IF NOT EXISTS idx_sale_items_sale_id ON public.sale_items (sale_id);

CREATE INDEX IF NOT EXISTS idx_products_category_id ON public.products (category_id);
CREATE INDEX IF NOT EXISTS idx_products_barcode ON public.products (barcode) WHERE barcode IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_products_active_name ON public.products (is_active, name);

CREATE INDEX IF NOT EXISTS idx_customers_active_name ON public.customers (is_active, name);
CREATE INDEX IF NOT EXISTS idx_customer_payments_customer_id ON public.customer_payments (customer_id);
CREATE INDEX IF NOT EXISTS idx_customer_payments_created_at_desc ON public.customer_payments (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_inventory_movements_product_id ON public.inventory_movements (product_id);
CREATE INDEX IF NOT EXISTS idx_inventory_movements_created_at_desc ON public.inventory_movements (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_supplier_purchases_created_at_desc ON public.supplier_purchases (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_supplier_purchases_status ON public.supplier_purchases (status);
CREATE INDEX IF NOT EXISTS idx_supplier_payments_purchase_id ON public.supplier_payments (purchase_id);
CREATE INDEX IF NOT EXISTS idx_supplier_payments_created_at_desc ON public.supplier_payments (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cash_movements_user_id ON public.cash_movements (user_id);
CREATE INDEX IF NOT EXISTS idx_cash_movements_type_created_at ON public.cash_movements (type, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_audit_logs_user_id ON public.audit_logs (user_id);
CREATE INDEX IF NOT EXISTS idx_audit_logs_created_at_desc ON public.audit_logs (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_profiles_role_active ON public.profiles (role, is_active);

-- 2. Restricción de PLU único en productos activos (solo si no existen duplicados previos)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_indexes
    WHERE schemaname = 'public' AND indexname = 'uq_products_plu_active'
  ) THEN
    IF NOT EXISTS (
      SELECT plu FROM public.products
      WHERE is_active = true AND plu IS NOT NULL
      GROUP BY plu HAVING COUNT(*) > 1
    ) THEN
      CREATE UNIQUE INDEX uq_products_plu_active
        ON public.products (plu)
        WHERE is_active = true AND plu IS NOT NULL;
    ELSE
      RAISE NOTICE 'Omitido uq_products_plu_active porque existen PLUs duplicados en productos activos. Limpialos y re-ejecutá.';
    END IF;
  END IF;
END $$;

-- 3. Restricciones CHECK seguras (NOT VALID para no fallar si hubiera históricos sucios, luego VALIDATE si aplica)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_supplier_purchases_paid_lte_total') THEN
    ALTER TABLE public.supplier_purchases
      ADD CONSTRAINT chk_supplier_purchases_paid_lte_total
      CHECK (COALESCE(paid_amount, 0) <= total) NOT VALID;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_suppliers_balance_non_negative') THEN
    ALTER TABLE public.suppliers
      ADD CONSTRAINT chk_suppliers_balance_non_negative
      CHECK (COALESCE(balance, 0) >= 0) NOT VALID;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_cash_closings_non_negative') THEN
    ALTER TABLE public.cash_closings
      ADD CONSTRAINT chk_cash_closings_non_negative
      CHECK (COALESCE(total_sales, 0) >= 0 AND COALESCE(cash_in_drawer, 0) >= 0 AND COALESCE(sales_count, 0) >= 0) NOT VALID;
  END IF;
END $$;

-- 4. Endurecer rpc_add_supplier_payment: evita sobrepagos (> deuda y > saldo de factura),
--    fija search_path = public, pg_temp y devuelve valores persistidos en replay idempotente.
DROP FUNCTION IF EXISTS public.rpc_add_supplier_payment(UUID, UUID, NUMERIC, TEXT, TEXT, UUID);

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
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id UUID := auth.uid();
  v_role TEXT := public.get_my_role();
  v_existing RECORD;
  v_supp RECORD;
  v_purch RECORD;
  v_pay_id UUID;
  v_now TIMESTAMPTZ := NOW();
  v_clean_amount NUMERIC := ROUND(COALESCE(p_amount, 0), 2);
  v_clean_notes TEXT := LEFT(COALESCE(TRIM(p_notes), ''), 500);
  v_new_balance NUMERIC;
  v_new_paid NUMERIC;
  v_new_status TEXT;
BEGIN
  IF v_user_id IS NULL OR v_role <> 'admin' THEN
    RAISE EXCEPTION 'Solo un administrador puede registrar pagos a proveedores.' USING ERRCODE = '42501';
  END IF;

  IF p_method IS NULL OR p_method NOT IN ('Efectivo', 'Transferencia', 'Cheque', 'Tarjeta') THEN
    RAISE EXCEPTION 'Método de pago a proveedor inválido.' USING ERRCODE = '20001';
  END IF;

  IF v_clean_amount <= 0 THEN
    RAISE EXCEPTION 'El monto del pago debe ser mayor a 0.' USING ERRCODE = '20004';
  END IF;

  IF p_client_mutation_id IS NOT NULL THEN
    SELECT id, supplier_id, purchase_id, amount, method, notes, created_at
      INTO v_existing
    FROM public.supplier_payments
    WHERE client_mutation_id = p_client_mutation_id
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id,
        'supplierId', v_existing.supplier_id,
        'purchaseId', v_existing.purchase_id,
        'amount', v_existing.amount,
        'method', v_existing.method,
        'notes', v_existing.notes,
        'date', v_existing.created_at,
        'isIdempotentReplay', true
      );
    END IF;
  END IF;

  SELECT id, name, COALESCE(balance, 0) AS balance, is_active
    INTO v_supp
  FROM public.suppliers
  WHERE id = p_supplier_id
  FOR UPDATE;

  IF NOT FOUND OR v_supp.is_active IS NOT TRUE THEN
    RAISE EXCEPTION 'Proveedor no encontrado o inactivo.' USING ERRCODE = '20010';
  END IF;

  IF v_clean_amount > v_supp.balance THEN
    RAISE EXCEPTION 'El pago ($%) supera la deuda actual con el proveedor "%" ($%).',
      v_clean_amount, v_supp.name, v_supp.balance
      USING ERRCODE = '20054';
  END IF;

  IF p_purchase_id IS NOT NULL THEN
    SELECT id, total, COALESCE(paid_amount, 0) AS paid_amount
      INTO v_purch
    FROM public.supplier_purchases
    WHERE id = p_purchase_id AND supplier_id = p_supplier_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Factura/compra no encontrada para este proveedor.' USING ERRCODE = '20010';
    END IF;

    IF (v_purch.paid_amount + v_clean_amount) > v_purch.total THEN
      RAISE EXCEPTION 'El pago ($%) excede el saldo pendiente de la factura ($%).',
        v_clean_amount, (v_purch.total - v_purch.paid_amount)
        USING ERRCODE = '20054';
    END IF;

    v_new_paid := ROUND(v_purch.paid_amount + v_clean_amount, 2);
    v_new_status := CASE WHEN v_new_paid >= v_purch.total THEN 'paid' ELSE 'partial' END;

    UPDATE public.supplier_purchases
    SET paid_amount = v_new_paid,
        status = v_new_status
    WHERE id = p_purchase_id;
  END IF;

  INSERT INTO public.supplier_payments (
    supplier_id, purchase_id, amount, method, notes, client_mutation_id, created_at
  )
  VALUES (
    p_supplier_id, p_purchase_id, v_clean_amount, p_method, v_clean_notes, p_client_mutation_id, v_now
  )
  RETURNING id INTO v_pay_id;

  v_new_balance := ROUND(v_supp.balance - v_clean_amount, 2);
  UPDATE public.suppliers
  SET balance = v_new_balance,
      updated_at = v_now
  WHERE id = p_supplier_id;

  -- Si se pagó en efectivo, registrar egreso en caja automáticamente
  IF p_method = 'Efectivo' THEN
    INSERT INTO public.cash_movements (user_id, type, category, amount, note, created_at)
    VALUES (
      v_user_id,
      'egreso',
      'Proveedores',
      v_clean_amount,
      'Pago a proveedor: ' || v_supp.name || CASE WHEN v_clean_notes <> '' THEN ' - ' || v_clean_notes ELSE '' END,
      v_now
    );
  END IF;

  INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details, created_at)
  VALUES (
    v_user_id,
    'SUPPLIER_PAYMENT',
    'supplier_payments',
    v_pay_id,
    jsonb_build_object(
      'supplier_id', p_supplier_id,
      'purchase_id', p_purchase_id,
      'amount', v_clean_amount,
      'method', p_method,
      'new_balance', v_new_balance
    ),
    v_now
  );

  RETURN jsonb_build_object(
    'id', v_pay_id,
    'supplierId', p_supplier_id,
    'purchaseId', p_purchase_id,
    'amount', v_clean_amount,
    'method', p_method,
    'notes', v_clean_notes,
    'date', v_now,
    'newBalance', v_new_balance,
    'isIdempotentReplay', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_add_supplier_payment(UUID, UUID, NUMERIC, TEXT, TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_add_supplier_payment(UUID, UUID, NUMERIC, TEXT, TEXT, UUID) TO authenticated;
