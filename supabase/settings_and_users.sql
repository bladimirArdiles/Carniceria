-- ============================================================================
-- CONFIGURACIÓN DEL COMERCIO Y GESTIÓN DE EMPLEADOS (ENDURECIDO - SOLO ADMIN)
-- Ejecutar en Supabase -> SQL Editor (New Query)
-- ============================================================================

-- 1. ASEGURAR COLUMNA is_active EN PROFILES
ALTER TABLE IF EXISTS public.profiles
    ADD COLUMN IF NOT EXISTS is_active BOOLEAN NOT NULL DEFAULT true;

-- 2. FUNCIÓN AUXILIAR SEGURA DE ROL (FAIL-CLOSED, SIN user_metadata)
-- Verifica exclusivamente public.profiles y exige que la cuenta esté activa.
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

-- 3. ENDURECER TRIGGER DE ALTA DE USUARIOS (handle_new_user)
-- Ignora cualquier 'role' enviado en raw_user_meta_data para impedir escalada
-- de privilegios vía auth.signUp() público. Las cuentas nuevas nacen inactivas
-- y con rol mínimo ('cajero') hasta que un Admin las active por RPC.
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_username TEXT;
    v_full_name TEXT;
    v_role_udt TEXT;
BEGIN
    v_username := lower(regexp_replace(
        COALESCE(NEW.raw_user_meta_data->>'username', split_part(COALESCE(NEW.email, ''), '@', 1)),
        '[^a-zA-Z0-9._-]',
        '',
        'g'
    ));
    IF char_length(v_username) < 3 THEN
        v_username := 'op_' || substr(replace(NEW.id::text, '-', ''), 1, 8);
    ELSE
        v_username := left(v_username, 40);
    END IF;

    v_full_name := left(
        COALESCE(NULLIF(TRIM(NEW.raw_user_meta_data->>'full_name'), ''), 'Operador'),
        120
    );

    v_role_udt := (
        SELECT c.udt_name
        FROM information_schema.columns c
        WHERE c.table_schema = 'public'
          AND c.table_name = 'profiles'
          AND c.column_name = 'role'
        LIMIT 1
    );

    IF v_role_udt = 'user_role' THEN
        EXECUTE '
            INSERT INTO public.profiles (id, username, full_name, role, is_active)
            VALUES ($1, $2, $3, ''cajero''::public.user_role, false)
            ON CONFLICT (id) DO NOTHING
        ' USING NEW.id, v_username, v_full_name;
    ELSE
        INSERT INTO public.profiles (id, username, full_name, role, is_active)
        VALUES (NEW.id, v_username, v_full_name, 'cajero', false)
        ON CONFLICT (id) DO NOTHING;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
    AFTER INSERT ON auth.users
    FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- 4. POLÍTICAS RLS ESTRICTAS EN public.profiles (SIN user_metadata NI MUTACIÓN DIRECTA)
-- Toda modificación de perfiles debe pasar por rpc_manage_employee_profile (con auditoría).
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "profiles_select_own" ON public.profiles;
DROP POLICY IF EXISTS "profiles_admin_all" ON public.profiles;
DROP POLICY IF EXISTS "profiles_select_own_or_admin" ON public.profiles;

CREATE POLICY "profiles_select_own_or_admin" ON public.profiles
    FOR SELECT TO authenticated
    USING (id = auth.uid() OR public.get_my_role() = 'admin');

