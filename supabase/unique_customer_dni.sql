-- ============================================================================
-- LIMPIEZA DE CLIENTES CON DNI DUPLICADO Y RESTRICCIÓN UNIQUE ESTRICTA EN DNI
-- Ejecutar en Supabase -> SQL Editor (New Query)
-- ============================================================================

BEGIN;

-- 1. Normalizar DNIs existentes (solo dígitos; vacíos pasan a NULL para no chocar)
UPDATE public.customers
SET dni = NULLIF(regexp_replace(TRIM(COALESCE(dni, '')), '[^0-9]', '', 'g'), '');

-- 2. Reasignar ventas y pagos de clientes duplicados al registro principal (con mayor saldo o más antiguo)
--    y consolidar el saldo antes de eliminar los duplicados (evita perder ventas o romper Foreign Keys)
WITH ranked AS (
    SELECT
        id,
        dni,
        COALESCE(balance, 0) AS balance,
        FIRST_VALUE(id) OVER (
            PARTITION BY dni
            ORDER BY COALESCE(is_active, true) DESC, COALESCE(balance, 0) DESC, created_at ASC, id ASC
        ) AS keep_id,
        ROW_NUMBER() OVER (
            PARTITION BY dni
            ORDER BY COALESCE(is_active, true) DESC, COALESCE(balance, 0) DESC, created_at ASC, id ASC
        ) AS rn
    FROM public.customers
    WHERE dni IS NOT NULL
),
dups AS (
    SELECT id AS dup_id, keep_id, balance
    FROM ranked
    WHERE rn > 1
),
sum_dup_balances AS (
    SELECT keep_id, SUM(balance) AS extra_balance
    FROM dups
    GROUP BY keep_id
)
UPDATE public.customers c
SET balance = COALESCE(c.balance, 0) + s.extra_balance,
    updated_at = TIMEZONE('utc', NOW())
FROM sum_dup_balances s
WHERE c.id = s.keep_id;

WITH ranked AS (
    SELECT
        id,
        FIRST_VALUE(id) OVER (
            PARTITION BY dni
            ORDER BY COALESCE(is_active, true) DESC, COALESCE(balance, 0) DESC, created_at ASC, id ASC
        ) AS keep_id,
        ROW_NUMBER() OVER (
            PARTITION BY dni
            ORDER BY COALESCE(is_active, true) DESC, COALESCE(balance, 0) DESC, created_at ASC, id ASC
        ) AS rn
    FROM public.customers
    WHERE dni IS NOT NULL
),
dups AS (
    SELECT id AS dup_id, keep_id
    FROM ranked
    WHERE rn > 1
)
UPDATE public.sales s
SET customer_id = d.keep_id
FROM dups d
WHERE s.customer_id = d.dup_id;

WITH ranked AS (
    SELECT
        id,
        FIRST_VALUE(id) OVER (
            PARTITION BY dni
            ORDER BY COALESCE(is_active, true) DESC, COALESCE(balance, 0) DESC, created_at ASC, id ASC
        ) AS keep_id,
        ROW_NUMBER() OVER (
            PARTITION BY dni
            ORDER BY COALESCE(is_active, true) DESC, COALESCE(balance, 0) DESC, created_at ASC, id ASC
        ) AS rn
    FROM public.customers
    WHERE dni IS NOT NULL
),
dups AS (
    SELECT id AS dup_id, keep_id
    FROM ranked
    WHERE rn > 1
)
UPDATE public.customer_payments p
SET customer_id = d.keep_id
FROM dups d
WHERE p.customer_id = d.dup_id;

-- 3. Eliminar físicamente todos los registros duplicados de clientes con el mismo DNI
WITH ranked AS (
    SELECT
        id,
        ROW_NUMBER() OVER (
            PARTITION BY dni
            ORDER BY COALESCE(is_active, true) DESC, COALESCE(balance, 0) DESC, created_at ASC, id ASC
        ) AS rn
    FROM public.customers
    WHERE dni IS NOT NULL
)
DELETE FROM public.customers
WHERE id IN (SELECT id FROM ranked WHERE rn > 1);

-- 4. Crear índice UNIQUE irrepetible sobre DNI (permite NULL para clientes sin DNI cargado)
DROP INDEX IF EXISTS public.idx_customers_unique_dni;
CREATE UNIQUE INDEX idx_customers_unique_dni
    ON public.customers (dni)
    WHERE dni IS NOT NULL AND TRIM(dni) <> '';

COMMIT;

NOTIFY pgrst, 'reload schema';
