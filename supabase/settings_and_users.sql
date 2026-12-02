-- ============================================================================
-- CONFIGURACIÓN DEL COMERCIO Y GESTIÓN DE EMPLEADOS (SOLO ADMIN)
-- Ejecutar en Supabase -> SQL Editor (New Query)
-- ============================================================================

-- 1. TABLA SINGLETON DE CONFIGURACIÓN DEL LOCAL
CREATE TABLE IF NOT EXISTS public.business_settings (
    id INTEGER PRIMARY KEY DEFAULT 1 CHECK (id = 1),
    business_name TEXT NOT NULL DEFAULT 'Mi Carnicería',
    address TEXT DEFAULT '',
    phone TEXT DEFAULT '',
    cuit TEXT DEFAULT '',
    payment_alias TEXT DEFAULT '',
    receipt_footer TEXT DEFAULT 'Comprobante interno no válido como factura. ¡Gracias por su compra!',
    scale_mode TEXT NOT NULL DEFAULT 'weight' CHECK (scale_mode IN ('weight', 'price')),
    scale_prefix TEXT NOT NULL DEFAULT '20' CHECK (scale_prefix IN ('20', '21', '22')),
    updated_at TIMESTAMPTZ DEFAULT TIMEZONE('utc', NOW()) NOT NULL
);

INSERT INTO public.business_settings (id, business_name)
VALUES (1, 'Mi Carnicería')
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.business_settings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "business_settings_read_auth" ON public.business_settings;
CREATE POLICY "business_settings_read_auth" ON public.business_settings
    FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "business_settings_write_admin" ON public.business_settings;
CREATE POLICY "business_settings_write_admin" ON public.business_settings
    FOR ALL TO authenticated
    USING (public.get_my_role() = 'admin')
    WITH CHECK (public.get_my_role() = 'admin');

-- 2. ASEGURAR COLUMNA is_active EN PROFILES
ALTER TABLE IF EXISTS public.profiles ADD COLUMN IF NOT EXISTS is_active BOOLEAN DEFAULT true;

-- 3. RPC SEGURO PARA ADMINISTRAR EMPLEADOS (SOLO ADMIN)
CREATE OR REPLACE FUNCTION public.rpc_manage_employee_profile(
    p_user_id UUID,
    p_role TEXT DEFAULT NULL,
    p_is_active BOOLEAN DEFAULT NULL,
    p_full_name TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller_id UUID := auth.uid();
    v_caller_role TEXT := public.get_my_role();
    v_updated RECORD;
BEGIN
    IF v_caller_id IS NULL OR v_caller_role <> 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador puede gestionar empleados y roles.' USING ERRCODE = '42501';
    END IF;

    IF p_user_id = v_caller_id AND p_is_active = false THEN
        RAISE EXCEPTION 'No podés desactivar tu propia cuenta de Administrador.' USING ERRCODE = '20080';
    END IF;

    IF p_role IS NOT NULL AND p_role NOT IN ('admin', 'cajero', 'stock') THEN
        RAISE EXCEPTION 'Rol inválido: %. Debe ser admin, cajero o stock.', p_role USING ERRCODE = '20081';
    END IF;

    UPDATE public.profiles
    SET role = COALESCE(p_role, role::text)::user_role,
        is_active = COALESCE(p_is_active, is_active),
        full_name = COALESCE(NULLIF(TRIM(p_full_name), ''), full_name),
        updated_at = TIMEZONE('utc', NOW())
    WHERE id = p_user_id
    RETURNING id, username, full_name, role::text AS role, is_active INTO v_updated;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Empleado no encontrado.' USING ERRCODE = '20082';
    END IF;

    -- Sincronizar metadata en auth.users para que el JWT refleje el nuevo rol
    IF p_role IS NOT NULL THEN
        UPDATE auth.users
        SET raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb) || jsonb_build_object('role', p_role)
        WHERE id = p_user_id;
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_caller_id,
        'MANAGE_EMPLOYEE',
        'profiles',
        p_user_id,
        jsonb_build_object('role', v_updated.role, 'isActive', v_updated.is_active, 'fullName', v_updated.full_name)
    );

    RETURN jsonb_build_object(
        'id', v_updated.id,
        'username', v_updated.username,
        'fullName', v_updated.full_name,
        'role', v_updated.role,
        'isActive', v_updated.is_active
    );
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_manage_employee_profile(UUID, TEXT, BOOLEAN, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_manage_employee_profile(UUID, TEXT, BOOLEAN, TEXT) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
