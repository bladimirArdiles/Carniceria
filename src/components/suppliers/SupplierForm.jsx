import { useState } from "react";
import { Check, Trash } from "@phosphor-icons/react";
import Modal from "../ui/Modal.jsx";
import ConfirmButton from "../ui/ConfirmButton.jsx";

const CATEGORIES = ["Frigorífico", "Hacienda", "Pollería", "Insumos", "Servicios", "Otros"];

export default function SupplierForm({ supplier, onSave, onDelete, onClose }) {
  const [name, setName] = useState(supplier?.name || "");
  const [cuitDni, setCuitDni] = useState(supplier?.cuitDni || "");
  const [phone, setPhone] = useState(supplier?.phone || "");
  const [category, setCategory] = useState(supplier?.category || "Frigorífico");
  const [notes, setNotes] = useState(supplier?.notes || "");
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState("");
  const hasActiveDebt = Number(supplier?.balance || 0) > 0;

  const submit = async (e) => {
    e.preventDefault();
    if (submitting) return;
    setError("");
    if (!name.trim()) return setError("Escribí el nombre del proveedor o distribuidor.");

    const newId = supplier?.id || (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : undefined);
    setSubmitting(true);
    try {
      await onSave({
        id: newId,
        name: name.trim(),
        cuitDni: cuitDni.trim(),
        phone: phone.trim(),
        category,
        notes: notes.trim(),
      });
    } catch (err) {
      setError(err?.message || "No se pudo guardar el proveedor.");
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <Modal title={supplier ? "Editar Proveedor" : "Nuevo Proveedor"} onClose={onClose}>
      <form onSubmit={submit} className="space-y-4" noValidate>
        {error && (
          <div role="alert" className="rounded-xl border border-red-500/30 bg-red-50 p-3 text-xs font-semibold text-red-700 dark:border-red-500/20 dark:bg-red-950/30 dark:text-red-300">
            {error}
          </div>
        )}

        <div>
          <label className="label" htmlFor="supp-name">
            Nombre / Razón Social
          </label>
          <input
            id="supp-name"
            className="field font-bold"
            placeholder="Ej: Frigorífico San José / Avícola del Sur"
            value={name}
            onChange={(e) => setName(e.target.value)}
            autoFocus
          />
        </div>

        <div className="grid grid-cols-2 gap-3">
          <div>
            <label className="label" htmlFor="supp-category">
              Categoría / Rubro
            </label>
            <select
              id="supp-category"
              className="field font-semibold"
              value={category}
              onChange={(e) => setCategory(e.target.value)}
            >
              {CATEGORIES.map((c) => (
                <option key={c} value={c}>{c}</option>
              ))}
            </select>
          </div>
          <div>
            <label className="label" htmlFor="supp-cuit">
              CUIT / DNI
            </label>
            <input
              id="supp-cuit"
              className="field font-mono"
              placeholder="Ej: 30-71234567-8"
              value={cuitDni}
              onChange={(e) => setCuitDni(e.target.value)}
            />
          </div>
        </div>

        <div>
          <label className="label" htmlFor="supp-phone">
            Teléfono de contacto / Pedidos
          </label>
          <input
            id="supp-phone"
            type="tel"
            className="field font-mono"
            placeholder="Ej: 11 4567-8900"
            value={phone}
            onChange={(e) => setPhone(e.target.value)}
          />
        </div>

        <div>
          <label className="label" htmlFor="supp-notes">
            Notas / Condiciones comerciales
          </label>
          <textarea
            id="supp-notes"
            className="field min-h-20 text-sm"
            placeholder="Días de entrega, plazos de pago (ej: 7 días fecha factura)..."
            value={notes}
            onChange={(e) => setNotes(e.target.value)}
          />
        </div>

        <div className="flex gap-2.5 pt-2">
          {supplier && onDelete && !hasActiveDebt && (
            <ConfirmButton
              className="flex-1 font-bold"
              label="Dar de baja proveedor"
              confirmTitle={`¿Dar de baja al proveedor "${supplier.name}"?`}
              confirmMessage="El proveedor dejará de figurar en tu cartera activa de Cuentas por Pagar."
              consequences={[
                "Su saldo pendiente dejará de sumarse en el indicador de deuda total a proveedores.",
                "En el historial de facturas y pagos ya no se vinculará su ficha activa.",
                "No podrás registrarle nuevas compras ni pagos salvo que lo vuelvas a dar de alta.",
              ]}
              confirmActionText="Sí, dar de baja"
              onConfirm={() => onDelete(supplier.id)}
            >
              <Trash size={18} weight="bold" />
              Dar de baja
            </ConfirmButton>
          )}
          <button type="button" className="btn-ghost flex-1 font-bold" onClick={onClose} disabled={submitting}>
            Cancelar
          </button>
          <button type="submit" disabled={submitting} className="btn-primary flex-1 font-bold shadow-md disabled:opacity-50">
            <Check size={18} weight="bold" />
            {submitting ? "Guardando..." : "Guardar"}
          </button>
        </div>
      </form>
    </Modal>
  );
}
