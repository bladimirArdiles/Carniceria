import { useState } from "react";
import { Check, WarningCircle } from "@phosphor-icons/react";
import Modal from "../ui/Modal.jsx";
import { uid } from "../../lib/format.js";

export default function CustomerForm({ customer, existingCustomers = [], onSave, onClose }) {
  const [f, setF] = useState({
    name: customer?.name || "",
    dni: customer?.dni || "",
    phone: customer?.phone || "",
    address: customer?.address || "",
    creditLimit: customer?.creditLimit ? String(customer.creditLimit) : "",
    allowCredit: customer ? customer.allowCredit !== false : true,
  });
  const [error, setError] = useState("");
  const [saving, setSaving] = useState(false);

  const normalizedInputDni = f.dni ? f.dni.trim().replace(/[^\d]/g, "") : "";
  const duplicateByDni =
    normalizedInputDni.length >= 6
      ? existingCustomers.find(
          (c) => c.id !== customer?.id && c.dni && String(c.dni).replace(/[^\d]/g, "") === normalizedInputDni
        )
      : null;

  const set = (k) => (e) => {
    setError("");
    setF((p) => ({ ...p, [k]: e.target.type === "checkbox" ? e.target.checked : e.target.value }));
  };

  const submit = async (e) => {
    e.preventDefault();
    if (saving) return;
    setError("");
    if (!f.name.trim()) return setError("Escribí el nombre del cliente.");
    const cleanDni = f.dni ? f.dni.trim().replace(/[^\d]/g, "") : "";
    if (f.dni && cleanDni.length < 6) {
      return setError("El DNI debe tener al menos 6 dígitos numéricos.");
    }
    if (duplicateByDni) {
      return setError(
        `Ya existe un cliente con el DNI ${cleanDni} (${duplicateByDni.name}). El DNI es único y no se puede repetir.`
      );
    }
    const cleanPhone = f.phone ? f.phone.trim().replace(/[^\d+ -]/g, "") : "";
    const parsedCreditLimit = f.creditLimit === "" ? 0 : parseFloat(String(f.creditLimit).replace(",", "."));
    if (isNaN(parsedCreditLimit) || parsedCreditLimit < 0) {
      return setError("El límite de fiado no puede ser negativo.");
    }
    const cleanCreditLimit = Math.round(parsedCreditLimit);

    const newId = customer?.id || (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid());

    setSaving(true);
    try {
      await onSave({
        id: newId,
        name: f.name.trim(),
        dni: cleanDni || "",
        phone: cleanPhone,
        address: f.address.trim(),
        creditLimit: cleanCreditLimit,
        allowCredit: f.allowCredit,
      });
    } catch (err) {
      setError(err?.message || "No se pudo guardar el cliente.");
    } finally {
      setSaving(false);
    }
  };

  return (
    <Modal title={customer ? "Editar cliente" : "Nuevo cliente"} onClose={onClose}>
      <form onSubmit={submit} className="space-y-4" noValidate>
        <div>
          <label className="label" htmlFor="cf-name">Nombre</label>
          <input id="cf-name" className="field" value={f.name} onChange={set("name")} autoComplete="off" />
        </div>
        <div>
          <label className="label" htmlFor="cf-dni">DNI</label>
          <input
            id="cf-dni"
            className="field font-mono"
            type="text"
            inputMode="numeric"
            placeholder="Ej. 35123456"
            value={f.dni}
            onChange={set("dni")}
            autoComplete="off"
          />
        </div>
        <div>
          <label className="label" htmlFor="cf-phone">Teléfono</label>
          <input id="cf-phone" className="field" type="tel" inputMode="tel" value={f.phone} onChange={set("phone")} />
        </div>
        <div>
          <label className="label" htmlFor="cf-address">Dirección</label>
          <input id="cf-address" className="field" value={f.address} onChange={set("address")} autoComplete="off" />
        </div>
        <div className="flex items-center gap-2.5 py-1">
          <input
            id="cf-allow-credit"
            type="checkbox"
            className="size-5 rounded border-zinc-300 text-accent-500 focus:ring-accent-400"
            checked={f.allowCredit}
            onChange={set("allowCredit")}
          />
          <label htmlFor="cf-allow-credit" className="text-xs font-bold text-zinc-800 dark:text-zinc-200 cursor-pointer">
            Permitir ventas a Fiado (Cuenta Corriente)
          </label>
        </div>
        {f.allowCredit && (
          <div>
            <label className="label" htmlFor="cf-credit">
              Límite de fiado autorizado ($) <span className="text-zinc-400 font-normal">(0 = sin tope)</span>
            </label>
            <input
              id="cf-credit"
              className="field font-mono"
              type="text"
              inputMode="decimal"
              placeholder="Ej. 50000"
              value={f.creditLimit}
              onChange={set("creditLimit")}
              autoComplete="off"
            />
          </div>
        )}
        {(error || duplicateByDni) && (
          <div
            role="alert"
            className="flex items-start gap-2.5 rounded-2xl border-2 border-red-500/40 bg-red-50 p-3.5 text-xs font-bold text-red-900 dark:border-red-900/60 dark:bg-red-950/40 dark:text-red-200"
          >
            <WarningCircle size={20} weight="fill" className="shrink-0 text-red-600 dark:text-red-400" />
            <span>
              {error ||
                `Ya hay un cliente registrado con el DNI ${normalizedInputDni} (${duplicateByDni.name}). El DNI es único y no se puede repetir.`}
            </span>
          </div>
        )}
        <button
          type="submit"
          disabled={saving || Boolean(duplicateByDni)}
          className="btn-primary h-16 w-full text-lg disabled:opacity-50"
        >
          <Check size={24} weight="bold" />
          {saving ? "Guardando..." : "Guardar cliente"}
        </button>
      </form>
    </Modal>
  );
}