-- 5. TABLA SINGLETON DE CONFIGURACIÓN DEL LOCAL CON RESTRICCIONES DE LONGITUD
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

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'business_settings_business_name_len') THEN
        ALTER TABLE public.business_settings
            ADD CONSTRAINT business_settings_business_name_len
            CHECK (char_length(TRIM(business_name)) BETWEEN 1 AND 120);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'business_settings_address_len') THEN
        ALTER TABLE public.business_settings
            ADD CONSTRAINT business_settings_address_len
            CHECK (char_length(COALESCE(address, '')) <= 200);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'business_settings_phone_len') THEN
        ALTER TABLE public.business_settings
            ADD CONSTRAINT business_settings_phone_len
            CHECK (char_length(COALESCE(phone, '')) <= 40);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'business_settings_cuit_len') THEN
        ALTER TABLE public.business_settings
            ADD CONSTRAINT business_settings_cuit_len
            CHECK (char_length(COALESCE(cuit, '')) <= 20);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'business_settings_payment_alias_len') THEN
        ALTER TABLE public.business_settings
            ADD CONSTRAINT business_settings_payment_alias_len
            CHECK (char_length(COALESCE(payment_alias, '')) <= 100);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'business_settings_receipt_footer_len') THEN
        ALTER TABLE public.business_settings
            ADD CONSTRAINT business_settings_receipt_footer_len
            CHECK (char_length(COALESCE(receipt_footer, '')) <= 300);
    END IF;
END $$;

INSERT INTO public.business_settings (id, business_name)
VALUES (1, 'Mi Carnicería')
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.business_settings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "business_settings_read_auth" ON public.business_settings;
CREATE POLICY "business_settings_read_auth" ON public.business_settings
    FOR SELECT TO authenticated
    USING (public.get_my_role() IS NOT NULL);

DROP POLICY IF EXISTS "business_settings_write_admin" ON public.business_settings;
CREATE POLICY "business_settings_write_admin" ON public.business_settings
    FOR ALL TO authenticated
    USING (public.get_my_role() = 'admin')
    WITH CHECK (public.get_my_role() = 'admin');

-- Auditoría automática ante cambios en configuración crítica del comercio (ej. payment_alias)
CREATE OR REPLACE FUNCTION public.audit_business_settings_change()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        auth.uid(),
        'UPDATE_BUSINESS_SETTINGS',
        'business_settings',
        NULL,
        jsonb_build_object(
            'settingsId', NEW.id,
            'businessName', NEW.business_name,
            'previousPaymentAlias', OLD.payment_alias,
            'newPaymentAlias', NEW.payment_alias,
            'scaleMode', NEW.scale_mode,
            'scalePrefix', NEW.scale_prefix
        )
    );
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_business_settings ON public.business_settings;
CREATE TRIGGER trg_audit_business_settings
    AFTER UPDATE ON public.business_settings
    FOR EACH ROW EXECUTE FUNCTION public.audit_business_settings_change();

-- 6. RPC ENDURECIDO PARA ADMINISTRAR EMPLEADOS (SOLO ADMIN ACTIVO)
-- Eliminar firma anterior de 4 argumentos para evitar ambigüedad de sobrecarga
DROP FUNCTION IF EXISTS public.rpc_manage_employee_profile(UUID, TEXT, BOOLEAN, TEXT);

