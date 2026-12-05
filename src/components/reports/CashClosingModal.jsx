import { useMemo, useState } from "react";
import { Check, CheckCircle, CircleNotch, CurrencyDollar, Money, Printer, Scales, Warning, WarningCircle, X } from "@phosphor-icons/react";
import Modal from "../ui/Modal.jsx";
import { fmtDateTime, fmtLongDate, money, num } from "../../lib/format.js";
import { useStore } from "../../lib/store.jsx";

export default function CashClosingModal({ sales, payments, cashMovements = [], dateLabel, onClose, onSaveClosing }) {
  const store = useStore();
  const biz = store?.businessSettings || {};
  const isAdmin = Boolean(store?.isAdmin);
  const activeShift = store?.activeShift || null;
  const closeCashShift = store?.closeCashShift;
  const [countedCash, setCountedCash] = useState("");
  const [isSaving, setIsSaving] = useState(false);
  const [savedSuccess, setSavedSuccess] = useState(false);
  const [saveError, setSaveError] = useState("");
  const isBlind = !isAdmin && !savedSuccess;

  // Cálculos de caja y ventas
  const stats = useMemo(() => {
    let cashSales = 0;
    let transferSales = 0;
    let cardSales = 0;
    let creditSales = 0;
    let totalKilos = 0;

    (sales || []).forEach((s) => {
      if (!s || s.status === "voided") return;
      if (Array.isArray(s.payments) && s.payments.length > 0) {
        s.payments.forEach((p) => {
          const amt = Number(p.amount || 0);
          if (p.method === "Efectivo") cashSales += amt;
          else if (p.method === "Transferencia") transferSales += amt;
          else if (p.method === "Tarjeta") cardSales += amt;
          else if (p.method === "Fiado") creditSales += amt;
        });
      } else {
        const tot = Number(s.total || 0);
        if (s.method === "Efectivo") cashSales += tot;
        else if (s.method === "Transferencia") transferSales += tot;
        else if (s.method === "Tarjeta") cardSales += tot;
        else if (s.method === "Fiado") creditSales += tot;
      }

      (s.items || []).forEach((i) => {
        if (i.unit === "kg") totalKilos += Number(i.qty || 0);
      });
    });

    let cashPayments = 0;
    let transferPayments = 0;
    let cardPayments = 0;

    (payments || []).forEach((p) => {
      if (!p) return;
      const amt = Number(p.amount || 0);
      if (p.method === "Efectivo") cashPayments += amt;
      else if (p.method === "Transferencia") transferPayments += amt;
      else if (p.method === "Tarjeta") cardPayments += amt;
    });

    let totalCashExpenses = 0;
    let totalCashInflows = 0;

    (cashMovements || []).forEach((m) => {
      if (!m) return;
      const amt = Number(m.amount || 0);
      if (m.type === "egreso") totalCashExpenses += amt;
      else if (m.type === "ingreso") totalCashInflows += amt;
    });

    const openingCash = activeShift ? Number(activeShift.openingCash || 0) : 0;
    const expectedCash = Math.round(openingCash + cashSales + cashPayments + totalCashInflows - totalCashExpenses);
    const totalTransfers = Math.round(transferSales + transferPayments);
    const totalCards = Math.round(cardSales + cardPayments);
    const totalLiquid = expectedCash + totalTransfers + totalCards;
    const totalSales = Math.round(cashSales + transferSales + cardSales + creditSales);
    const validSalesCount = (sales || []).filter((s) => s && s.status !== "voided").length;

    return {
      openingCash: Math.round(openingCash),
      cashSales: Math.round(cashSales),
      transferSales: Math.round(transferSales),
      cardSales: Math.round(cardSales),
      creditSales: Math.round(creditSales),
      cashPayments: Math.round(cashPayments),
      transferPayments: Math.round(transferPayments),
      cardPayments: Math.round(cardPayments),
      totalCashExpenses: Math.round(totalCashExpenses),
      totalCashInflows: Math.round(totalCashInflows),
      expectedCash,
      totalTransfers,
      totalCards,
      totalLiquid,
      totalSales,
      totalKilos: Math.round(totalKilos * 1000) / 1000,
      ticketCount: validSalesCount,
      avgTicket: validSalesCount > 0 ? Math.round(totalSales / validSalesCount) : 0,
    };
  }, [sales, payments, cashMovements, activeShift]);

  const parsedCounted = countedCash.trim() !== "" ? Number(String(countedCash).trim().replace(",", ".")) : NaN;
  const hasValidCount = countedCash.trim() !== "" && Number.isFinite(parsedCounted) && parsedCounted >= 0;
  const physicalCash = hasValidCount ? Math.round(parsedCounted) : 0;
  const cashDifference = hasValidCount ? Math.round(physicalCash - stats.expectedCash) : null;

  const handlePrint = async () => {
    setSaveError("");
    if (!hasValidCount) {
      setSaveError("Ingresá el efectivo físico contado en la caja antes de guardar el Cierre Z (puede ser 0).");
      return;
    }

    if (!savedSuccess) {
      setIsSaving(true);
      try {
        if (activeShift?.id && closeCashShift) {
          await closeCashShift({
            shiftId: activeShift.id,
            countedCash: physicalCash,
            notes: `Período: ${dateLabel || fmtLongDate()}`,
          });
        } else if (onSaveClosing) {
          await onSaveClosing({
            period_label: dateLabel || fmtLongDate(),
            expected_cash: stats.expectedCash,
            physical_cash: physicalCash,
            cash_difference: cashDifference ?? 0,
            total_liquid: stats.totalLiquid,
            total_sales: stats.totalSales,
            ticket_count: stats.ticketCount,
            total_kilos: stats.totalKilos,
            closing_date: new Date().toISOString(),
          });
        }
        setSavedSuccess(true);
      } catch (err) {
        console.error("Error al persistir cierre de caja:", err);
        setSaveError(err?.message || "No se pudo guardar el Cierre Z en la base de datos. Reintentá.");
        return;
      } finally {
        setIsSaving(false);
      }
    }
    window.print();
  };

  return (
    <Modal title="Cierre de Caja Diario (Reporte Z)" onClose={onClose} size="md">
      <div className="space-y-5">
        {/* Encabezado descriptivo */}
        <div className="flex items-center justify-between rounded-2xl bg-zinc-100 p-4 dark:bg-zinc-800">
          <div>
            <p className="text-xs font-semibold text-zinc-600 dark:text-zinc-400">Período de arqueo</p>
            <p className="text-lg font-bold text-zinc-950 dark:text-zinc-50">{dateLabel || fmtLongDate()}</p>
          </div>
          <span className="rounded-xl bg-accent-500/20 px-3 py-1 font-mono text-xs font-black text-accent-800 dark:text-accent-300">
            Z-REPORT
          </span>
        </div>

        {/* Resumen de Efectivo y Arqueo de Gaveta */}
        <div className="rounded-2xl border-2 border-zinc-200 bg-white p-4 space-y-3 dark:border-zinc-800 dark:bg-zinc-900">
          <div className="flex items-center justify-between">
            <span className="text-sm font-bold flex items-center gap-1.5 text-zinc-800 dark:text-zinc-200">
              <Money size={20} weight="bold" className="text-emerald-600 dark:text-emerald-400" />
              Efectivo esperado en gaveta
            </span>
            <span className="font-mono text-2xl font-black text-emerald-700 dark:text-emerald-400">
              {isBlind ? "Arqueo ciego" : money(stats.expectedCash)}
            </span>
          </div>

          {!isBlind && (
          <div className="text-xs text-zinc-600 dark:text-zinc-400 space-y-1 border-t border-zinc-100 pt-2 dark:border-zinc-800">
            {stats.openingCash > 0 && (
              <div className="flex justify-between">
                <span>(+) Fondo inicial del turno:</span>
                <span className="font-mono font-semibold">{money(stats.openingCash)}</span>
              </div>
            )}
            <div className="flex justify-between">
              <span>(+) Efectivo por ventas mostrador:</span>
              <span className="font-mono font-semibold">{money(stats.cashSales)}</span>
            </div>
            {stats.cashPayments > 0 && (
              <div className="flex justify-between">
                <span>(+) Cobros de fiados en efectivo:</span>
                <span className="font-mono font-semibold">+{money(stats.cashPayments)}</span>
              </div>
            )}
            {stats.totalCashInflows > 0 && (
              <div className="flex justify-between text-emerald-700 dark:text-emerald-400 font-semibold">
                <span>(+) Ingresos / Fondos de cambio:</span>
                <span className="font-mono">+{money(stats.totalCashInflows)}</span>
              </div>
            )}
            {stats.totalCashExpenses > 0 && (
              <div className="flex justify-between text-red-700 dark:text-red-400 font-semibold">
                <span>(-) Egresos / Retiros de caja:</span>
                <span className="font-mono">-{money(stats.totalCashExpenses)}</span>
              </div>
            )}
          </div>
          )}

          {/* Input de conteo físico */}
          <div className="pt-2">
            <label className="label text-xs" htmlFor="counted-cash">
              ¿Cuánto dinero físico contaste en la caja?
            </label>
            <div className="relative">
              <span className="pointer-events-none absolute left-4 top-1/2 -translate-y-1/2 font-mono text-xl font-bold text-zinc-400">
                $
              </span>
              <input
                id="counted-cash"
                className="field pl-9 font-mono text-2xl font-bold"
                inputMode="decimal"
                placeholder={isBlind ? "Ingresá el total contado" : `Ej: ${stats.expectedCash}`}
                value={countedCash}
                onChange={(e) => setCountedCash(e.target.value.replace(/[^\d.,]/g, ""))}
              />
            </div>
          </div>

          {/* Resultado del arqueo (en modo ciego se revela al guardar) */}
          {!isBlind && cashDifference !== null && (
            <div
              className={`rounded-xl p-3 text-center transition-all ${
                cashDifference === 0
                  ? "bg-emerald-50 text-emerald-950 border border-emerald-400 dark:bg-emerald-950/40 dark:text-emerald-200"
                  : cashDifference > 0
                  ? "bg-sky-50 text-sky-950 border border-sky-400 dark:bg-sky-950/40 dark:text-sky-200"
                  : "bg-red-50 text-red-950 border border-red-400 dark:bg-red-950/40 dark:text-red-200"
              }`}
            >
              <div className="flex items-center justify-center gap-2">
                {cashDifference === 0 ? (
                  <>
                    <CheckCircle size={20} weight="fill" className="text-emerald-600" />
                    <span className="font-bold text-sm">¡Caja exacta! No hay diferencias.</span>
                  </>
                ) : cashDifference > 0 ? (
                  <>
                    <CurrencyDollar size={20} weight="bold" className="text-sky-600" />
                    <span className="font-bold text-sm">
                      Sobrante de caja: <strong className="font-mono text-base">+{money(cashDifference)}</strong>
                    </span>
                  </>
                ) : (
                  <>
                    <WarningCircle size={20} weight="fill" className="text-red-600" />
                    <span className="font-bold text-sm">
                      Faltante de caja: <strong className="font-mono text-base">-{money(-cashDifference)}</strong>
                    </span>
                  </>
                )}
              </div>
            </div>
          )}
        </div>

        {/* Desglose por método de pago */}
        <div className="rounded-2xl bg-zinc-50 p-4 dark:bg-zinc-800/60 space-y-2">
          <p className="text-xs font-bold uppercase tracking-wider text-zinc-600 dark:text-zinc-400">
            Resumen total por medio de pago
          </p>
          <div className="divide-y divide-zinc-200 text-sm dark:divide-zinc-700/60">
            <div className="flex justify-between py-1.5">
              <span>Efectivo cobrado total:</span>
              <span className="font-mono font-bold">{money(stats.expectedCash)}</span>
            </div>
            <div className="flex justify-between py-1.5">
              <span>Transferencias / QR:</span>
              <span className="font-mono font-bold">{money(stats.totalTransfers)}</span>
            </div>
            <div className="flex justify-between py-1.5">
              <span>Tarjetas débito / crédito:</span>
              <span className="font-mono font-bold">{money(stats.totalCards)}</span>
            </div>
            <div className="flex justify-between py-1.5 text-amber-700 dark:text-amber-400">
              <span>Fiados emitidos (a cobrar):</span>
              <span className="font-mono font-bold">{money(stats.creditSales)}</span>
            </div>
            <div className="flex justify-between pt-2 text-base font-extrabold text-zinc-950 dark:text-zinc-50">
              <span>Total dinero ingresado (caja + banco):</span>
              <span className="font-mono text-lg text-accent-700 dark:text-accent-400">
                {money(stats.totalLiquid)}
              </span>
            </div>
          </div>
        </div>

        {/* Estadísticas de operaciones */}
        <div className="grid grid-cols-3 gap-2 text-center">
          <div className="rounded-xl border border-zinc-200 bg-white p-2.5 dark:border-zinc-800 dark:bg-zinc-900">
            <p className="text-[11px] font-semibold text-zinc-500">Tickets</p>
            <p className="font-mono text-lg font-bold">{stats.ticketCount}</p>
          </div>
          <div className="rounded-xl border border-zinc-200 bg-white p-2.5 dark:border-zinc-800 dark:bg-zinc-900">
            <p className="text-[11px] font-semibold text-zinc-500">Kilos vendidos</p>
            <p className="font-mono text-lg font-bold">{num(stats.totalKilos)} kg</p>
          </div>
          <div className="rounded-xl border border-zinc-200 bg-white p-2.5 dark:border-zinc-800 dark:bg-zinc-900">
            <p className="text-[11px] font-semibold text-zinc-500">Ticket promedio</p>
            <p className="font-mono text-lg font-bold">{money(stats.avgTicket)}</p>
          </div>
        </div>

        {saveError && (
          <div role="alert" className="rounded-xl border border-red-400 bg-red-50 px-3 py-2 text-xs font-bold text-red-700 dark:border-red-900/60 dark:bg-red-950/30 dark:text-red-300">
            {saveError}
          </div>
        )}

        {/* Botones de acción */}
        <div className="flex gap-3 pt-2">
          <button
            type="button"
            onClick={handlePrint}
            disabled={isSaving || !hasValidCount}
            className="btn-primary h-14 flex-1 text-base shadow-md flex items-center justify-center gap-2 disabled:opacity-50"
          >
            {isSaving ? (
              <>
                <CircleNotch size={22} weight="bold" className="animate-spin" />
                <span>Guardando Cierre Z...</span>
              </>
            ) : savedSuccess ? (
              <>
                <CheckCircle size={22} weight="fill" className="text-emerald-950" />
                <span>Cierre Guardado e Imprimir</span>
              </>
            ) : (
              <>
                <Printer size={22} weight="bold" />
                <span>Guardar e Imprimir Cierre Z</span>
              </>
            )}
          </button>
          <button
            type="button"
            onClick={onClose}
            className="btn-ghost h-14 px-6 text-sm font-bold"
          >
            Cerrar
          </button>
        </div>

        {/* Sección térmica oculta en pantalla, visible al imprimir con @media print */}
        <div id="receipt-print" className="hidden print:block font-mono text-xs text-black p-4 space-y-2">
          <div className="text-center border-b pb-2">
            <p className="text-base font-black uppercase">{biz.businessName || "Mi Carnicería"}</p>
            {biz.address && <p className="text-[10px]">{biz.address}</p>}
            {biz.cuit && <p className="text-[10px]">CUIT: {biz.cuit}</p>}
            <p className="text-sm font-bold">CIERRE DE CAJA INTERNO (REPORTE Z)</p>
            <p>{fmtDateTime(new Date().toISOString())}</p>
            <p>Período: {dateLabel}</p>
          </div>
          <div className="space-y-1 border-b py-2">
            <div className="flex justify-between"><span>Efectivo Mostrador:</span><span>{money(stats.cashSales)}</span></div>
            {stats.cashPayments > 0 && <div className="flex justify-between"><span>Cobro Fiado Efectivo:</span><span>+{money(stats.cashPayments)}</span></div>}
            {stats.totalCashInflows > 0 && <div className="flex justify-between"><span>Ingresos / Cambio:</span><span>+{money(stats.totalCashInflows)}</span></div>}
            {stats.totalCashExpenses > 0 && <div className="flex justify-between"><span>Egresos / Retiros:</span><span>-{money(stats.totalCashExpenses)}</span></div>}
            <div className="flex justify-between font-bold"><span>Total Efectivo Esperado:</span><span>{money(stats.expectedCash)}</span></div>
            {hasValidCount && (
              <>
                <div className="flex justify-between"><span>Efectivo Contado:</span><span>{money(physicalCash)}</span></div>
                <div className="flex justify-between font-bold"><span>Diferencia de Caja:</span><span>{cashDifference >= 0 ? `+${money(cashDifference)}` : money(cashDifference)}</span></div>
              </>
            )}
          </div>
          <div className="space-y-1 border-b py-2">
            <div className="flex justify-between"><span>Transferencias:</span><span>{money(stats.totalTransfers)}</span></div>
            <div className="flex justify-between"><span>Tarjetas:</span><span>{money(stats.totalCards)}</span></div>
            <div className="flex justify-between"><span>Fiados Emitidos:</span><span>{money(stats.creditSales)}</span></div>
            <div className="flex justify-between font-bold text-sm pt-1"><span>TOTAL DINERO LÍQUIDO:</span><span>{money(stats.totalLiquid)}</span></div>
          </div>
          <div className="pt-2 text-center text-[10px]">
            <p>Tickets emitidos: {stats.ticketCount} | Kilos despachados: {num(stats.totalKilos)} kg</p>
            <p className="mt-8 border-t pt-1">Firma del Cajero / Responsable</p>
          </div>
        </div>
      </div>
    </Modal>
  );
}

