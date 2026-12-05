import { useEffect, useMemo, useRef, useState } from "react";
import { Bank, CircleNotch, ClockCounterClockwise, CreditCard, HandCoins, MagnifyingGlass, Money, Receipt, SplitHorizontal, Trash, User, Warning, X } from "@phosphor-icons/react";
import Segmented from "../ui/Segmented.jsx";
import EmptyState from "../ui/EmptyState.jsx";
import { money, qtyText } from "../../lib/format.js";

export default function Ticket({
  lines,
  customers,
  balances,
  customerId,
  setCustomerId,
  method,
  setMethod,
  onEdit,
  onRemove,
  onClear,
  onPark,
  onCharge,
  businessSettings = {},
  isProcessing = false,
  canOverrideCredit = false,
}) {
  const [tendered, setTendered] = useState("");
  const [customerQuery, setCustomerQuery] = useState("");
  const [isCustomerDropdownOpen, setIsCustomerDropdownOpen] = useState(false);
  const [authorizedOverride, setAuthorizedOverride] = useState(false);
  const [isSplit, setIsSplit] = useState(false);
  const [splitMethod1, setSplitMethod1] = useState("Efectivo");
  const [splitMethod2, setSplitMethod2] = useState("Transferencia");
  const [splitAmount1, setSplitAmount1] = useState("");
  const comboboxRef = useRef(null);

  const subtotal = lines.reduce((s, l) => s + l.total, 0);
  const cashDiscountPct = Math.min(50, Math.max(0, Number(businessSettings?.cashDiscountPct || 0)));
  const cardSurchargePct = Math.min(50, Math.max(0, Number(businessSettings?.cardSurchargePct || 0)));
  const discountAmount = !isSplit && method === "Efectivo" && cashDiscountPct > 0 ? Math.round(subtotal * (cashDiscountPct / 100)) : 0;
  const surchargeAmount = !isSplit && method === "Tarjeta" && cardSurchargePct > 0 ? Math.round(subtotal * (cardSurchargePct / 100)) : 0;
  const total = Math.max(0, subtotal - discountAmount + surchargeAmount);

  const parsedSplit1 = Math.max(0, Math.round(parseFloat(String(splitAmount1).replace(",", ".")) || 0));
  const splitAmount2 = Math.max(0, total - parsedSplit1);
  const splitValid = !isSplit || (parsedSplit1 > 0 && splitAmount2 > 0 && splitMethod1 !== splitMethod2);
  const splitPayments = isSplit && splitValid
    ? [
        { method: splitMethod1, amount: parsedSplit1 },
        { method: splitMethod2, amount: splitAmount2 },
      ]
    : null;

  const fiadoPortion = isSplit
    ? (splitPayments || []).filter((p) => p.method === "Fiado").reduce((s, p) => s + p.amount, 0)
    : method === "Fiado"
    ? total
    : 0;

  const given = parseFloat(String(tendered).replace(",", ".")) || 0;
  const change = given - total;

  const selectedCustomer = customers.find((c) => c.id === customerId);
  const customerBalance = selectedCustomer ? (balances[selectedCustomer.id] || 0) : 0;
  const creditLimit = Number(selectedCustomer?.creditLimit || 0);
  const projectedDebt = customerBalance + fiadoPortion;
  const isCreditDisabled = fiadoPortion > 0 && selectedCustomer?.allowCredit === false;
  const isCreditLimitExceeded = fiadoPortion > 0 && creditLimit > 0 && projectedDebt > creditLimit;
  const isCreditViolation = isCreditDisabled || isCreditLimitExceeded;
  const isBlockedByCreditLimit = isCreditViolation && !(canOverrideCredit && authorizedOverride);

  const changeCustomer = (id) => {
    setCustomerId(id);
    setAuthorizedOverride(false);
    if (!id && method === "Fiado") setMethod("Efectivo");
    if (!id && splitMethod1 === "Fiado") setSplitMethod1("Efectivo");
    if (!id && splitMethod2 === "Fiado") setSplitMethod2("Transferencia");
  };

  const isUnderpaid = !isSplit && method === "Efectivo" && given > 0 && given < total;
  const isFiadoWithoutCustomer = fiadoPortion > 0 && !customerId;
  const canCharge =
    lines.length > 0 &&
    total > 0 &&
    splitValid &&
    !isUnderpaid &&
    !isFiadoWithoutCustomer &&
    !isBlockedByCreditLimit;

  const charge = async () => {
    if (!canCharge || isProcessing) return;
    try {
      await onCharge({
        tendered: !isSplit && given > 0 ? given : total,
        change: !isSplit ? Math.max(0, change) : 0,
        overrideCreditLimit: authorizedOverride,
        payments: splitPayments,
        discountAmount,
        surchargeAmount,
      });
      setTendered("");
      setCustomerQuery("");
      setAuthorizedOverride(false);
      setIsSplit(false);
      setSplitAmount1("");
    } catch {
      // Si el cobro falla, preservamos el importe recibido y override para no obligar a re-ingresar
    }
  };

  // Cierra el combobox al hacer clic afuera
  useEffect(() => {
    const handleOutside = (e) => {
      if (comboboxRef.current && !comboboxRef.current.contains(e.target)) {
        setIsCustomerDropdownOpen(false);
      }
    };
    document.addEventListener("mousedown", handleOutside);
    return () => document.removeEventListener("mousedown", handleOutside);
  }, []);

  const filteredCustomersList = useMemo(() => {
    const q = customerQuery.trim().toLowerCase();
    if (!q) return customers.slice(0, 8);
    return customers
      .filter((c) => {
        return (
          c.name.toLowerCase().includes(q) ||
          (c.dni && c.dni.toLowerCase().includes(q)) ||
          (c.phone && c.phone.includes(q))
        );
      })
      .slice(0, 10);
  }, [customers, customerQuery]);

  return (
    <section aria-label="Ticket de venta" className="card flex flex-col gap-5 md:sticky md:top-4">
      <div className="flex items-center justify-between gap-2">
        <h2 className="text-xl font-bold tracking-tight">Ticket</h2>
        {lines.length > 0 && (
          <div className="flex items-center gap-1">
            {onPark && (
              <button
                type="button"
                onClick={onPark}
                title="Poner ticket en espera para atender a otro cliente"
                className="inline-flex h-10 items-center gap-1.5 rounded-2xl border border-amber-300 bg-amber-50 px-3 text-xs font-bold text-amber-800 hover:bg-amber-100 active:scale-95 dark:border-amber-800/60 dark:bg-amber-950/30 dark:text-amber-300"
              >
                <ClockCounterClockwise size={16} weight="bold" />
                En espera
              </button>
            )}
            <button type="button" onClick={onClear} className="inline-flex h-10 items-center gap-1.5 rounded-2xl px-2.5 text-xs font-bold text-zinc-700 hover:bg-zinc-100 active:scale-95 dark:text-zinc-300 dark:hover:bg-zinc-800">
              <Trash size={16} weight="bold" />Vaciar
            </button>
          </div>
        )}
      </div>

      {lines.length === 0 ? (
        <EmptyState icon={Receipt} title="Ticket vacío" text="Toca un producto para empezar la venta." />
      ) : (
        <ul className="divide-y divide-zinc-200 dark:divide-zinc-800">
          {lines.map((l) => (
            <li key={l.productId} className="flex items-center gap-2 py-2">
              <button type="button" onClick={() => onEdit(l)} className="min-h-14 min-w-0 flex-1 rounded-2xl px-2 text-left transition active:scale-[0.98] hover:bg-zinc-100 dark:hover:bg-zinc-800" aria-label={`Cambiar cantidad de ${l.name}`}>
                <p className="truncate font-bold">{l.name}</p>
                <p className="font-mono text-sm text-zinc-700 dark:text-zinc-300">{qtyText(l.qty, l.unit)} x {money(l.price)}</p>
              </button>
              <p className="font-mono text-lg font-bold">{money(l.total)}</p>
              <button type="button" className="btn-icon" aria-label={`Quitar ${l.name}`} onClick={() => onRemove(l.productId)}>
                <X size={20} weight="bold" />
              </button>
            </li>
          ))}
        </ul>
      )}

      {/* Combobox Unificado de Cliente (Ley de Jakob y Fitts) */}
      <div ref={comboboxRef} className="space-y-2">
        <label className="label mb-0" htmlFor="customer-combobox">Cliente</label>

        {selectedCustomer ? (
          /* Tarjeta de cliente seleccionado */
          <div className="rounded-2xl border-2 border-accent-400/50 bg-accent-400/10 p-3.5 dark:border-accent-500/30 dark:bg-accent-950/20">
            <div className="flex items-start justify-between gap-2">
              <div className="min-w-0 flex-1">
                <div className="flex items-center gap-1.5">
                  <User size={18} weight="bold" className="text-accent-700 dark:text-accent-400" />
                  <p className="truncate text-base font-bold text-zinc-950 dark:text-zinc-50">
                    {selectedCustomer.name}
                  </p>
                </div>
                <div className="mt-1 flex flex-wrap items-center gap-x-2 text-xs font-mono text-zinc-600 dark:text-zinc-400">
                  {selectedCustomer.dni && <span>DNI: {selectedCustomer.dni}</span>}
                  {selectedCustomer.phone && <span>Tel: {selectedCustomer.phone}</span>}
                </div>
              </div>
              <button
                type="button"
                onClick={() => changeCustomer("")}
                className="btn-icon size-9 rounded-xl text-zinc-500 hover:text-zinc-950 dark:text-zinc-400 dark:hover:text-zinc-100"
                title="Cambiar cliente"
                aria-label="Quitar cliente seleccionado"
              >
                <X size={16} weight="bold" />
              </button>
            </div>

            {/* Aviso de deuda pendiente y cupo crediticio */}
            {customerBalance > 0 && (
              <div className="mt-2.5 flex items-center justify-between rounded-xl bg-amber-500/15 px-3 py-1.5 text-xs font-bold text-amber-900 dark:text-amber-200">
                <span>Saldo adeudado:</span>
                <span className="font-mono text-sm">{money(customerBalance)}</span>
              </div>
            )}

            {creditLimit > 0 && (
              <div className="mt-2 flex items-center justify-between text-xs font-semibold text-zinc-600 dark:text-zinc-400">
                <span>Límite de fiado autorizado:</span>
                <span className="font-mono font-bold text-zinc-900 dark:text-zinc-100">{money(creditLimit)}</span>
              </div>
            )}

            {isCreditViolation && (
              <div className="mt-2.5 rounded-xl border border-red-500/40 bg-red-50 p-3 text-xs font-bold text-red-900 dark:border-red-900/40 dark:bg-red-950/40 dark:text-red-200 space-y-2">
                <div className="flex items-center gap-1.5">
                  <Warning size={16} weight="fill" className="text-red-600 shrink-0" />
                  <span>
                    {isCreditDisabled
                      ? "Este cliente tiene las ventas a fiado inhabilitadas."
                      : `Supera el límite autorizado por ${money(projectedDebt - creditLimit)}.`}
                  </span>
                </div>
                {canOverrideCredit ? (
                  <label className="flex items-center gap-2 cursor-pointer font-semibold text-zinc-800 dark:text-zinc-200 pt-1 border-t border-red-200 dark:border-red-900/50">
                    <input
                      type="checkbox"
                      checked={authorizedOverride}
                      onChange={(e) => setAuthorizedOverride(e.target.checked)}
                      className="size-4 rounded accent-red-600 cursor-pointer"
                    />
                    <span>Autorizar excepción de fiado (Admin)</span>
                  </label>
                ) : (
                  <p className="pt-1 border-t border-red-200 dark:border-red-900/50 text-[11px] font-semibold text-red-800 dark:text-red-300">
                    Requiere autorización de un Administrador para continuar.
                  </p>
                )}
              </div>
            )}
          </div>
        ) : (
          /* Input de búsqueda rápida con lista flotante */
          <div className="relative">
            <div className="relative">
              <MagnifyingGlass size={18} weight="bold" className="pointer-events-none absolute left-3.5 top-1/2 -translate-y-1/2 text-zinc-400 dark:text-zinc-500" />
              <input
                id="customer-combobox"
                type="search"
                placeholder="Buscar cliente por nombre o DNI..."
                value={customerQuery}
                onChange={(e) => {
                  setCustomerQuery(e.target.value);
                  setIsCustomerDropdownOpen(true);
                }}
                onFocus={() => setIsCustomerDropdownOpen(true)}
                className="field h-12 pl-10 pr-9 text-sm"
                autoComplete="off"
              />
              {customerQuery && (
                <button
                  type="button"
                  onClick={() => setCustomerQuery("")}
                  className="absolute right-2.5 top-1/2 -translate-y-1/2 rounded-lg p-1 text-zinc-400 hover:text-zinc-700 dark:hover:text-zinc-200"
                  aria-label="Borrar texto de cliente"
                >
                  <X size={15} weight="bold" />
                </button>
              )}
            </div>

            {/* Menú flotante interactivo */}
            {isCustomerDropdownOpen && (
              <div className="absolute left-0 right-0 top-full z-30 mt-1 max-h-60 overflow-y-auto rounded-2xl border border-zinc-200 bg-white p-1.5 shadow-xl dark:border-zinc-800 dark:bg-zinc-900">
                <button
                  type="button"
                  onClick={() => {
                    changeCustomer("");
                    setIsCustomerDropdownOpen(false);
                    setCustomerQuery("");
                  }}
                  className="flex w-full items-center justify-between rounded-xl px-3 py-2 text-left text-xs font-bold text-zinc-600 hover:bg-zinc-100 dark:text-zinc-400 dark:hover:bg-zinc-800"
                >
                  <span>Cliente general / Mostrador</span>
                </button>

                {filteredCustomersList.map((c) => {
                  const debt = balances[c.id] || 0;
                  return (
                    <button
                      key={c.id}
                      type="button"
                      onClick={() => {
                        changeCustomer(c.id);
                        setIsCustomerDropdownOpen(false);
                        setCustomerQuery("");
                      }}
                      className="flex w-full items-center justify-between rounded-xl px-3 py-2 text-left transition hover:bg-accent-400/15"
                    >
                      <div className="min-w-0 pr-2">
                        <p className="truncate text-sm font-bold text-zinc-950 dark:text-zinc-50">{c.name}</p>
                        <p className="font-mono text-xs text-zinc-500 dark:text-zinc-400">
                          {c.dni ? `DNI: ${c.dni}` : ""}{c.dni && c.phone ? " · " : ""}{c.phone || ""}
                        </p>
                      </div>
                      {debt > 0 && (
                        <span className="shrink-0 rounded-lg bg-amber-100 px-2 py-0.5 font-mono text-xs font-bold text-amber-800 dark:bg-amber-950/60 dark:text-amber-300">
                          Debe {money(debt)}
                        </span>
                      )}
                    </button>
                  );
                })}

                {filteredCustomersList.length === 0 && (
                  <p className="px-3 py-2 text-center text-xs font-medium text-zinc-500 dark:text-zinc-400">
                    No hay clientes con "{customerQuery}"
                  </p>
                )}
              </div>
            )}
          </div>
        )}
      </div>

      <div className="space-y-2">
        <div className="flex items-center justify-between">
          <span className="label mb-0">Forma de pago</span>
          {lines.length > 0 && (
            <button
              type="button"
              onClick={() => {
                const next = !isSplit;
                setIsSplit(next);
                if (next && !splitAmount1) setSplitAmount1(String(Math.round(subtotal / 2)));
              }}
              className={`inline-flex items-center gap-1 rounded-xl px-2.5 py-1 text-xs font-bold transition ${
                isSplit
                  ? "bg-accent-500 text-zinc-950"
                  : "border border-zinc-200 bg-zinc-50 text-zinc-700 hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-300"
              }`}
            >
              <SplitHorizontal size={14} weight="bold" />
              {isSplit ? "Pago único" : "Dividir pago"}
            </button>
          )}
        </div>

        {!isSplit ? (
          <Segmented label="" cols={2} value={method} onChange={setMethod} options={[
            { value: "Efectivo", label: cashDiscountPct > 0 ? `Efectivo (-${cashDiscountPct}%)` : "Efectivo", icon: Money },
            { value: "Transferencia", label: "Transfer.", icon: Bank },
            { value: "Tarjeta", label: cardSurchargePct > 0 ? `Tarjeta (+${cardSurchargePct}%)` : "Tarjeta", icon: CreditCard },
            { value: "Fiado", label: customerId ? "Fiado" : "Fiado (elegí cliente)", icon: HandCoins, disabled: !customerId },
          ]} />
        ) : (
          <div className="space-y-2.5 rounded-2xl border border-accent-400/50 bg-accent-50/40 p-3 dark:border-accent-700/40 dark:bg-accent-950/20">
            <div className="grid grid-cols-2 gap-2">
              <select
                aria-label="Primer medio de pago"
                className="field h-11 text-sm font-bold"
                value={splitMethod1}
                onChange={(e) => setSplitMethod1(e.target.value)}
              >
                <option value="Efectivo">Efectivo</option>
                <option value="Transferencia">Transferencia</option>
                <option value="Tarjeta">Tarjeta</option>
                {customerId && <option value="Fiado">Fiado</option>}
              </select>
              <input
                aria-label="Monto primer medio"
                className="field h-11 font-mono text-base font-bold"
                inputMode="numeric"
                placeholder="$0"
                value={splitAmount1}
                onChange={(e) => setSplitAmount1(e.target.value.replace(/[^\d]/g, ""))}
              />
            </div>
            <div className="grid grid-cols-2 gap-2 items-center">
              <select
                aria-label="Segundo medio de pago"
                className="field h-11 text-sm font-bold"
                value={splitMethod2}
                onChange={(e) => setSplitMethod2(e.target.value)}
              >
                <option value="Transferencia">Transferencia</option>
                <option value="Efectivo">Efectivo</option>
                <option value="Tarjeta">Tarjeta</option>
                {customerId && <option value="Fiado">Fiado</option>}
              </select>
              <div className="flex h-11 items-center justify-between rounded-2xl border border-zinc-200 bg-zinc-100 px-3 font-mono text-base font-extrabold dark:border-zinc-700 dark:bg-zinc-800">
                <span className="text-[11px] font-sans font-semibold text-zinc-500">Resto:</span>
                <span>{money(splitAmount2)}</span>
              </div>
            </div>
            {!splitValid && (
              <p role="alert" className="text-xs font-bold text-red-700 dark:text-red-400">
                Elegí 2 medios distintos y un monto entre $1 y {money(Math.max(0, total - 1))}.
              </p>
            )}
          </div>
        )}
      </div>

      {/* Proyección de deuda para ventas fiadas */}
      {fiadoPortion > 0 && customerId && total > 0 && (
        <div className="rounded-2xl border border-amber-300 bg-amber-50/70 p-3 text-xs dark:border-amber-900/60 dark:bg-amber-950/30">
          <p className="font-semibold text-amber-900 dark:text-amber-200">
            Saldo anterior: <span className="font-mono font-bold">{money(customerBalance)}</span> + Fiado: <span className="font-mono font-bold">{money(fiadoPortion)}</span>
          </p>
          <p className="mt-1 font-bold text-amber-950 dark:text-amber-100">
            Nuevo saldo adeudado: <span className="font-mono text-sm">{money(customerBalance + fiadoPortion)}</span>
          </p>
        </div>
      )}

      {!isSplit && method === "Efectivo" && lines.length > 0 && (
        <div className="space-y-2">
          <div className="flex items-center justify-between">
            <label className="label mb-0" htmlFor="tendered">Paga con</label>
            {tendered && (
              <button
                type="button"
                onClick={() => setTendered("")}
                className="text-xs font-semibold text-accent-700 hover:underline dark:text-accent-400"
              >
                Limpiar
              </button>
            )}
          </div>

          <div className="relative">
            <input
              id="tendered"
              className="field font-mono text-xl font-bold"
              inputMode="decimal"
              placeholder={`Ej: ${total || "0"}`}
              value={tendered}
              onChange={(e) => setTendered(e.target.value.replace(/[^\d.,]/g, ""))}
              onKeyDown={(e) => {
                if (e.key === "Enter" && lines.length > 0) {
                  e.preventDefault();
                  charge();
                }
              }}
            />
          </div>

          {/* Atajos de billetes rápidos (Ley de Fitts) */}
          <div className="grid grid-cols-4 gap-1.5 pt-0.5">
            <button
              type="button"
              onClick={() => setTendered(String(total))}
              className={`rounded-xl py-2 px-1 text-center font-mono text-xs font-bold transition active:scale-95 ${
                given === total
                  ? "bg-accent-500 text-zinc-950 font-extrabold shadow-sm"
                  : "border border-zinc-200 bg-zinc-50 text-zinc-800 hover:bg-zinc-100 dark:border-zinc-800 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
              }`}
            >
              Exacto
            </button>
            {[5000, 10000, 20000].map((bill) => (
              <button
                key={bill}
                type="button"
                onClick={() => setTendered(String(bill))}
                className={`rounded-xl py-2 px-1 text-center font-mono text-xs font-bold transition active:scale-95 ${
                  given === bill
                    ? "bg-accent-500 text-zinc-950 font-extrabold shadow-sm"
                    : "border border-zinc-200 bg-zinc-50 text-zinc-800 hover:bg-zinc-100 dark:border-zinc-800 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
                }`}
              >
                ${bill >= 1000 ? `${bill / 1000}k` : bill}
              </button>
            ))}
          </div>

          {/* Visor de vuelto gigante de alta visibilidad */}
          {given > 0 && (
            <div
              className={`rounded-2xl border-2 p-3 text-center transition-all ${
                change < 0
                  ? "border-red-400 bg-red-50 text-red-900 dark:border-red-900/60 dark:bg-red-950/40 dark:text-red-200"
                  : "border-emerald-500/40 bg-emerald-50 text-emerald-950 dark:border-emerald-500/30 dark:bg-emerald-950/40 dark:text-emerald-100"
              }`}
            >
              <span className="block text-[11px] font-bold uppercase tracking-wider text-zinc-600 dark:text-zinc-400">
                {change < 0 ? "Faltan para completar el pago" : "Vuelto al cliente"}
              </span>
              <span className="mt-0.5 block font-mono text-3xl font-black tracking-tight">
                {change < 0 ? money(-change) : money(change)}
              </span>
            </div>
          )}
        </div>
      )}

      <div className="border-t border-zinc-200 pt-4 dark:border-zinc-800">
        {(discountAmount > 0 || surchargeAmount > 0) && (
          <div className="mb-2 space-y-1 text-xs">
            <div className="flex justify-between text-zinc-600 dark:text-zinc-400">
              <span>Subtotal</span>
              <span className="font-mono font-semibold">{money(subtotal)}</span>
            </div>
            {discountAmount > 0 && (
              <div className="flex justify-between font-bold text-emerald-700 dark:text-emerald-400">
                <span>Descuento Efectivo ({cashDiscountPct}%)</span>
                <span className="font-mono">-{money(discountAmount)}</span>
              </div>
            )}
            {surchargeAmount > 0 && (
              <div className="flex justify-between font-bold text-amber-700 dark:text-amber-400">
                <span>Recargo Tarjeta ({cardSurchargePct}%)</span>
                <span className="font-mono">+{money(surchargeAmount)}</span>
              </div>
            )}
          </div>
        )}
        <div className="mb-4 flex items-baseline justify-between">
          <span className="text-lg font-bold">Total</span>
          <span className="font-mono text-4xl font-bold tracking-tight">{money(total)}</span>
        </div>
        <button
          type="button"
          id="btn-cobrar"
          className={`btn-primary h-20 w-full text-xl shadow-md flex items-center justify-center gap-2 ${
            !canCharge || isProcessing ? "opacity-50 cursor-not-allowed" : ""
          }`}
          disabled={!canCharge || isProcessing}
          onClick={charge}
        >
          {isProcessing ? (
            <span className="flex items-center gap-2">
              <CircleNotch size={24} weight="bold" className="animate-spin" />
              <span>Registrando venta...</span>
            </span>
          ) : (
            <>
              <span>
                {isBlockedByCreditLimit
                  ? "Cupo de fiado superado (Autorizar)"
                  : isFiadoWithoutCustomer
                  ? "Elegí un cliente para fiar"
                  : isUnderpaid
                  ? `Faltan ${money(total - given)}`
                  : `${method === "Fiado" ? "Anotar en cuenta" : "Cobrar"} ${total > 0 ? money(total) : ""}`}
              </span>
              {canCharge && (
                <kbd className="hidden lg:inline-flex items-center rounded-lg bg-zinc-950/20 px-2 py-0.5 text-xs font-mono font-bold text-zinc-950">
                  F2
                </kbd>
              )}
            </>
          )}
        </button>
      </div>
    </section>
  );
}