CREATE OR REPLACE FUNCTION public.rpc_manage_employee_profile(
    p_user_id UUID,
    p_role TEXT DEFAULT NULL,
    p_is_active BOOLEAN DEFAULT NULL,
    p_full_name TEXT DEFAULT NULL,
    p_username TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller_id UUID := auth.uid();
    v_caller_role TEXT := public.get_my_role();
    v_current RECORD;
    v_updated RECORD;
    v_next_role TEXT;
    v_next_active BOOLEAN;
    v_next_full_name TEXT;
    v_next_username TEXT;
    v_other_active_admins INTEGER;
    v_role_udt TEXT;
    v_row RECORD;
    v_found BOOLEAN := FALSE;
BEGIN
    IF v_caller_id IS NULL OR v_caller_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador activo puede gestionar empleados y roles.' USING ERRCODE = '42501';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'El identificador de usuario es obligatorio.' USING ERRCODE = '22023';
    END IF;

    IF p_role IS NOT NULL AND p_role NOT IN ('admin', 'cajero', 'stock') THEN
        RAISE EXCEPTION 'Rol inválido: %. Debe ser admin, cajero o stock.', p_role USING ERRCODE = '20081';
    END IF;

    IF p_full_name IS NOT NULL AND char_length(TRIM(p_full_name)) > 120 THEN
        RAISE EXCEPTION 'El nombre completo supera el máximo permitido (120 caracteres).' USING ERRCODE = '22001';
    END IF;

    IF p_username IS NOT NULL THEN
        v_next_username := lower(TRIM(p_username));
        IF v_next_username !~ '^[a-z0-9._-]{3,40}$' THEN
            RAISE EXCEPTION 'El nombre de usuario debe tener entre 3 y 40 caracteres válidos (a-z, 0-9, ., _, -).' USING ERRCODE = '22023';
        END IF;
    END IF;

    IF p_user_id = v_caller_id AND p_is_active = false THEN
        RAISE EXCEPTION 'No podés desactivar tu propia cuenta de Administrador.' USING ERRCODE = '20080';
    END IF;

    IF p_user_id = v_caller_id AND p_role IS NOT NULL AND p_role <> 'admin' THEN
        RAISE EXCEPTION 'No podés reducir tu propio rol de Administrador.' USING ERRCODE = '20083';
    END IF;

    -- Bloquear fila objetivo para evitar condiciones de carrera sobre el último admin
    FOR v_row IN
        SELECT id, username, full_name, role::text AS role, COALESCE(is_active, false) AS is_active
        FROM public.profiles
        WHERE id = p_user_id
        FOR UPDATE
    LOOP
        v_found := TRUE;
        v_current := v_row;
    END LOOP;

    IF NOT v_found THEN
        RAISE EXCEPTION 'Empleado no encontrado.' USING ERRCODE = '20082';
    END IF;

    v_next_role := COALESCE(p_role, v_current.role);
    v_next_active := COALESCE(p_is_active, v_current.is_active);
    v_next_full_name := COALESCE(NULLIF(TRIM(p_full_name), ''), v_current.full_name);
    v_next_username := COALESCE(v_next_username, v_current.username);

    -- Impedir dejar el sistema sin administradores activos
    IF v_current.role = 'admin' AND v_current.is_active = true
       AND (v_next_role <> 'admin' OR v_next_active = false) THEN
        v_other_active_admins := (
            SELECT COUNT(*)
            FROM public.profiles
            WHERE role::text = 'admin'
              AND COALESCE(is_active, false) = true
              AND id <> p_user_id
        );

        IF v_other_active_admins < 1 THEN
            RAISE EXCEPTION 'Debe permanecer al menos un Administrador activo en el sistema.' USING ERRCODE = '20084';
        END IF;
    END IF;

    -- Compatibilidad segura tanto para profiles.role TEXT como enum user_role
    v_role_udt := (
        SELECT c.udt_name
        FROM information_schema.columns c
        WHERE c.table_schema = 'public'
          AND c.table_name = 'profiles'
          AND c.column_name = 'role'
        LIMIT 1
    );

    IF v_role_udt = 'user_role' THEN
        EXECUTE '
            UPDATE public.profiles
            SET role = $1::public.user_role,
                is_active = $2,
                full_name = $3,
                username = $4,
                updated_at = TIMEZONE(''utc'', NOW())
            WHERE id = $5
            RETURNING id, username, full_name, role::text AS role, is_active
        ' INTO v_updated
        USING v_next_role, v_next_active, v_next_full_name, v_next_username, p_user_id;
    ELSE
        UPDATE public.profiles
        SET role = v_next_role,
            is_active = v_next_active,
            full_name = v_next_full_name,
            username = v_next_username,
            updated_at = TIMEZONE('utc', NOW())
        WHERE id = p_user_id
        RETURNING id, username, full_name, role::text AS role, is_active INTO v_updated;
    END IF;

    -- Sincronizar rol en raw_app_meta_data (inmutable por el cliente) y gestionar baneo/revocación
    UPDATE auth.users
    SET raw_app_meta_data = COALESCE(raw_app_meta_data, '{}'::jsonb)
            || jsonb_build_object('role', v_updated.role, 'is_active', v_updated.is_active),
        banned_until = CASE
            WHEN v_updated.is_active = false THEN 'infinity'::timestamptz
            ELSE NULL
        END
    WHERE id = p_user_id;

    -- Revocar sesiones activas inmediatamente al desactivar la cuenta
    IF v_updated.is_active = false THEN
        BEGIN
            DELETE FROM auth.sessions WHERE user_id = p_user_id;
        EXCEPTION
            WHEN undefined_table OR insufficient_privilege THEN
                NULL;
        END;
    END IF;

    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_caller_id,
        'MANAGE_EMPLOYEE',
        'profiles',
        p_user_id,
        jsonb_build_object(
            'previousRole', v_current.role,
            'role', v_updated.role,
            'previousIsActive', v_current.is_active,
            'isActive', v_updated.is_active,
            'fullName', v_updated.full_name,
            'username', v_updated.username
        )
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

REVOKE ALL ON FUNCTION public.rpc_manage_employee_profile(UUID, TEXT, BOOLEAN, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_manage_employee_profile(UUID, TEXT, BOOLEAN, TEXT, TEXT) TO authenticated, service_role;

-- 7. RPC SEGURO PARA ELIMINAR CUENTA DE EMPLEADO (SOLO ADMIN, CON AUDITORÍA)
CREATE OR REPLACE FUNCTION public.rpc_delete_employee(
    p_user_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller_id UUID := auth.uid();
    v_caller_role TEXT := public.get_my_role();
    v_target RECORD;
    v_found BOOLEAN := FALSE;
    v_other_active_admins INTEGER := 0;
BEGIN
    IF v_caller_id IS NULL OR v_caller_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'Solo un Administrador puede eliminar cuentas de trabajadores.' USING ERRCODE = '42501';
    END IF;

    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'Identificador de usuario inválido.' USING ERRCODE = '20085';
    END IF;

    IF p_user_id = v_caller_id THEN
        RAISE EXCEPTION 'No podés eliminar tu propia cuenta de Administrador.' USING ERRCODE = '20086';
    END IF;

    -- Bloquear fila del trabajador objetivo
    SELECT id, username, full_name, role::text AS role, COALESCE(is_active, false) AS is_active
    INTO v_target
    FROM public.profiles
    WHERE id = p_user_id
    FOR UPDATE;

    IF FOUND THEN
        v_found := TRUE;
    END IF;

    IF NOT v_found THEN
        RAISE EXCEPTION 'Usuario trabajador no encontrado.' USING ERRCODE = '20082';
    END IF;

    -- Impedir dejar el sistema sin administradores activos
    IF v_target.role = 'admin' AND v_target.is_active = true THEN
        v_other_active_admins := (
            SELECT COUNT(*)
            FROM public.profiles
            WHERE role::text = 'admin'
              AND COALESCE(is_active, false) = true
              AND id <> p_user_id
        );

        IF v_other_active_admins < 1 THEN
            RAISE EXCEPTION 'Debe permanecer al menos un Administrador activo en el sistema.' USING ERRCODE = '20084';
        END IF;
    END IF;

    -- Registrar asiento inmutable de auditoría antes de borrar
    INSERT INTO public.audit_logs (user_id, action, entity_name, entity_id, details)
    VALUES (
        v_caller_id,
        'DELETE_EMPLOYEE',
        'profiles',
        p_user_id,
        jsonb_build_object(
            'username', v_target.username,
            'fullName', v_target.full_name,
            'role', v_target.role
        )
    );

    -- Revocar sesiones activas inmediatamente
    BEGIN
        DELETE FROM auth.sessions WHERE user_id = p_user_id;
    EXCEPTION
        WHEN undefined_table OR insufficient_privilege THEN
            NULL;
    END;

    -- Eliminar perfil y cuenta en Supabase Auth (libera email/usuario para futuros ingresos)
    DELETE FROM public.profiles WHERE id = p_user_id;

    BEGIN
        DELETE FROM auth.users WHERE id = p_user_id;
    EXCEPTION
        WHEN insufficient_privilege THEN
            -- Si el entorno restringe DELETE en auth.users, bloquear indefinidamente el acceso
            UPDATE auth.users
            SET banned_until = 'infinity'::timestamptz
            WHERE id = p_user_id;
    END;

    RETURN jsonb_build_object(
        'deleted', true,
        'id', p_user_id,
        'username', v_target.username,
        'fullName', v_target.full_name
    );
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_delete_employee(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_delete_employee(UUID) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
