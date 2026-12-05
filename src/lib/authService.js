import { createEphemeralSupabaseClient, isSupabaseConfigured, supabase } from "./supabase.js";
import { AuthError, parseDatabaseError } from "./validation.js";

const VALID_ROLES = new Set(["admin", "cajero", "stock"]);
const USERNAME_REGEX = /^[a-z0-9._-]{3,40}$/;
const MIN_PASSWORD_LENGTH = 8;

function formatRoleLabel(rawRole) {
  if (rawRole === "admin") return "Administrador";
  if (rawRole === "stock") return "Encargado de Stock";
  return "Cajero";
}

// Memoria volátil de sesión para evitar almacenar credenciales y tokens en localStorage
let activeSessionMemory = null;

/**
 * Servicio de Autenticación y Autorización de Nivel Profesional
 * Integrado estrictamente con Supabase Auth (Servidor / Base de datos)
 * Sin contraseñas hardcodeadas ni backdoors inseguros.
 */
export const authService = {
  /**
   * Obtiene la sesión actual directamente desde Supabase Auth (servidor/JWT)
   * @param {{ forceRefresh?: boolean }} [options]
   */
  async getCurrentSession({ forceRefresh = false } = {}) {
    if (!forceRefresh && activeSessionMemory) return activeSessionMemory;

    if (isSupabaseConfigured && supabase) {
      try {
        const { data: { session }, error } = await supabase.auth.getSession();
        if (error) throw error;
        if (session?.user) {
          // Obtener perfil y estado activo exclusivamente desde public.profiles (nunca desde user_metadata)
          const { data: profile, error: profileError } = await supabase
            .from("profiles")
            .select("id, username, full_name, role, is_active")
            .eq("id", session.user.id)
            .single();

          if (profileError) {
            const msg = String(profileError.message || "").toLowerCase();
            const isOfflineOrNetwork =
              (typeof navigator !== "undefined" && navigator.onLine === false) ||
              !profileError.code ||
              msg.includes("failed to fetch") ||
              msg.includes("network") ||
              msg.includes("timeout") ||
              msg.includes("load failed");

            if (isOfflineOrNetwork) {
              // Nunca expulsar al operador por un corte temporal de internet
              if (activeSessionMemory && activeSessionMemory.id === session.user.id) {
                return activeSessionMemory;
              }
              throw profileError;
            }

            activeSessionMemory = null;
            await supabase.auth.signOut();
            return null;
          }

          if (!profile || profile.is_active !== true || !VALID_ROLES.has(profile.role)) {
            activeSessionMemory = null;
            await supabase.auth.signOut();
            return null;
          }

          activeSessionMemory = {
            id: session.user.id,
            email: session.user.email,
            username: profile.username || session.user.email.split("@")[0],
            fullName: profile.full_name || "Operador",
            role: formatRoleLabel(profile.role),
            rawRole: profile.role,
            loginAt: new Date().toISOString(),
          };
          return activeSessionMemory;
        }
      } catch (err) {
        console.warn("Fallo al recuperar sesión de Supabase Auth:", err);
      }
    }

    return null;
  },

  /**
   * Inicio de Sesión seguro mediante el backend de Supabase Auth
   */
  async signIn({ identifier, password }) {
    const idClean = (identifier || "").trim();
    const passClean = (password || "").trim();

    if (!idClean) {
      throw new AuthError("Por favor ingresá tu usuario o correo electrónico.");
    }
    if (!passClean) {
      throw new AuthError("Por favor ingresá tu contraseña.");
    }

    if (!isSupabaseConfigured || !supabase) {
      throw new AuthError(
        "El servidor de autenticación (Supabase) no está configurado. Verificá las credenciales en .env."
      );
    }

    // Normalizar email: si ingresan usuario simple, se normaliza con el dominio del comercio
    const email = idClean.includes("@") ? idClean : `${idClean.toLowerCase()}@carniceria.com`;

    const { data, error } = await supabase.auth.signInWithPassword({
      email,
      password: passClean,
    });

    if (error) {
      // Mensajes de error claros sin filtrar información interna
      if (error.message?.includes("Invalid login credentials")) {
        throw new AuthError("Usuario o contraseña incorrectos.");
      }
      throw new AuthError(parseDatabaseError(error));
    }

    if (!data?.user) {
      throw new AuthError("No se pudo iniciar sesión. Verificá tus credenciales.");
    }

    // Consultar el perfil y estado activo exclusivamente desde public.profiles (fail-closed)
    const { data: profile, error: profileError } = await supabase
      .from("profiles")
      .select("id, username, full_name, role, is_active")
      .eq("id", data.user.id)
      .single();

    if (profileError || !profile || profile.is_active !== true) {
      await supabase.auth.signOut();
      throw new AuthError("Tu cuenta está desactivada o pendiente de activación por el Administrador.");
    }

    if (!VALID_ROLES.has(profile.role)) {
      await supabase.auth.signOut();
      throw new AuthError("Tu cuenta no tiene un rol válido asignado. Contactá al Administrador.");
    }

    const rawRole = profile.role;
    activeSessionMemory = {
      id: data.user.id,
      email: data.user.email,
      username: profile.username || idClean,
      fullName: profile.full_name || "Operador",
      role: formatRoleLabel(rawRole),
      rawRole,
      loginAt: new Date().toISOString(),
    };

    return activeSessionMemory;
  },

  /**
   * Cierre de Sesión Seguro en el servidor e invalidación de memoria y storage de tokens
   */
  async signOut() {
    activeSessionMemory = null;
    if (isSupabaseConfigured && supabase) {
      try {
        await supabase.auth.signOut();
      } catch (err) {
        console.warn("Error al cerrar sesión en Supabase:", err);
      }
    }
    if (typeof window !== "undefined") {
      for (const store of [window.sessionStorage, window.localStorage]) {
        try {
          if (!store) continue;
          const keysToRemove = [];
          for (let i = 0; i < store.length; i++) {
            const k = store.key(i);
            if (k && (k.startsWith("sb-") || k.includes("supabase.auth"))) {
              keysToRemove.push(k);
            }
          }
          keysToRemove.forEach((k) => store.removeItem(k));
        } catch {
          // Ignorar errores de acceso a storage
        }
      }
    }
  },

  /**
   * Listado de empleados registrados en public.profiles (Solo Admin)
   */
  async listEmployees() {
    if (!isSupabaseConfigured || !supabase) return [];
    const { data, error } = await supabase
      .from("profiles")
      .select("id, username, full_name, role, is_active, created_at")
      .order("created_at", { ascending: true });
    if (error) throw new AuthError(parseDatabaseError(error));
    return (data || []).map((p) => ({
      id: p.id,
      username: p.username || "operador",
      fullName: p.full_name || "Operador",
      role: p.role || "cajero",
      isActive: p.is_active !== false,
      createdAt: p.created_at,
    }));
  },

  /**
   * Registro de Nuevo Usuario / Empleado sin cerrar la sesión del Admin
   */
  async createEmployee({ email, password, username, fullName, role = "cajero" }) {
    if (!isSupabaseConfigured || !supabase) {
      throw new AuthError("El backend Supabase no está configurado.");
    }

    const cleanUsername = (username || "").trim().toLowerCase().replace(/[^a-z0-9._-]/g, "");
    if (!USERNAME_REGEX.test(cleanUsername)) {
      throw new AuthError("El nombre de usuario debe tener entre 3 y 40 caracteres válidos (letras, números, ., _, -).");
    }
    const cleanFullName = (fullName || cleanUsername).trim();
    if (!cleanFullName || cleanFullName.length > 120) {
      throw new AuthError("El nombre completo es obligatorio y no puede superar los 120 caracteres.");
    }
    if (!password || password.trim().length < MIN_PASSWORD_LENGTH) {
      throw new AuthError(`La contraseña debe tener al menos ${MIN_PASSWORD_LENGTH} caracteres.`);
    }
    if (!VALID_ROLES.has(role)) {
      throw new AuthError("Rol inválido. Debe ser admin, cajero o stock.");
    }

    const finalEmail = email?.trim()
      ? email.trim().toLowerCase()
      : `${cleanUsername}@carniceria.com`;

    // El trigger handle_new_user crea la cuenta inactiva con rol mínimo ('cajero');
    // luego el Administrador activo asigna el rol y la activa mediante RPC auditada.
    const ephemeral = createEphemeralSupabaseClient();
    const { data, error } = await ephemeral.auth.signUp({
      email: finalEmail,
      password: password.trim(),
      options: {
        data: {
          username: cleanUsername,
          full_name: cleanFullName,
        },
      },
    });

    if (error) throw new AuthError(parseDatabaseError(error));
    if (!data?.user?.id) {
      throw new AuthError("No se pudo crear la cuenta de autenticación del empleado.");
    }

    const managed = await authService.updateEmployee({
      userId: data.user.id,
      role,
      isActive: true,
      fullName: cleanFullName,
      username: cleanUsername,
    });

    return {
      id: managed.id,
      email: finalEmail,
      username: managed.username,
      fullName: managed.fullName,
      role: managed.role,
      isActive: managed.isActive,
    };
  },

  /**
   * Actualizar rol, estado activo/inactivo o datos de un empleado exclusivamente vía RPC auditada (Solo Admin)
   */
  async updateEmployee({ userId, role, isActive, fullName, username }) {
    if (!isSupabaseConfigured || !supabase) {
      throw new AuthError("El backend Supabase no está configurado.");
    }
    if (!userId) {
      throw new AuthError("Identificador de empleado inválido.");
    }
    if (role != null && !VALID_ROLES.has(role)) {
      throw new AuthError("Rol inválido. Debe ser admin, cajero o stock.");
    }
    if (fullName != null && fullName.trim().length > 120) {
      throw new AuthError("El nombre completo no puede superar los 120 caracteres.");
    }
    if (username != null && !USERNAME_REGEX.test(username.trim().toLowerCase())) {
      throw new AuthError("Nombre de usuario inválido (3-40 caracteres: a-z, 0-9, ., _, -).");
    }

    const { data, error } = await supabase.rpc("rpc_manage_employee_profile", {
      p_user_id: userId,
      p_role: role ?? null,
      p_is_active: typeof isActive === "boolean" ? isActive : null,
      p_full_name: fullName != null ? fullName.trim() : null,
      p_username: username != null ? username.trim().toLowerCase() : null,
    });

    if (error) {
      const knownCodes = new Set(["42501", "20080", "20081", "20082", "20083", "20084", "22001", "22023"]);
      if (knownCodes.has(error.code)) {
        throw new AuthError(error.message);
      }
      throw new AuthError(parseDatabaseError(error));
    }

    if (!data) {
      throw new AuthError("No se recibió confirmación al actualizar el perfil del empleado.");
    }

    return data;
  },

  /**
   * Eliminar permanentemente la cuenta de un trabajador vía RPC auditada (Solo Admin)
   */
  async deleteEmployee(userId) {
    if (!isSupabaseConfigured || !supabase) {
      throw new AuthError("El backend Supabase no está configurado.");
    }
    if (!userId) {
      throw new AuthError("Identificador de empleado inválido.");
    }

    const { data, error } = await supabase.rpc("rpc_delete_employee", {
      p_user_id: userId,
    });

    if (error) {
      if (error.code === "PGRST202" || error.message?.includes("Could not find the function")) {
        throw new AuthError(
          "Falta ejecutar el script SQL actualizado (supabase/settings_and_users.sql) para habilitar el borrado de usuarios."
        );
      }
      const knownCodes = new Set(["42501", "20082", "20084", "20085", "20086"]);
      if (knownCodes.has(error.code)) {
        throw new AuthError(error.message);
      }
      throw new AuthError(parseDatabaseError(error));
    }

    return data;
  },

  /**
   * Suscripción a eventos de autenticación y refresco automático de tokens JWT
   */
  onAuthStateChange(callback) {
    if (!isSupabaseConfigured || !supabase) return () => {};
    try {
      const { data: { subscription } } = supabase.auth.onAuthStateChange(async (event, session) => {
        if (event === "SIGNED_OUT") {
          activeSessionMemory = null;
          callback(null);
        } else if (event === "SIGNED_IN" || event === "TOKEN_REFRESHED") {
          if (session?.user) {
            activeSessionMemory = null;
            const profile = await authService.getCurrentSession();
            callback(profile);
          }
        }
      });
      return () => subscription?.unsubscribe();
    } catch {
      return () => {};
    }
  },

  /**
   * Validador de Autorización y Permisos por Rol (fail-closed, basado estrictamente en rawRole)
   * @param {object|null} user
   * @param {string|string[]} requiredRoles
   */
  hasPermission(user, requiredRoles) {
    const rawRole = user?.rawRole;
    if (!rawRole || !VALID_ROLES.has(rawRole)) return false;
    if (rawRole === "admin") return true;
    if (Array.isArray(requiredRoles)) {
      return requiredRoles.includes(rawRole);
    }
    return rawRole === requiredRoles;
  },
};
