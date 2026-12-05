import { useEffect, useState } from "react";
import {
  CheckCircle,
  CircleNotch,
  FloppyDisk,
  Scales,
  Storefront,
  Trash,
  UserPlus,
  UsersThree,
  WarningCircle,
} from "@phosphor-icons/react";
import Modal from "../ui/Modal.jsx";
import { useStore } from "../../lib/store.jsx";
import { authService } from "../../lib/authService.js";

const ROLE_OPTIONS = [
  { value: "cajero", label: "Cajero (Mostrador y Clientes)" },
  { value: "stock", label: "Stock (Mostrador e Inventario)" },
  { value: "admin", label: "Administrador (Acceso Total)" },
];

export default function SettingsModal({ currentUser, onClose }) {
  const { businessSettings, saveBusinessSettings, isSupabaseConfigured, notify } = useStore();
  const [tab, setTab] = useState("business"); // "business" | "users"

  // Estado formulario Datos del Local y Balanza
  const [form, setForm] = useState(() => ({
    businessName: businessSettings?.businessName || "Mi Carnicería",
    address: businessSettings?.address || "",
    phone: businessSettings?.phone || "",
    cuit: businessSettings?.cuit || "",
    paymentAlias: businessSettings?.paymentAlias || "",
    receiptFooter:
      businessSettings?.receiptFooter ||
      "Comprobante interno no válido como factura. ¡Gracias por su compra!",
    scaleMode: businessSettings?.scaleMode || "weight",
    scalePrefix: businessSettings?.scalePrefix || "20",
    cashDiscountPct: Number(businessSettings?.cashDiscountPct || 0),
    cardSurchargePct: Number(businessSettings?.cardSurchargePct || 0),
  }));
  const [savingBiz, setSavingBiz] = useState(false);

  // Estado Gestión de Usuarios / Empleados
  const [employees, setEmployees] = useState([]);
  const [loadingUsers, setLoadingUsers] = useState(false);
  const [deletingUserId, setDeletingUserId] = useState(null);
  const [userError, setUserError] = useState("");
  const [creatingUser, setCreatingUser] = useState(false);
  const [newUser, setNewUser] = useState({
    username: "",
    fullName: "",
    password: "",
    role: "cajero",
  });

  const loadEmployees = async () => {
    if (!isSupabaseConfigured) return;
    setLoadingUsers(true);
    setUserError("");
    try {
      const list = await authService.listEmployees();
      setEmployees(list);
    } catch (err) {
      setUserError(err.message || "No se pudo cargar la lista de empleados.");
    } finally {
      setLoadingUsers(false);
    }
  };

  useEffect(() => {
    if (tab === "users") {
      loadEmployees();
    }
  }, [tab]);

  const handleSaveBusiness = async (e) => {
    e.preventDefault();
    if (!form.businessName.trim()) {
      notify("El nombre de la carnicería es obligatorio.");
      return;
    }
    setSavingBiz(true);
    try {
      await saveBusinessSettings(form);
    } catch (err) {
      notify(err?.message || "No se pudo guardar la configuración.");
    } finally {
      setSavingBiz(false);
    }
  };

  const handleCreateEmployee = async (e) => {
    e.preventDefault();
    setUserError("");
    setCreatingUser(true);
    try {
      const created = await authService.createEmployee(newUser);
      notify(`Usuario "${created.username}" creado correctamente.`);
      setNewUser({ username: "", fullName: "", password: "", role: "cajero" });
      await loadEmployees();
    } catch (err) {
      setUserError(err.message || "Error al crear empleado.");
    } finally {
      setCreatingUser(false);
    }
  };

  const handleRoleChange = async (emp, nextRole) => {
    setUserError("");
    try {
      await authService.updateEmployee({ userId: emp.id, role: nextRole });
      setEmployees((prev) => prev.map((x) => (x.id === emp.id ? { ...x, role: nextRole } : x)));
      notify(`Rol de ${emp.username} actualizado a ${nextRole}.`);
    } catch (err) {
      setUserError(err.message || "No se pudo cambiar el rol.");
    }
  };

  const handleToggleActive = async (emp) => {
    if (emp.id === currentUser?.id) {
      setUserError("No podés desactivar tu propia cuenta de Administrador.");
      return;
    }
    setUserError("");
    try {
      const nextActive = !emp.isActive;
      await authService.updateEmployee({ userId: emp.id, isActive: nextActive });
      setEmployees((prev) => prev.map((x) => (x.id === emp.id ? { ...x, isActive: nextActive } : x)));
      notify(nextActive ? `Cuenta ${emp.username} reactivada.` : `Cuenta ${emp.username} desactivada.`);
    } catch (err) {
      setUserError(err.message || "No se pudo actualizar el estado del empleado.");
    }
  };

  const handleDeleteEmployee = async (emp) => {
    if (emp.id === currentUser?.id) {
      setUserError("No podés eliminar tu propia cuenta de Administrador.");
      return;
    }
    const confirmed = window.confirm(
      `¿Eliminar permanentemente la cuenta de "${emp.fullName}" (@${emp.username})?\n\nEsta acción borra su acceso al sistema y queda registrada en la auditoría. Las ventas históricas no se pierden.`
    );
    if (!confirmed) return;

    setUserError("");
    setDeletingUserId(emp.id);
    try {
      await authService.deleteEmployee(emp.id);
      setEmployees((prev) => prev.filter((x) => x.id !== emp.id));
      notify(`Cuenta @${emp.username} eliminada permanentemente.`);
    } catch (err) {
      setUserError(err.message || "No se pudo eliminar la cuenta del trabajador.");
    } finally {
      setDeletingUserId(null);
    }
  };

  return (
    <Modal title="Configuración del Comercio" onClose={onClose} size="lg">
      <div className="space-y-5">
        {/* Navegación interna */}
        <div className="grid grid-cols-2 gap-2 rounded-2xl bg-zinc-100 p-1 dark:bg-zinc-800">
          <button
            type="button"
            onClick={() => setTab("business")}
            className={`flex items-center justify-center gap-2 rounded-xl py-2.5 text-xs font-bold transition ${
              tab === "business"
                ? "bg-white text-zinc-950 shadow-sm dark:bg-zinc-900 dark:text-zinc-50"
                : "text-zinc-600 hover:text-zinc-950 dark:text-zinc-400 dark:hover:text-zinc-100"
            }`}
          >
            <Storefront size={18} weight="bold" />
            Local y Balanza
          </button>
          <button
            type="button"
            onClick={() => setTab("users")}
            className={`flex items-center justify-center gap-2 rounded-xl py-2.5 text-xs font-bold transition ${
              tab === "users"
                ? "bg-white text-zinc-950 shadow-sm dark:bg-zinc-900 dark:text-zinc-50"
                : "text-zinc-600 hover:text-zinc-950 dark:text-zinc-400 dark:hover:text-zinc-100"
            }`}
          >
            <UsersThree size={18} weight="bold" />
            Usuarios y Roles
          </button>
        </div>

        {tab === "business" ? (
          <form onSubmit={handleSaveBusiness} className="space-y-4">
            <div className="grid gap-3 sm:grid-cols-2">
              <div className="sm:col-span-2">
                <label className="label text-xs" htmlFor="biz-name">
                  Nombre de la Carnicería (aparece en tickets y WhatsApp)
                </label>
                <input
                  id="biz-name"
                  className="field"
                  value={form.businessName}
                  onChange={(e) => setForm({ ...form, businessName: e.target.value })}
                  placeholder="Ej: Carnicería Don Pepe"
                  maxLength={120}
                  required
                />
              </div>

              <div>
                <label className="label text-xs" htmlFor="biz-address">
                  Dirección del local
                </label>
                <input
                  id="biz-address"
                  className="field"
                  value={form.address}
                  onChange={(e) => setForm({ ...form, address: e.target.value })}
                  placeholder="Ej: Av. Mate de Luna 1450"
                  maxLength={200}
                />
              </div>

              <div>
                <label className="label text-xs" htmlFor="biz-phone">
                  Teléfono / WhatsApp del local
                </label>
                <input
                  id="biz-phone"
                  className="field font-mono"
                  value={form.phone}
                  onChange={(e) => setForm({ ...form, phone: e.target.value })}
                  placeholder="Ej: 381 555-1234"
                  maxLength={40}
                />
              </div>

              <div>
                <label className="label text-xs" htmlFor="biz-cuit">
                  CUIT (opcional en comprobante interno)
                </label>
                <input
                  id="biz-cuit"
                  className="field font-mono"
                  value={form.cuit}
                  onChange={(e) => setForm({ ...form, cuit: e.target.value })}
                  placeholder="Ej: 20-35123456-7"
                  maxLength={20}
                />
              </div>

              <div>
                <label className="label text-xs" htmlFor="biz-alias">
                  Alias / CBU para transferencias (WhatsApp)
                </label>
                <input
                  id="biz-alias"
                  className="field font-mono"
                  value={form.paymentAlias}
                  onChange={(e) => setForm({ ...form, paymentAlias: e.target.value })}
                  placeholder="Ej: carniceria.donpepe.mp"
                  maxLength={100}
                />
              </div>

              <div className="sm:col-span-2">
                <label className="label text-xs" htmlFor="biz-footer">
                  Pie de ticket interno
                </label>
                <input
                  id="biz-footer"
                  className="field text-sm"
                  value={form.receiptFooter}
                  onChange={(e) => setForm({ ...form, receiptFooter: e.target.value })}
                  placeholder="Comprobante interno no válido como factura. ¡Gracias por su compra!"
                  maxLength={300}
                />
              </div>
            </div>

            {/* Configuración de Balanza Comercial EAN-13 */}
            <div className="rounded-2xl border border-zinc-200 bg-zinc-50 p-4 space-y-3 dark:border-zinc-800 dark:bg-zinc-900/60">
              <div className="flex items-center gap-2 text-xs font-extrabold uppercase tracking-wider text-zinc-700 dark:text-zinc-300">
                <Scales size={18} weight="bold" className="text-accent-600 dark:text-accent-400" />
                Configuración de Balanza Comercial (Systel / Kretz / Moretti)
              </div>
              <div className="grid gap-3 sm:grid-cols-2">
                <div>
                  <label className="label text-xs" htmlFor="scale-mode">
                    Tipo de etiqueta que imprime tu balanza
                  </label>
                  <select
                    id="scale-mode"
                    className="field h-11 text-sm"
                    value={form.scaleMode}
                    onChange={(e) => setForm({ ...form, scaleMode: e.target.value })}
                  >
                    <option value="weight">Por Peso (gramos — Recomendado)</option>
                    <option value="price">Por Importe ($ total en etiqueta)</option>
                  </select>
                </div>
                <div>
                  <label className="label text-xs" htmlFor="scale-prefix">
                    Prefijo EAN-13 de balanza
                  </label>
                  <select
                    id="scale-prefix"
                    className="field h-11 font-mono text-sm"
                    value={form.scalePrefix}
                    onChange={(e) => setForm({ ...form, scalePrefix: e.target.value })}
                  >
                    <option value="20">20 (Estándar Argentina)</option>
                    <option value="21">21 (Alternativo)</option>
                    <option value="22">22 (Alternativo)</option>
                  </select>
                </div>
              </div>
            </div>

            {/* Descuentos y Recargos Automáticos */}
            <div className="rounded-2xl border border-zinc-200 bg-zinc-50 p-4 space-y-3 dark:border-zinc-800 dark:bg-zinc-900/60">
              <div className="text-xs font-extrabold uppercase tracking-wider text-zinc-700 dark:text-zinc-300">
                Descuentos y Recargos en Mostrador
              </div>
              <div className="grid gap-3 sm:grid-cols-2">
                <div>
                  <label className="label text-xs" htmlFor="cash-discount-pct">
                    Descuento pago en Efectivo (%)
                  </label>
                  <input
                    id="cash-discount-pct"
                    type="number"
                    min="0"
                    max="50"
                    step="0.5"
                    className="field h-11 font-mono text-sm font-bold"
                    value={form.cashDiscountPct}
                    onChange={(e) => setForm({ ...form, cashDiscountPct: Math.min(50, Math.max(0, Number(e.target.value) || 0)) })}
                  />
                </div>
                <div>
                  <label className="label text-xs" htmlFor="card-surcharge-pct">
                    Recargo pago con Tarjeta (%)
                  </label>
                  <input
                    id="card-surcharge-pct"
                    type="number"
                    min="0"
                    max="50"
                    step="0.5"
                    className="field h-11 font-mono text-sm font-bold"
                    value={form.cardSurchargePct}
                    onChange={(e) => setForm({ ...form, cardSurchargePct: Math.min(50, Math.max(0, Number(e.target.value) || 0)) })}
                  />
                </div>
              </div>
            </div>

            <div className="flex gap-3 pt-2">
              <button
                type="submit"
                disabled={savingBiz}
                className="btn-primary h-12 flex-1 font-bold flex items-center justify-center gap-2"
              >
                {savingBiz ? (
                  <CircleNotch size={18} className="animate-spin" />
                ) : (
                  <FloppyDisk size={18} weight="bold" />
                )}
                <span>Guardar configuración</span>
              </button>
              <button type="button" onClick={onClose} className="btn-ghost h-12 px-5 text-sm font-bold">
                Cerrar
              </button>
            </div>
          </form>
        ) : (
          <div className="space-y-5">
            {!isSupabaseConfigured && (
              <div className="rounded-xl border border-amber-500/30 bg-amber-50 p-3 text-xs font-semibold text-amber-900 dark:bg-amber-950/30 dark:text-amber-200">
                Conectá tu base de datos Supabase para administrar cuentas de empleados.
              </div>
            )}

            {userError && (
              <div className="flex items-center gap-2 rounded-xl border border-red-500/40 bg-red-50 p-3 text-xs font-bold text-red-900 dark:bg-red-950/40 dark:text-red-200">
                <WarningCircle size={18} weight="fill" className="shrink-0 text-red-600" />
                <span>{userError}</span>
              </div>
            )}

            {/* Alta de nuevo empleado */}
            <form
              onSubmit={handleCreateEmployee}
              className="rounded-2xl border border-zinc-200 bg-zinc-50 p-4 space-y-3 dark:border-zinc-800 dark:bg-zinc-900/60"
            >
              <div className="flex items-center gap-2 text-xs font-extrabold uppercase tracking-wider text-zinc-700 dark:text-zinc-300">
                <UserPlus size={18} weight="bold" className="text-accent-600 dark:text-accent-400" />
                Crear nuevo empleado
              </div>
              <div className="grid gap-3 sm:grid-cols-2">
                <div>
                  <label className="label text-xs" htmlFor="emp-username">
                    Usuario (para iniciar sesión)
                  </label>
                  <input
                    id="emp-username"
                    className="field h-11 text-sm"
                    value={newUser.username}
                    onChange={(e) => setNewUser({ ...newUser, username: e.target.value })}
                    placeholder="Ej: lucas"
                    minLength={3}
                    maxLength={40}
                    autoComplete="username"
                    required
                  />
                </div>
                <div>
                  <label className="label text-xs" htmlFor="emp-fullname">
                    Nombre completo
                  </label>
                  <input
                    id="emp-fullname"
                    className="field h-11 text-sm"
                    value={newUser.fullName}
                    onChange={(e) => setNewUser({ ...newUser, fullName: e.target.value })}
                    placeholder="Ej: Lucas Gómez"
                    maxLength={120}
                    required
                  />
                </div>
                <div>
                  <label className="label text-xs" htmlFor="emp-password">
                    Contraseña (mín. 8 caracteres)
                  </label>
                  <input
                    id="emp-password"
                    type="password"
                    className="field h-11 text-sm"
                    value={newUser.password}
                    onChange={(e) => setNewUser({ ...newUser, password: e.target.value })}
                    placeholder="••••••••"
                    minLength={8}
                    autoComplete="new-password"
                    required
                  />
                </div>
                <div>
                  <label className="label text-xs" htmlFor="emp-role">
                    Rol / Permisos
                  </label>
                  <select
                    id="emp-role"
                    className="field h-11 text-sm"
                    value={newUser.role}
                    onChange={(e) => setNewUser({ ...newUser, role: e.target.value })}
                  >
                    {ROLE_OPTIONS.map((r) => (
                      <option key={r.value} value={r.value}>
                        {r.label}
                      </option>
                    ))}
                  </select>
                </div>
              </div>
              <button
                type="submit"
                disabled={creatingUser || !isSupabaseConfigured}
                className="btn-primary h-11 w-full text-sm font-bold flex items-center justify-center gap-2"
              >
                {creatingUser ? <CircleNotch size={18} className="animate-spin" /> : <UserPlus size={18} weight="bold" />}
                <span>Crear cuenta de empleado</span>
              </button>
            </form>

            {/* Listado de empleados */}
            <div className="space-y-2">
              <p className="text-xs font-bold uppercase tracking-wider text-zinc-600 dark:text-zinc-400">
                Cuentas registradas ({employees.length})
              </p>
              {loadingUsers ? (
                <div className="py-6 text-center text-xs text-zinc-500">Cargando empleados...</div>
              ) : employees.length === 0 ? (
                <div className="rounded-xl border border-dashed border-zinc-300 py-6 text-center text-xs text-zinc-500 dark:border-zinc-700">
                  No se encontraron perfiles cargados.
                </div>
              ) : (
                <ul className="divide-y divide-zinc-200 overflow-hidden rounded-2xl border border-zinc-200 bg-white dark:divide-zinc-800 dark:border-zinc-800 dark:bg-zinc-900">
                  {employees.map((emp) => {
                    const isSelf = emp.id === currentUser?.id;
                    return (
                      <li key={emp.id} className="flex flex-wrap items-center justify-between gap-3 p-3.5 text-sm">
                        <div className="min-w-0">
                          <div className="flex items-center gap-2">
                            <p className="font-bold text-zinc-950 dark:text-zinc-50">{emp.fullName}</p>
                            {isSelf && (
                              <span className="rounded-md bg-accent-400/20 px-1.5 py-0.5 text-[10px] font-bold text-accent-800 dark:text-accent-300">
                                Vos
                              </span>
                            )}
                            {!emp.isActive && (
                              <span className="rounded-md bg-red-500/15 px-1.5 py-0.5 text-[10px] font-bold text-red-700 dark:text-red-300">
                                Desactivado
                              </span>
                            )}
                          </div>
                          <p className="font-mono text-xs text-zinc-500">@{emp.username}</p>
                        </div>

                        <div className="flex items-center gap-2">
                          <select
                            aria-label={`Rol de ${emp.username}`}
                            disabled={isSelf}
                            value={emp.role}
                            onChange={(e) => handleRoleChange(emp, e.target.value)}
                            className="field h-9 py-1 text-xs font-bold"
                          >
                            <option value="cajero">Cajero</option>
                            <option value="stock">Stock</option>
                            <option value="admin">Admin</option>
                          </select>

                          {!isSelf && (
                            <>
                              <button
                                type="button"
                                onClick={() => handleToggleActive(emp)}
                                disabled={deletingUserId === emp.id}
                                className={`h-9 rounded-xl px-3 text-xs font-bold transition active:scale-95 ${
                                  emp.isActive
                                    ? "border border-amber-200 bg-amber-50 text-amber-800 hover:bg-amber-100 dark:border-amber-900/50 dark:bg-amber-950/30 dark:text-amber-300"
                                    : "border border-emerald-200 bg-emerald-50 text-emerald-700 hover:bg-emerald-100 dark:border-emerald-900/50 dark:bg-emerald-950/30 dark:text-emerald-300"
                                }`}
                              >
                                {emp.isActive ? "Desactivar" : "Activar"}
                              </button>
                              <button
                                type="button"
                                onClick={() => handleDeleteEmployee(emp)}
                                disabled={deletingUserId === emp.id}
                                title={`Eliminar cuenta de ${emp.username}`}
                                aria-label={`Eliminar cuenta de ${emp.username}`}
                                className="flex h-9 w-9 items-center justify-center rounded-xl border border-red-200 bg-red-50 text-red-700 transition hover:bg-red-100 active:scale-95 disabled:opacity-50 dark:border-red-900/50 dark:bg-red-950/30 dark:text-red-300"
                              >
                                {deletingUserId === emp.id ? (
                                  <CircleNotch size={16} className="animate-spin" />
                                ) : (
                                  <Trash size={16} weight="bold" />
                                )}
                              </button>
                            </>
                          )}
                        </div>
                      </li>
                    );
                  })}
                </ul>
              )}
            </div>
          </div>
        )}
      </div>
    </Modal>
  );
}
