/**
 * test_core_domain.mjs
 * Pruebas unitarias reales sobre módulos de dominio en producción:
 * validation.js, stats.js, format.js y barcodeParser.js.
 */
import assert from "node:assert/strict";
import {
  validateSaleData,
  validatePaymentData,
  validateMovementData,
  ValidationError,
} from "../src/lib/validation.js";
import { summarize } from "../src/lib/stats.js";
import { lineTotal, round3 } from "../src/lib/format.js";
import { parseBarcode } from "../src/lib/barcodeParser.js";

console.log("=======================================================");
console.log("🧪 TEST SUITE: DOMINIO CORE (VALIDACIONES, STATS, SKU)");
console.log("=======================================================");

// 1. Validación de venta en efectivo con pago insuficiente
assert.throws(
  () =>
    validateSaleData({
      items: [{ productId: "p1", name: "Asado", qty: 1, price: 10000, total: 10000 }],
      method: "Efectivo",
      tendered: 5000,
    }),
  ValidationError,
  "Debe rechazar efectivo recibido menor al total"
);
console.log("  ✅ [PASS] Rechaza venta en efectivo con importe insuficiente.");

// 2. Validación de cobro sobre cliente sin deuda (balance = 0)
assert.throws(
  () =>
    validatePaymentData({
      customerId: "c1",
      amount: 1000,
      method: "Efectivo",
      balance: 0,
    }),
  ValidationError,
  "Debe rechazar cobro cuando balance === 0"
);
console.log("  ✅ [PASS] Rechaza cobro de fiado cuando el cliente tiene saldo $0.");

// 3. Validación de cobro con Tarjeta (Fase 2)
const payRes = validatePaymentData({
  customerId: "c1",
  amount: 2500,
  method: "Tarjeta",
  balance: 5000,
});
assert.equal(payRes.validAmount, 2500);
console.log("  ✅ [PASS] Acepta cobro de fiado con Tarjeta dentro del saldo.");

// 4. Validación de ajuste de stock a 0 permitido
const movRes = validateMovementData({
  productId: "p1",
  type: "ajuste",
  qty: 0,
  cost: 0,
  currentStock: 5,
});
assert.equal(movRes.cleanQty, 0);
console.log("  ✅ [PASS] Permite ajuste de stock (conteo balanza) a 0.");

// 5. Ganancia bruta negativa NO se oculta como 0
const lossSales = [
  {
    id: "s-loss",
    date: new Date().toISOString(),
    status: "completed",
    total: 8000,
    method: "Efectivo",
    items: [{ productId: "p1", name: "Asado", qty: 1, price: 8000, cost: 10000, unit: "kg" }],
  },
];
const lossSummary = summarize(lossSales, {}, lossSales, { products: [], cashMovements: [] });
assert.equal(lossSummary.grossProfit, -2000, "Debe reflejar pérdida bruta real (-2000)");
console.log("  ✅ [PASS] Ganancia bruta refleja pérdidas reales sin ocultarlas en $0.");

// 6. Código de barras alfanumérico directo
const skuProducts = [
  { id: "p-chimi", name: "Chimichurri Artesanal", price: 2500, barcode: "CHIMI-01", unit: "u" },
];
const skuParsed = parseBarcode("CHIMI-01", skuProducts);
assert.equal(skuParsed.success, true);
assert.equal(skuParsed.product.id, "p-chimi");
console.log("  ✅ [PASS] Escaneo de código de barras alfanumérico (CHIMI-01) funciona.");

// 7. Aritmética de línea y redondeo
assert.equal(lineTotal(1.25, 10000), 12500);
assert.equal(round3(1.23456), 1.235);
console.log("  ✅ [PASS] Cálculos de lineTotal y round3 consistentes.");

// 8. Pagos mixtos distribuidos correctamente en byMethod (stats.js)
const splitSales = [
  {
    id: "s-split",
    date: new Date().toISOString(),
    status: "completed",
    total: 35000,
    method: "Mixto",
    payments: [
      { method: "Efectivo", amount: 15000 },
      { method: "Transferencia", amount: 20000 },
    ],
    items: [{ productId: "p1", name: "Vacío", qty: 2, price: 17500, cost: 12000, unit: "kg" }],
  },
];
const splitSummary = summarize(splitSales, {}, splitSales, { products: [], cashMovements: [] });
assert.equal(splitSummary.byMethod.Efectivo, 15000);
assert.equal(splitSummary.byMethod.Transferencia, 20000);
console.log("  ✅ [PASS] Pagos mixtos atribuyen cada porción al medio de pago real.");

console.log("=======================================================");
console.log("🎉 TODAS LAS PRUEBAS DE DOMINIO CORE PASARON.");
console.log("=======================================================");
