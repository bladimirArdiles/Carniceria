import { useState } from "react";
import { Check } from "@phosphor-icons/react";
import Modal from "../ui/Modal.jsx";
import Segmented from "../ui/Segmented.jsx";
import ConfirmButton from "../ui/ConfirmButton.jsx";
import { DEFAULT_CATEGORIES, uid } from "../../lib/format.js";

export default function ProductForm({ product, onSave, onDelete, onClose }) {
  const [name, setName] = useState(product?.name || "");
  const [category, setCategory] = useState(product?.category || "Vaca");
  const [unit, setUnit] = useState(product?.unit || "kg");
  const [price, setPrice] = useState(product ? String(product.price) : "");
  const [cost, setCost] = useState(product && product.cost != null ? String(product.cost) : "");
  const [minStock, setMinStock] = useState(product ? String(product.minStock) : "5");
  const [stock, setStock] = useState("0");
  const [plu, setPlu] = useState(product?.plu ? String(product.plu) : "");
  const [barcode, setBarcode] = useState(product?.barcode || "");
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState("");

  const toNum = (v) => parseFloat(String(v).replace(",", "."));

  const submit = async (e) => {
    e.preventDefault();
    if (submitting) return;
    setError("");
    if (!name.trim()) return setError("Escribí el nombre del producto.");
    const p = toNum(price);
    if (!(p > 0)) return setError("Ingresá un precio mayor a $0.");
    const c = cost.trim() === "" ? 0 : toNum(cost);
    if (isNaN(c) || c < 0) return setError("El costo gancho no puede ser negativo.");
    const ms = toNum(minStock);
    if (isNaN(ms) || ms < 0) return setError("El stock mínimo de alerta no puede ser negativo.");
    const st = toNum(stock);
    if (isNaN(st) || st < 0) return setError("El stock inicial no puede ser negativo.");

    const parsedPlu = plu.trim() ? parseInt(plu.trim(), 10) : null;
    if (plu.trim() && (isNaN(parsedPlu) || parsedPlu <= 0 || parsedPlu > 99999)) {
      return setError("El código de balanza (PLU) debe ser un número entre 1 y 99999.");
    }

    const newId = product?.id || (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid());

    setSubmitting(true);
    try {
      await onSave({
        id: newId,
        name: name.trim(),
        category: category.trim() || "Otros",
        unit,
        price: Math.round(p),
        cost: Math.round(c),
        minStock: ms,
        plu: parsedPlu,
        barcode: barcode.trim() || null,
        ...(product ? {} : { stock: st }),
      });
    } catch (err) {
      setError(err?.message || "No se pudo guardar el producto.");
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <Modal title={product ? "Editar producto" : "Nuevo producto"} onClose={onClose}>
      <form onSubmit={submit} className="space-y-5" noValidate>
        <div>
          <label className="label" htmlFor="pf-name">Nombre</label>
          <input id="pf-name" className="field" placeholder="Ej: Costilla" value={name} onChange={(e) => setName(e.target.value)} />
        </div>

        <div>
          <label className="label" htmlFor="pf-category">Categoría (vaca, cerdo, pollo, etc.)</label>
          <input
            id="pf-category"
            list="pf-category-list"
            className="field"
            placeholder="Ej: Vaca, Cerdo, Pollo..."
            value={category}
            onChange={(e) => setCategory(e.target.value)}
            autoComplete="off"
          />
          <datalist id="pf-category-list">
            {DEFAULT_CATEGORIES.map((cat) => (
              <option key={cat} value={cat} />
            ))}
          </datalist>

          {/* Chips rápidos */}
          <div className="mt-2 flex flex-wrap gap-1.5">
            {DEFAULT_CATEGORIES.map((cat) => (
              <button
                key={cat}
                type="button"
                onClick={() => setCategory(cat)}
                className={"rounded-xl px-2.5 py-1 text-xs font-bold transition " +
                  (category.toLowerCase() === cat.toLowerCase()
                    ? "bg-accent-500 text-zinc-950"
                    : "border border-zinc-200 bg-zinc-100 text-zinc-700 hover:bg-zinc-200 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-300 dark:hover:bg-zinc-700")}
              >
                {cat}
              </button>
            ))}
          </div>
        </div>

        <Segmented label="Se vende por" value={unit} onChange={setUnit} options={[{ value: "kg", label: "Kilos" }, { value: "u", label: "Unidades" }]} />

        {/* Códigos de Identificación: Balanza (PLU) y Código de Barras Directo */}
        <div className="grid grid-cols-2 gap-3 p-3 rounded-2xl bg-zinc-50 dark:bg-zinc-800/50 border border-zinc-200 dark:border-zinc-700/80">
          <div>
            <label className="label text-xs" htmlFor="pf-plu">
              Código Balanza (PLU)
            </label>
            <input
              id="pf-plu"
              className="field font-mono font-bold text-sm"
              inputMode="numeric"
              placeholder="Ej: 1, 12, 105"
              value={plu}
              onChange={(e) => setPlu(e.target.value.replace(/\D/g, ""))}
            />
            <p className="mt-1 text-[10px] text-zinc-500">Número de tecla en balanza</p>
          </div>
          <div>
            <label className="label text-xs" htmlFor="pf-barcode">
              Código de Barras Directo
            </label>
            <input
              id="pf-barcode"
              className="field font-mono font-bold text-sm"
              placeholder="Ej: 7791234567890"
              value={barcode}
              onChange={(e) => setBarcode(e.target.value.trim())}
            />
            <p className="mt-1 text-[10px] text-zinc-500">Para bolsas o productos cerrados</p>
          </div>
        </div>

        <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
          <div>
            <label className="label" htmlFor="pf-price">Precio venta / {unit === "kg" ? "kg" : "u"}</label>
            <input id="pf-price" className="field font-mono font-bold" inputMode="numeric" placeholder="0" value={price} onChange={(e) => setPrice(e.target.value.replace(/[^\d.,]/g, ""))} />
          </div>
          <div>
            <label className="label" htmlFor="pf-cost">Costo gancho / {unit === "kg" ? "kg" : "u"}</label>
            <input id="pf-cost" className="field font-mono font-bold" inputMode="numeric" placeholder="0" value={cost} onChange={(e) => setCost(e.target.value.replace(/[^\d.,]/g, ""))} />
          </div>
          <div>
            <label className="label" htmlFor="pf-min">Alerta stock bajo</label>
            <input id="pf-min" className="field font-mono font-bold" inputMode="decimal" value={minStock} onChange={(e) => setMinStock(e.target.value.replace(/[^\d.,]/g, ""))} />
          </div>
        </div>
        {!product && (
          <div>
            <label className="label" htmlFor="pf-stock">Stock inicial ({unit === "kg" ? "kg" : "u"})</label>
            <input id="pf-stock" className="field font-mono font-bold" inputMode="decimal" value={stock} onChange={(e) => setStock(e.target.value.replace(/[^\d.,]/g, ""))} />
          </div>
        )}
        {error && <p role="alert" className="text-sm font-bold text-red-700 dark:text-red-400">{error}</p>}
        <div className="flex gap-3">
          {product && onDelete && (
            <ConfirmButton
              className="!h-16"
              label="Eliminar producto"
              confirmTitle={`¿Eliminar el corte "${product.name}"?`}
              confirmMessage="El corte se dará de baja del catálogo activo de la carnicería."
              consequences={[
                "Desaparecerá del Mostrador y ya no podrá agregarse a nuevos tickets de venta.",
                "Si tiene código PLU o código de barras de balanza, el escáner dejará de reconocer sus etiquetas.",
                "Su stock actual dejará de contabilizarse en el valor total del inventario en mostrador.",
              ]}
              confirmActionText="Sí, eliminar corte"
              onConfirm={() => onDelete(product.id)}
            />
          )}
          <button type="submit" disabled={submitting} className="btn-primary h-16 flex-1 text-lg disabled:opacity-50"><Check size={24} weight="bold" />{submitting ? "Guardando..." : "Guardar"}</button>
        </div>
      </form>
    </Modal>
  );
}
