import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState } from "react";
import { STORAGE_KEYS, useIndexedCollection } from "./storage.js";
import { idbClear, purgeAdminOnlyCache } from "./idb.js";
import { SEED_PRODUCTS, getProductCategory, round3, uid } from "./format.js";
import { isSupabaseConfigured } from "./supabase.js";
import { supabaseService } from "./supabaseService.js";
import { authService } from "./authService.js";
import {
  AppError,
  AuthError,
  ValidationError,
  DatabaseError,
  parseDatabaseError,
  parsePositiveNumber,
  validateSaleData,  validatePaymentData,

  validateMovementData,
  validateProductData,
  validateCustomerData,
} from "./validation.js";

const Ctx = createContext(null);
const ToastCtx = createContext(null);
export const useStore = () => useContext(Ctx);
export const useToast = () => useContext(ToastCtx);

export const DEFAULT_BUSINESS_SETTINGS = {
  businessName: "Mi Carnicería",
  address: "",
  phone: "",
  cuit: "",
  paymentAlias: "",
  receiptFooter: "Comprobante interno no válido como factura. ¡Gracias por su compra!",
  scaleMode: "weight", // "weight" | "price"
  scalePrefix: "20",   // "20" | "21" | "22"
  cashDiscountPct: 0,  // % descuento automático por pago en Efectivo
  cardSurchargePct: 0, // % recargo automático por pago con Tarjeta
};

export function StoreProvider({ currentUser = null, children }) {
  const isAdmin = authService.hasPermission(currentUser, "admin");
  const requireRole = useCallback(
    (allowedRoles, actionLabel) => {
      if (!authService.hasPermission(currentUser, allowedRoles)) {
        const msg = `Acceso denegado: no tenés permisos para ${actionLabel}.`;
        throw new AuthError(msg);
      }
    },
    [currentUser]
  );

  const [products, setProducts] = useIndexedCollection("products", []);
  const [customers, setCustomers] = useIndexedCollection("customers", []);
  const [sales, setSales] = useIndexedCollection("sales", []);
  const [payments, setPayments] = useIndexedCollection("payments", []);
  const [movements, setMovements] = useIndexedCollection("movements", []);
  const [cashMovements, setCashMovements] = useIndexedCollection("cash_movements", []);
  const [suppliers, setSuppliers] = useIndexedCollection("suppliers", []);
  const [supplierPurchases, setSupplierPurchases] = useIndexedCollection("supplier_purchases", []);
  const [supplierPayments, setSupplierPayments] = useIndexedCollection("supplier_payments", []);
  const [cashClosings, setCashClosings] = useIndexedCollection("cash_closings", []);
  const [heldTickets, setHeldTickets] = useIndexedCollection("held_tickets", [], { immediate: true });
  const [activeShift, setActiveShift] = useState(null);
  const [businessSettings, setBusinessSettings] = useIndexedCollection("business_settings", DEFAULT_BUSINESS_SETTINGS);
  const [outbox, setOutbox, isOutboxLoaded] = useIndexedCollection("sync_outbox", [], { immediate: true });
  const [toast, setToast] = useState(null);
  const [isOnline, setIsOnline] = useState(typeof navigator !== "undefined" ? navigator.onLine : true);
  const [syncStatus, setSyncStatus] = useState(
    !isSupabaseConfigured
      ? "local"
      : typeof navigator !== "undefined" && !navigator.onLine
      ? "offline"
      : "syncing"
  ); // "local" | "syncing" | "synced" | "error" | "offline"
  const isFlushingRef = useRef(false);

  const notify = useCallback((message) => {
    setToast({ message, id: uid() });
    setTimeout(() => setToast((t) => (t && t.message === message ? null : t)), 3200);
  }, []);

  // Carga bajo demanda de ventas históricas (referencia estable para useEffect en Reportes)
  const loadSalesRange = useCallback(async ({ startDate, endDate, limit } = {}) => {
    if (!isSupabaseConfigured) return [];
    try {
      const fetched = await supabaseService.getSales({ startDate, endDate, limit });
      if (fetched && fetched.length > 0) {
        setSales((prev) => {
          const fetchedMap = new Map(fetched.map((s) => [s.id, s]));
          const updated = prev.map((s) => fetchedMap.get(s.id) || s);
          const prevIds = new Set(prev.map((s) => s.id));
          const additions = fetched.filter((s) => !prevIds.has(s.id));
          return [...updated, ...additions].sort((a, b) => (a.date < b.date ? 1 : -1));
        });
      }
      return fetched;
    } catch (err) {
      console.error("Error al cargar rango de ventas:", err);
      return [];
    }
  }, [setSales]);

  // Procesa y vacía la cola de operaciones pendientes cuando hay conexión a internet
  const flushOutbox = useCallback(async () => {
    if (!isSupabaseConfigured || isFlushingRef.current) return { successCount: 0, remainingCount: 0 };
    if (typeof navigator !== "undefined" && !navigator.onLine) return { successCount: 0, remainingCount: outbox.length };
    if (!outbox || outbox.length === 0) return { successCount: 0, remainingCount: 0 };

    isFlushingRef.current = true;
    try {
      const snapshot = [...outbox];
      const succeededIds = new Set();
      const updatedFailures = new Map();
      const idRemap = new Map(); // localId -> serverUUID durante el mismo flush
      let successCount = 0;
      let lastError = null;

      const remapPayload = (payload) => {
        if (!payload || typeof payload !== "object") return payload;
        const next = { ...payload };
        if (next.customerId && idRemap.has(next.customerId)) next.customerId = idRemap.get(next.customerId);
        if (next.supplierId && idRemap.has(next.supplierId)) next.supplierId = idRemap.get(next.supplierId);
        if (next.productId && idRemap.has(next.productId)) next.productId = idRemap.get(next.productId);
        if (next.id && idRemap.has(next.id)) next.id = idRemap.get(next.id);
        if (Array.isArray(next.items)) {
          next.items = next.items.map((it) =>
            it?.productId && idRemap.has(it.productId) ? { ...it, productId: idRemap.get(it.productId) } : it
          );
        }
        return next;
      };

      for (const item of snapshot) {
        if (item.status === "failed_permanent") continue;
        const payload = remapPayload(item.payload);
        try {
          if (item.action === "createSale") {
            const dbSale = await supabaseService.createSale(payload);
            if (!dbSale?.id) throw new Error("Venta no confirmada por el servidor.");
            if (payload.id && dbSale.id !== payload.id) idRemap.set(payload.id, dbSale.id);
            setSales((prev) => prev.map((s) => (s.id === payload.id ? dbSale : s)));
          } else if (item.action === "voidSale") {
            await supabaseService.voidSale(payload.id);
          } else if (item.action === "addMovement") {
            const dbMov = await supabaseService.addMovement(payload);
            if (!dbMov?.id) throw new Error("Movimiento de stock no confirmado por el servidor.");
          } else if (item.action === "saveProduct") {
            const dbProd = await supabaseService.saveProduct(payload);
            if (dbProd?.id && payload.id && dbProd.id !== payload.id) idRemap.set(payload.id, dbProd.id);
          } else if (item.action === "saveCustomer") {
            const dbCust = await supabaseService.saveCustomer(payload);
            if (dbCust?.id && payload.id && dbCust.id !== payload.id) idRemap.set(payload.id, dbCust.id);
          } else if (item.action === "addPayment") {
            const dbPay = await supabaseService.addPayment(payload);
            if (!dbPay?.id) throw new Error("Pago no confirmado por el servidor.");
          } else if (item.action === "addCashMovement") {
            const dbCash = await supabaseService.addCashMovement(payload);
            if (!dbCash?.id) throw new Error("Movimiento de caja no confirmado por el servidor.");
          } else if (item.action === "saveSupplier") {
            const dbSupp = await supabaseService.saveSupplier(payload);
            if (dbSupp?.id && payload.id && dbSupp.id !== payload.id) idRemap.set(payload.id, dbSupp.id);
          } else if (item.action === "addSupplierPurchase") {
            await supabaseService.addSupplierPurchase(payload);
          } else if (item.action === "addSupplierPayment") {
            await supabaseService.addSupplierPayment(payload);
          } else if (item.action === "saveCashClosing") {
            await supabaseService.saveCashClosing(payload);
          }
          succeededIds.add(item.id);
          successCount++;
        } catch (itemErr) {
          lastError = itemErr;
          console.warn("Fallo al sincronizar ítem de outbox:", item.action, itemErr);
          const errCode = String(itemErr?.code || "");
          const attempts = (item.attempts || 0) + 1;
          const isPermanent =
            errCode === "23505" ||
            errCode === "23503" ||
            errCode === "22P02" ||
            errCode === "42501" ||
            errCode.startsWith("20") ||
            errCode === "P0001" ||
            attempts >= 5;

          updatedFailures.set(item.id, {
            ...item,
            payload,
            attempts,
            status: isPermanent ? "failed_permanent" : "pending",
            lastError: parseDatabaseError(itemErr),
          });

          if (typeof navigator !== "undefined" && !navigator.onLine) {
            break;
          }
        }
      }

      // Actualización funcional: preserva cualquier nueva operación encolada mientras corría el flush
      let remainingCount = 0;
      setOutbox((prev) => {
        const next = (prev || [])
          .filter((it) => !succeededIds.has(it.id))
          .map((it) => (updatedFailures.has(it.id) ? updatedFailures.get(it.id) : it));
        remainingCount = next.length;
        return next;
      });

      if (successCount > 0) {
        notify(`Sincronización: ${successCount} operación(es) enviada(s) a Supabase`);
        const [prods, custs, supps, suppPurchs, suppPymts] = await Promise.all([
          supabaseService.getProducts(),
          supabaseService.getCustomers(),
          isAdmin ? supabaseService.getSuppliers() : Promise.resolve([]),
          isAdmin ? supabaseService.getSupplierPurchases() : Promise.resolve([]),
          isAdmin ? supabaseService.getSupplierPayments() : Promise.resolve([]),
        ]);
        if (prods?.length) setProducts(prods);
        if (custs?.length) setCustomers(custs);
        if (isAdmin && supps?.length) setSuppliers(supps);
        if (isAdmin && suppPurchs?.length) setSupplierPurchases(suppPurchs);
        if (isAdmin && suppPymts?.length) setSupplierPayments(suppPymts);
      } else if (remainingCount > 0 && lastError) {
        notify(`Aviso: ${remainingCount} op. en cola (${parseDatabaseError(lastError)})`);
      }
      return { successCount, remainingCount, lastError };
    } catch (err) {
      console.error("Error en flushOutbox:", err);
      return { successCount: 0, remainingCount: outbox.length, lastError: err };
    } finally {
      isFlushingRef.current = false;
    }
  }, [isSupabaseConfigured, isAdmin, outbox, notify, setOutbox, setSales, setProducts, setCustomers, setSuppliers, setSupplierPurchases, setSupplierPayments]);

  // Auto-vaciar cola pendiente al iniciar la app si hay conexión y ya cargó IndexedDB
  useEffect(() => {
    if (!isSupabaseConfigured || !isOutboxLoaded || !isOnline) return;
    const hasPending = (outbox || []).some((it) => it.status !== "failed_permanent");
    if (hasPending) {
      flushOutbox();
    }
  }, [isOutboxLoaded, isOnline]);

  // Detector de conexión de red automático (Online / Offline)
  useEffect(() => {
    const handleOnline = () => {
      setIsOnline(true);
      setSyncStatus("syncing");
      notify("🌐 Conexión restablecida. Sincronizando cola de operaciones...");
      flushOutbox().then((res) => {
        setSyncStatus(res && res.remainingCount > 0 ? "error" : "synced");
      }).catch(() => {
        setSyncStatus("error");
      });
    };

    const handleOffline = () => {
      setIsOnline(false);
      setSyncStatus("offline");
      notify("📡 Sin conexión a internet. Operando en modo local seguro.");
    };

    window.addEventListener("online", handleOnline);
    window.addEventListener("offline", handleOffline);
    return () => {
      window.removeEventListener("online", handleOnline);
      window.removeEventListener("offline", handleOffline);
    };
  }, [flushOutbox, notify]);

  // Aislamiento de datos exclusivos de Administrador en terminales compartidas
  useEffect(() => {
    if (!isAdmin) {
      setSuppliers([]);
      setSupplierPurchases([]);
      setSupplierPayments([]);
      purgeAdminOnlyCache();
    }
  }, [isAdmin, setSuppliers, setSupplierPurchases, setSupplierPayments]);

  // Sincronización inicial y carga desde Supabase (PostgreSQL)
  useEffect(() => {
    if (!isSupabaseConfigured) return;

    let isMounted = true;
    async function initSupabase() {
      // Si el navegador está offline al iniciar, no esperar timeout de red
      if (typeof navigator !== "undefined" && !navigator.onLine) {
        if (isMounted) {
          setIsOnline(false);
          setSyncStatus("offline");
          notify("Iniciando en modo offline. Los datos se cargarán desde el almacenamiento local.");
        }
        return;
      }

      try {
        setSyncStatus("syncing");
        await supabaseService.seedCatalogIfEmpty();

        const settled = await Promise.allSettled([
          supabaseService.getProducts(),
          supabaseService.getCustomers(),
          supabaseService.getSales(),
          supabaseService.getPayments(),
          supabaseService.getMovements(),
          supabaseService.getCashMovements(),
          isAdmin ? supabaseService.getSuppliers() : Promise.resolve([]),
          isAdmin ? supabaseService.getSupplierPurchases() : Promise.resolve([]),
          isAdmin ? supabaseService.getSupplierPayments() : Promise.resolve([]),
          supabaseService.getBusinessSettings(),
          supabaseService.getCashClosings(),
          supabaseService.getActiveCashShift(),
        ]);

        const val = (idx, fallback = []) =>
          settled[idx]?.status === "fulfilled" && settled[idx].value != null ? settled[idx].value : fallback;

        const failedCount = settled.filter((r) => r.status === "rejected").length;
        if (failedCount > 0) {
          console.warn("Algunas tablas fallaron al cargar desde Supabase:", settled.filter((r) => r.status === "rejected"));
        }

        if (isMounted) {
          if (settled[0].status === "fulfilled") setProducts(val(0, []));
          if (settled[1].status === "fulfilled") setCustomers(val(1, []));
          if (settled[2].status === "fulfilled") setSales(val(2, []));
          if (settled[3].status === "fulfilled") setPayments(val(3, []));
          if (settled[4].status === "fulfilled") setMovements(val(4, []));
          if (settled[5].status === "fulfilled") setCashMovements(val(5, []));
          if (settled[6].status === "fulfilled") setSuppliers(isAdmin ? val(6, []) : []);
          if (settled[7].status === "fulfilled") setSupplierPurchases(isAdmin ? val(7, []) : []);
          if (settled[8].status === "fulfilled") setSupplierPayments(isAdmin ? val(8, []) : []);
          const bizSettings = val(9, null);
          if (bizSettings) setBusinessSettings((prev) => ({ ...DEFAULT_BUSINESS_SETTINGS, ...prev, ...bizSettings }));
          if (settled[10].status === "fulfilled") setCashClosings(val(10, []));
          if (settled[11].status === "fulfilled") setActiveShift(settled[11].value || null);
          setSyncStatus(failedCount === settled.length ? "error" : "synced");
        }
      } catch (err) {
        console.error("Error al sincronizar con Supabase:", err);
        if (isMounted) {
          setSyncStatus("error");
          notify("No se pudo conectar a Supabase. Operando con almacenamiento local.");
        }
      }
    }

    initSupabase();
    return () => {
      isMounted = false;
    };
  }, [isAdmin, notify, setProducts, setCustomers, setSales, setPayments, setMovements]);

  // Asegurar que productos existentes reciban categoría si no la tenían
  useEffect(() => {
    let needsUpdate = false;
    const seedMap = new Map(SEED_PRODUCTS.map((s) => [s.id, s.category]));
    const updated = products.map((p) => {
      if (p.category) return p;
      needsUpdate = true;
      const seedCat = seedMap.get(p.id);
      if (seedCat) return { ...p, category: seedCat };
      const n = (p.name || "").toLowerCase();
      let cat = "Vaca";
      if (n.includes("pollo")) cat = "Pollo";
      else if (n.includes("cerdo") || n.includes("pechito") || n.includes("bondiola")) cat = "Cerdo";
      else if (n.includes("chorizo") || n.includes("morcilla") || n.includes("salchicha")) cat = "Embutidos";
      else if (n.includes("chinchulin") || n.includes("molleja") || n.includes("higado") || n.includes("rinon")) cat = "Achuras";
      return { ...p, category: cat };
    });
    if (needsUpdate) {
      setProducts(updated);
    }
  }, [products, setProducts]);

  const shiftStock = (items, sign) =>
    setProducts((prev) =>
      prev.map((p) => {
        const hit = items.filter((i) => i.productId === p.id);
        if (!hit.length) return p;
        return { ...p, stock: round3(p.stock + sign * hit.reduce((s, i) => s + i.qty, 0)) };
      })
    );

  /* Saldos normalizados de clientes: lectura O(1) indexada sin recalcular decenas de miles de ventas */
  const balances = useMemo(() => {
    const b = {};
    for (const c of customers) {
      b[c.id] = Number(c.balance || 0);
    }
    return b;
  }, [customers]);

  const actions = {
    async completeSale({
      items,
      customerId,
      method,
      tendered,
      change,
      overrideCreditLimit = false,
      payments = null,
      discountAmount = 0,
      surchargeAmount = 0,
    }) {
      try {
        requireRole(["admin", "cajero"], "registrar ventas");
        const effectiveOverride = isAdmin ? Boolean(overrideCreditLimit) : false;
        const cleanDiscount = Math.max(0, Math.round(Number(discountAmount || 0)));
        const cleanSurcharge = Math.max(0, Math.round(Number(surchargeAmount || 0)));
        const hasSplitPayments = Array.isArray(payments) && payments.length > 0;
        const effectiveMethod = hasSplitPayments ? (payments.length === 1 ? payments[0].method : "Mixto") : method;

        // Validación de Dominio y Negocio
        const { validTotal: subtotalTotal, validTendered } = validateSaleData({
          items,
          method: hasSplitPayments ? payments[0].method : method,
          customerId,
          tendered: hasSplitPayments ? 0 : tendered,
        });

        const finalTotal = Math.max(1, Math.round(subtotalTotal - cleanDiscount + cleanSurcharge));
        const fiadoAmount = hasSplitPayments
          ? payments.filter((p) => p.method === "Fiado").reduce((s, p) => s + Number(p.amount || 0), 0)
          : effectiveMethod === "Fiado"
          ? finalTotal
          : 0;

        if (fiadoAmount > 0 && !customerId) {
          throw new ValidationError("Debe seleccionar un cliente para incluir un monto a Fiado.");
        }

        // Verificación estricta de cupo de fiado y riesgo crediticio
        if (fiadoAmount > 0 && customerId) {
          const cust = customers.find((c) => c.id === customerId);
          if (cust && cust.allowCredit === false && !effectiveOverride) {
            throw new ValidationError("Este cliente tiene las ventas a fiado inhabilitadas. Requiere autorización de supervisor.");
          }
          const creditLimit = Number(cust?.creditLimit || 0);
          const currentDebt = Number(cust?.balance || 0);
          if (creditLimit > 0 && (currentDebt + fiadoAmount) > creditLimit && !effectiveOverride) {
            throw new ValidationError(
              `Límite de fiado superado ($${creditLimit.toLocaleString("es-AR")}). Deuda: $${currentDebt.toLocaleString("es-AR")}, Fiado: $${fiadoAmount.toLocaleString("es-AR")}. Requiere clave de supervisor.`
            );
          }
        }

        // Regla estricta de negocio: no se puede vender con stock <= 0 ni superar el stock disponible
        const prodMap = new Map(products.map((p) => [p.id, p]));
        for (const it of items) {
          const prod = prodMap.get(it.productId);
          if (!prod) {
            throw new ValidationError(`Producto no encontrado en el catálogo: ${it.name || it.productId}`);
          }
          const currentStock = Math.round(Number(prod.stock || 0) * 1000) / 1000;
          if (currentStock <= 0 || Number(it.qty) > currentStock) {
            throw new ValidationError(
              `Stock insuficiente para "${prod.name}" (disponible: ${currentStock} ${prod.unit}, solicitado: ${it.qty} ${prod.unit}).`
            );
          }
        }

        // Congelar el costo unitario histórico de cada corte al momento de emitir el ticket
        const enrichedItems = items.map((it) => ({
          ...it,
          cost: it.cost != null ? Number(it.cost) : Number(prodMap.get(it.productId)?.cost || 0),
        }));

        const tempId = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid();
        const localSale = {
          id: tempId,
          date: new Date().toISOString(),
          items: enrichedItems,
          subtotal: subtotalTotal,
          discountAmount: cleanDiscount,
          surchargeAmount: cleanSurcharge,
          total: finalTotal,
          method: effectiveMethod,
          payments: hasSplitPayments ? payments : null,
          shiftId: activeShift?.id || null,
          customerId: customerId || null,
          tendered: validTendered || finalTotal,
          change: change && change >= 0 ? change : Math.max(0, (validTendered || finalTotal) - finalTotal),
        };

        setSales((p) => [localSale, ...p]);
        shiftStock(enrichedItems, -1);

        // Si hubo porción Fiado, registrar incremento de deuda de forma optimista inmediata
        if (fiadoAmount > 0 && customerId) {
          setCustomers((prev) =>
            prev.map((c) =>
              c.id === customerId ? { ...c, balance: (c.balance || 0) + fiadoAmount } : c
            )
          );
        }

        const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);

        if (isSupabaseConfigured && !isOffline) {
          try {
            const dbSale = await supabaseService.createSale({
              items: enrichedItems,
              customerId,
              method: effectiveMethod,
              tendered: localSale.tendered,
              change: localSale.change,
              clientMutationId: tempId,
              overrideCreditLimit: effectiveOverride,
              payments: hasSplitPayments ? payments : null,
              shiftId: activeShift?.id || null,
              discountAmount: cleanDiscount,
              surchargeAmount: cleanSurcharge,
            });
            if (dbSale) {
              setSales((prev) =>
                prev.map((s) => (s.id === tempId ? { ...s, id: dbSale.id, ticketNumber: dbSale.ticketNumber } : s))
              );
              if (fiadoAmount > 0 && customerId) {
                const custs = await supabaseService.getCustomers();
                if (custs.length) setCustomers(custs);
              }
              return { ...localSale, id: dbSale.id, ticketNumber: dbSale.ticketNumber };
            }
          } catch (err) {
            console.error("Error al persistir venta en Supabase:", err);
            const errCode = String(err?.code || "");
            const isServerBusinessRejection =
              errCode.startsWith("20") ||
              errCode === "42501" ||
              errCode.startsWith("22") ||
              errCode.startsWith("23") ||
              errCode === "P0001";

            if (isServerBusinessRejection) {
              // Revertir estado optimista si el servidor rechazó por regla de negocio o permisos
              setSales((prev) => prev.filter((s) => s.id !== tempId));
              shiftStock(enrichedItems, 1);
              if (fiadoAmount > 0 && customerId) {
                setCustomers((prev) =>
                  prev.map((c) =>
                    c.id === customerId ? { ...c, balance: Math.max(0, (c.balance || 0) - fiadoAmount) } : c
                  )
                );
              }
              throw err;
            }

            const parsed = parseDatabaseError(err);
            setOutbox((prev) => [
              ...prev,
              {
                id: uid(),
                action: "createSale",
                payload: { ...localSale, id: tempId, clientMutationId: tempId, overrideCreditLimit: effectiveOverride },
                createdAt: new Date().toISOString(),
              },
            ]);
            notify(`Venta guardada localmente y en cola (${parsed})`);
          }
        } else if (isSupabaseConfigured && isOffline) {
          setOutbox((prev) => [
            ...prev,
            {
              id: uid(),
              action: "createSale",
              payload: { ...localSale, id: tempId, clientMutationId: tempId, overrideCreditLimit: effectiveOverride },
              createdAt: new Date().toISOString(),
            },
          ]);
          notify("Venta guardada en mostrador (Modo offline)");
        }

        return localSale;
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async voidSale(id) {
      try {
        requireRole("admin", "anular ventas");
        if (!id) throw new ValidationError("Identificador de venta no válido.");
        const sale = sales.find((s) => s.id === id);
        if (!sale) throw new ValidationError("No se encontró la venta a anular.");
        if (sale.status === "voided") {
          throw new ValidationError("Esta venta ya fue anulada previamente.");
        }

        // Preservación contable: no eliminar físicamente el registro para auditoría
        setSales((p) =>
          p.map((s) =>
            s.id === id
              ? { ...s, status: "voided", voidedAt: new Date().toISOString() }
              : s
          )
        );
        shiftStock(sale.items, +1);

        // Si la venta anulada era a Fiado, restar la deuda del cliente de inmediato
        if (sale.method === "Fiado" && sale.customerId) {
          setCustomers((prev) =>
            prev.map((c) =>
              c.id === sale.customerId
                ? { ...c, balance: Math.max(0, (c.balance || 0) - sale.total) }
                : c
            )
          );
        }

        const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);

        if (isSupabaseConfigured && !isOffline) {
          try {
            await supabaseService.voidSale(id);
            const [prods, custs] = await Promise.all([
              supabaseService.getProducts(),
              supabaseService.getCustomers(),
            ]);
            if (prods.length) setProducts(prods);
            if (custs.length) setCustomers(custs);
          } catch (err) {
            console.error("Error al anular venta en Supabase:", err);
            setOutbox((prev) => [
              ...prev,
              { id: uid(), action: "voidSale", payload: { id }, createdAt: new Date().toISOString() },
            ]);
            notify("Venta anulada localmente (" + parseDatabaseError(err) + ")");
          }
        } else if (isSupabaseConfigured && isOffline) {
          setOutbox((prev) => [
            ...prev,
            { id: uid(), action: "voidSale", payload: { id }, createdAt: new Date().toISOString() },
          ]);
          notify("Anulación guardada en mostrador (Modo offline)");
        }
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async addMovement({ productId, type, qty, note, cost }) {
      try {
        requireRole(["admin", "stock"], "registrar movimientos de stock");
        const product = products.find((p) => p.id === productId);
        if (!product) throw new ValidationError("El corte o producto seleccionado no existe.");

        const { cleanQty, cleanCost } = validateMovementData({
          productId,
          type,
          qty,
          cost,
          currentStock: product.stock,
        });

        const delta = type === "compra" ? cleanQty : type === "merma" ? -cleanQty : round3(cleanQty - product.stock);
        setProducts((p) => p.map((x) => (x.id === productId ? { ...x, stock: round3(x.stock + delta) } : x)));
        const movId = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid();
        const newMov = {
          id: movId,
          date: new Date().toISOString(),
          productId,
          productName: product.name,
          unit: product.unit,
          type,
          delta,
          note: (note || "").trim(),
          cost: cleanCost,
        };
        setMovements((p) => [newMov, ...p]);

        const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);

        if (isSupabaseConfigured && !isOffline) {
          try {
            await supabaseService.addMovement({
              productId,
              type,
              qty: cleanQty,
              note: newMov.note,
              cost: cleanCost,
              clientMutationId: newMov.id,
            });
            const prods = await supabaseService.getProducts();
            if (prods.length) setProducts(prods);
          } catch (err) {
            console.error("Error al registrar movimiento en Supabase:", err);
            setOutbox((prev) => [
              ...prev,
              {
                id: uid(),
                action: "addMovement",
                payload: { productId, type, qty: cleanQty, note: newMov.note, cost: cleanCost, clientMutationId: newMov.id },
                createdAt: new Date().toISOString(),
              },
            ]);
            notify("Movimiento guardado localmente (" + parseDatabaseError(err) + ")");
          }
        } else if (isSupabaseConfigured && isOffline) {
          setOutbox((prev) => [
            ...prev,
            {
              id: uid(),
              action: "addMovement",
              payload: { productId, type, qty: cleanQty, note: newMov.note, cost: cleanCost, clientMutationId: newMov.id },
              createdAt: new Date().toISOString(),
            },
          ]);
          notify("Movimiento de stock guardado en mostrador (Modo offline)");
        }
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async saveProduct(prod) {
      try {
        requireRole(["admin", "stock"], "modificar productos");
        const { cleanName, cleanPrice, cleanMinStock, cleanUnit, cleanPlu, cleanBarcode } = validateProductData({
          name: prod.name,
          price: prod.price,
          minStock: prod.minStock,
          unit: prod.unit,
          plu: prod.plu,
          barcode: prod.barcode,
        });

        const validatedProd = {
          ...prod,
          name: cleanName,
          price: cleanPrice,
          cost: Math.max(0, Number(prod.cost || 0)),
          minStock: cleanMinStock,
          unit: cleanUnit,
          plu: cleanPlu,
          barcode: cleanBarcode,
          category: prod.category?.trim() || "Otros",
        };

        // Actualización optimista local
        setProducts((p) =>
          p.some((x) => x.id === validatedProd.id)
            ? p.map((x) => (x.id === validatedProd.id ? { ...x, ...validatedProd } : x))
            : [...p, validatedProd]
        );

        if (isSupabaseConfigured) {
          try {
            const saved = await supabaseService.saveProduct(validatedProd);
            if (saved) {
              setProducts((prev) => prev.map((x) => (x.id === validatedProd.id ? saved : x)));
            }
          } catch (err) {
            console.error("Error al guardar producto en Supabase:", err);
            setOutbox((prev) => [
              ...prev,
              { id: uid(), action: "saveProduct", payload: validatedProd, createdAt: new Date().toISOString() },
            ]);
            notify("Producto guardado localmente (" + parseDatabaseError(err) + ")");
          }
        }
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async deleteProduct(id) {
      try {
        requireRole("admin", "eliminar productos");
        if (!id) throw new ValidationError("Identificador de producto no válido.");
        setProducts((p) => p.filter((x) => x.id !== id));

        if (isSupabaseConfigured) {
          try {
            await supabaseService.deleteProduct(id);
          } catch (err) {
            console.error("Error al eliminar producto en Supabase:", err);
            notify("Error al eliminar en Supabase: " + parseDatabaseError(err));
            throw err;
          }
        }
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async bulkUpdatePrices({ categoryName = "Todas", type = "percentage", value = 0, roundTo = 10, targetField = "price" }) {
      requireRole("admin", "actualizar precios masivamente");
      const numVal = Number(value);
      if (isNaN(numVal) || numVal === 0) {
        throw new ValidationError("El valor de ajuste debe ser un número distinto de cero.");
      }

      if (isSupabaseConfigured) {
        try {
          const res = await supabaseService.bulkUpdatePrices({
            categoryName,
            type,
            value: numVal,
            roundTo: Number(roundTo),
            targetField,
          });

          // Recargar catálogo actualizado desde la base de datos
          const prods = await supabaseService.getProducts();
          if (prods && prods.length > 0) {
            setProducts(prods);
          }
          notify(`Precios actualizados en base de datos: ${res?.updatedCount || 0} cortes modificados.`);
          return res;
        } catch (err) {
          console.error("Error en rpc_bulk_update_prices:", err);
          const msg = parseDatabaseError(err);
          notify(`Error al actualizar precios: ${msg}`);
          throw err;
        }
      } else {
        // Fallback local en memoria / IndexedDB para modo offline
        const factor = Number(roundTo) > 1 ? Number(roundTo) : 1;
        const calcNew = (current) => {
          let v = type === "percentage" ? current * (1 + numVal / 100) : current + numVal;
          v = Math.round(v / factor) * factor;
          return Math.max(v, targetField === "cost" ? 0 : 1);
        };

        let count = 0;
        setProducts((prev) =>
          prev.map((p) => {
            const pCat = getProductCategory(p);
            const matches = categoryName === "Todas" || pCat.toLowerCase() === categoryName.toLowerCase();
            if (!matches) return p;

            count++;
            const newPrice = targetField === "cost" ? p.price : calcNew(p.price);
            const newCost = targetField === "price" ? p.cost : calcNew(p.cost || 0);
            return {
              ...p,
              price: newPrice,
              cost: newCost,
            };
          })
        );
        notify(`Precios actualizados localmente: ${count} cortes modificados.`);
        return { success: true, updatedCount: count };
      }
    },

    async saveCustomer(c) {
      try {
        requireRole(["admin", "cajero"], "gestionar clientes");
        const { cleanName, cleanDni, cleanPhone, cleanAddress } = validateCustomerData({
          name: c.name,
          dni: c.dni,
          phone: c.phone,
          address: c.address,
        });

        const validatedCust = {
          ...c,
          name: cleanName,
          dni: cleanDni,
          phone: cleanPhone,
          address: cleanAddress,
        };

        // Validar DNI único e irrepetible en cartera de clientes
        if (cleanDni) {
          const duplicate = customers.find(
            (x) => x.id !== validatedCust.id && x.dni && String(x.dni).replace(/[^\d]/g, "") === cleanDni
          );
          if (duplicate) {
            throw new ValidationError(
              `Ya existe un cliente registrado con el DNI ${cleanDni} (${duplicate.name}). El DNI no se puede repetir.`
            );
          }
        }

        const existedBefore = customers.some((x) => x.id === validatedCust.id);
        setCustomers((p) =>
          existedBefore
            ? p.map((x) => (x.id === validatedCust.id ? validatedCust : x))
            : [...p, validatedCust]
        );

        if (isSupabaseConfigured) {
          try {
            const saved = await supabaseService.saveCustomer(validatedCust);
            if (saved) {
              setCustomers((prev) => prev.map((x) => (x.id === validatedCust.id ? saved : x)));
            }
          } catch (err) {
            // Si PostgreSQL rechaza por DNI duplicado (23505), revertir alta optimista y alertar
            if (err?.code === "23505" && String(err?.message || "").toLowerCase().includes("dni")) {
              if (!existedBefore) {
                setCustomers((prev) => prev.filter((x) => x.id !== validatedCust.id));
              }
              throw new ValidationError(
                `Ya existe un cliente registrado con el DNI ${cleanDni}. El DNI es único y no se puede repetir.`
              );
            }
            console.error("Error al guardar cliente en Supabase:", err);
            setOutbox((prev) => [
              ...prev,
              { id: uid(), action: "saveCustomer", payload: validatedCust, createdAt: new Date().toISOString() },
            ]);
            notify("Cliente guardado localmente (" + parseDatabaseError(err) + ")");
          }
        }
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async deleteCustomer(id) {
      try {
        requireRole("admin", "eliminar clientes");
        if (!id) throw new ValidationError("Identificador de cliente no válido.");
        setCustomers((p) => p.filter((x) => x.id !== id));

        if (isSupabaseConfigured) {
          try {
            await supabaseService.deleteCustomer(id);
          } catch (err) {
            console.error("Error al eliminar cliente en Supabase:", err);
            notify("Error al eliminar en Supabase: " + parseDatabaseError(err));
            throw err;
          }
        }
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async addPayment({ customerId, amount, method }) {
      try {
        requireRole(["admin", "cajero"], "registrar pagos de fiados");
        const currentBal = balances[customerId] || 0;
        const { validAmount } = validatePaymentData({
          customerId,
          amount,
          method,
          balance: currentBal,
        });

        const localPaymentId = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid();
        const localP = {
          id: localPaymentId,
          date: new Date().toISOString(),
          customerId,
          amount: validAmount,
          method: method || "Efectivo",
        };
        setPayments((p) => [localP, ...p]);

        // Reducir la deuda en el cliente de forma inmediata y optimista
        setCustomers((prev) =>
          prev.map((c) =>
            c.id === customerId
              ? { ...c, balance: Math.max(0, (c.balance || 0) - validAmount) }
              : c
          )
        );

        const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);

        if (isSupabaseConfigured && !isOffline) {
          try {
            const dbPayment = await supabaseService.addPayment({
              customerId,
              amount: validAmount,
              method: localP.method,
              clientMutationId: localP.id,
            });
            if (dbPayment) {
              setPayments((prev) => prev.map((x) => (x.id === localP.id ? dbPayment : x)));
            }
            const custs = await supabaseService.getCustomers();
            if (custs.length) setCustomers(custs);
          } catch (err) {
            console.error("Error al registrar pago en Supabase:", err);
            setOutbox((prev) => [
              ...prev,
              {
                id: uid(),
                action: "addPayment",
                payload: { customerId, amount: validAmount, method: localP.method, clientMutationId: localP.id },
                createdAt: new Date().toISOString(),
              },
            ]);
            notify("Cobro guardado localmente (" + parseDatabaseError(err) + ")");
          }
        } else if (isSupabaseConfigured && isOffline) {
          setOutbox((prev) => [
            ...prev,
            {
              id: uid(),
              action: "addPayment",
              payload: { customerId, amount: validAmount, method: localP.method, clientMutationId: localP.id },
              createdAt: new Date().toISOString(),
            },
          ]);
          notify("Cobro guardado en mostrador (Modo offline)");
        }
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async saveCashClosing(closingData) {
      requireRole(["admin", "cajero"], "realizar cierres de caja");
      const localId = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid();
      const localClosing = {
        id: localId,
        ...closingData,
        date: closingData.closing_date || closingData.date || new Date().toISOString(),
      };
      setCashClosings((prev) => [localClosing, ...prev]);

      const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);
      if (isSupabaseConfigured && !isOffline) {
        try {
          const saved = await supabaseService.saveCashClosing(localClosing);
          if (saved?.id) {
            setCashClosings((prev) => prev.map((x) => (x.id === localId ? { ...x, id: saved.id } : x)));
          }
          notify("Cierre de caja Z guardado en la base de datos");
          return saved || localClosing;
        } catch (err) {
          console.error("Error al registrar cierre de caja en Supabase:", err);
          setOutbox((prev) => [
            ...prev,
            { id: uid(), action: "saveCashClosing", payload: localClosing, createdAt: new Date().toISOString() },
          ]);
          notify("Cierre Z guardado localmente y en cola (" + parseDatabaseError(err) + ")");
          return localClosing;
        }
      } else if (isSupabaseConfigured && isOffline) {
        setOutbox((prev) => [
          ...prev,
          { id: uid(), action: "saveCashClosing", payload: localClosing, createdAt: new Date().toISOString() },
        ]);
        notify("Cierre Z guardado localmente (Modo offline)");
        return localClosing;
      } else {
        notify("Cierre de caja Z registrado exitosamente");
        return localClosing;
      }
    },

    loadSalesRange,

    async syncWithSupabase() {
      if (!isSupabaseConfigured) {
        notify("Configurá tu VITE_SUPABASE_ANON_KEY en el archivo .env primero");
        return { success: false };
      }
      try {
        setSyncStatus("syncing");
        notify("Sincronizando con Supabase...");
        await flushOutbox();
        const settled = await Promise.allSettled([
          supabaseService.getProducts(),
          supabaseService.getCustomers(),
          supabaseService.getSales(),
          supabaseService.getPayments(),
          supabaseService.getMovements(),
          supabaseService.getCashMovements(),
          isAdmin ? supabaseService.getSuppliers() : Promise.resolve([]),
          isAdmin ? supabaseService.getSupplierPurchases() : Promise.resolve([]),
          isAdmin ? supabaseService.getSupplierPayments() : Promise.resolve([]),
          supabaseService.getBusinessSettings(),
          supabaseService.getCashClosings(),
        ]);
        const val = (idx, fallback = []) =>
          settled[idx]?.status === "fulfilled" && settled[idx].value != null ? settled[idx].value : fallback;

        if (settled[0].status === "fulfilled") setProducts(val(0, []));
        if (settled[1].status === "fulfilled") setCustomers(val(1, []));
        if (settled[2].status === "fulfilled") setSales(val(2, []));
        if (settled[3].status === "fulfilled") setPayments(val(3, []));
        if (settled[4].status === "fulfilled") setMovements(val(4, []));
        if (settled[5].status === "fulfilled") setCashMovements(val(5, []));
        if (settled[6].status === "fulfilled") setSuppliers(isAdmin ? val(6, []) : []);
        if (settled[7].status === "fulfilled") setSupplierPurchases(isAdmin ? val(7, []) : []);
        if (settled[8].status === "fulfilled") setSupplierPayments(isAdmin ? val(8, []) : []);
        const bizSettings = val(9, null);
        if (bizSettings) setBusinessSettings((prev) => ({ ...DEFAULT_BUSINESS_SETTINGS, ...prev, ...bizSettings }));
        if (settled[10].status === "fulfilled") setCashClosings(val(10, []));
        setSyncStatus("synced");
        notify("Base de datos sincronizada con éxito");
        return { success: true };
      } catch (err) {
        setSyncStatus("error");
        notify("Error al sincronizar: " + (err.message || "Fallo de conexión"));
        return { success: false, error: err };
      }
    },

    async syncAllLocalToSupabase() {
      requireRole("admin", "sincronizar el catálogo completo");
      if (!isSupabaseConfigured) {
        notify("Configurá tu VITE_SUPABASE_ANON_KEY en el archivo .env primero");
        return { success: false };
      }
      try {
        setSyncStatus("syncing");
        notify("Sincronizando cola pendiente y respaldando catálogo en Supabase...");

        // 1. Procesar toda la cola idempotente de transacciones financieras primero
        // (Nunca re-insertamos pagos ni egresos ya sincronizados para evitar duplicaciones)
        const flushRes = await flushOutbox();

        // 2. Sincronizar entidades maestras (upsert idempotente por UUID, sin pisar stock ni balance)
        let prodsUploaded = 0;
        for (const p of products) {
          try {
            await supabaseService.saveProduct(p);
            prodsUploaded++;
          } catch (e) {
            console.warn("Fallo al subir producto local:", p.name, e);
          }
        }

        let custsUploaded = 0;
        for (const c of customers) {
          try {
            await supabaseService.saveCustomer(c);
            custsUploaded++;
          } catch (e) {
            console.warn("Fallo al subir cliente local:", c.name, e);
          }
        }

        let suppsUploaded = 0;
        for (const s of suppliers) {
          try {
            await supabaseService.saveSupplier(s);
            suppsUploaded++;
          } catch (e) {
            console.warn("Fallo al subir proveedor local:", s.name, e);
          }
        }

        // 3. Descargar datos consolidados de la base de datos
        const [prods, custs, supps, suppPurchs, suppPymts, sls, pymts, movs, cashMovs] = await Promise.all([
          supabaseService.getProducts(),
          supabaseService.getCustomers(),
          supabaseService.getSuppliers(),
          supabaseService.getSupplierPurchases(),
          supabaseService.getSupplierPayments(),
          supabaseService.getSales(),
          supabaseService.getPayments(),
          supabaseService.getMovements(),
          supabaseService.getCashMovements(),
        ]);

        if (prods) setProducts(prods);
        if (custs) setCustomers(custs);
        if (supps) setSuppliers(supps);
        if (suppPurchs) setSupplierPurchases(suppPurchs);
        if (suppPymts) setSupplierPayments(suppPymts);
        if (sls) setSales(sls);
        if (pymts) setPayments(pymts);
        if (movs) setMovements(movs);
        if (cashMovs) setCashMovements(cashMovs);

        setSyncStatus("synced");
        notify(
          `✅ Sincronización segura: ${flushRes?.successCount || 0} op. enviadas, ${custsUploaded} clientes, ${prodsUploaded} cortes y ${suppsUploaded} proveedores respaldados.`
        );
        return { success: true };
      } catch (err) {
        setSyncStatus("error");
        notify("Error al subir datos locales: " + (err.message || "Fallo de conexión"));
        return { success: false, error: err };
      }
    },

    clearOutbox() {
      requireRole("admin", "vaciar la cola de sincronización");
      setOutbox([]);
      notify("Cola de sincronización vaciada.");
    },

    async resetLocalDatabase() {
      requireRole("admin", "reiniciar la base de datos local");
      try {
        setProducts([]);
        setCustomers([]);
        setSales([]);
        setPayments([]);
        setMovements([]);
        setCashMovements([]);
        setSuppliers([]);
        setSupplierPurchases([]);
        setSupplierPayments([]);
        setCashClosings([]);
        setOutbox([]);
        await idbClear();
        notify("✨ Sistema y almacenamiento local reiniciados como nuevo.");
      } catch (e) {
        console.error("Error al reiniciar datos locales:", e);
      }
    },

    async addCashMovement({ type, category, amount, note }) {
      try {
        requireRole(["admin", "cajero"], "registrar movimientos de caja");
        const cleanAmount = parsePositiveNumber(amount, "El importe del movimiento de caja");
        const cleanType = type === "ingreso" ? "ingreso" : "egreso";
        const localId = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid();
        const newMov = {
          id: localId,
          date: new Date().toISOString(),
          type: cleanType,
          category: category || "Varios",
          amount: cleanAmount,
          note: (note || "").trim(),
        };

        setCashMovements((prev) => [newMov, ...prev]);

        const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);

        if (isSupabaseConfigured && !isOffline) {
          try {
            const dbMov = await supabaseService.addCashMovement({
              type: cleanType,
              category: newMov.category,
              amount: cleanAmount,
              note: newMov.note,
              clientMutationId: localId,
            });
            if (dbMov) {
              setCashMovements((prev) => prev.map((x) => (x.id === localId ? dbMov : x)));
            }
          } catch (err) {
            console.error("Error al registrar movimiento de caja en Supabase:", err);
            setOutbox((prev) => [
              ...prev,
              {
                id: uid(),
                action: "addCashMovement",
                payload: { type: cleanType, category: newMov.category, amount: cleanAmount, note: newMov.note, clientMutationId: localId },
                createdAt: new Date().toISOString(),
              },
            ]);
            notify("Movimiento de caja guardado localmente");
          }
        } else if (isSupabaseConfigured && isOffline) {
          setOutbox((prev) => [
            ...prev,
            {
              id: uid(),
              action: "addCashMovement",
              payload: { type: cleanType, category: newMov.category, amount: cleanAmount, note: newMov.note, clientMutationId: localId },
              createdAt: new Date().toISOString(),
            },
          ]);
          notify("Movimiento de caja guardado en mostrador (Modo offline)");
        }
        notify(cleanType === "egreso" ? `Retiro registrado: -$${cleanAmount.toLocaleString("es-AR")}` : `Ingreso registrado: +$${cleanAmount.toLocaleString("es-AR")}`);
        return newMov;
      } catch (err) {
        const msg = err instanceof ValidationError ? err.message : parseDatabaseError(err);
        notify(msg);
        throw err;
      }
    },

    async saveBusinessSettings(nextSettings) {
      requireRole("admin", "modificar la configuración del comercio");
      const merged = {
        ...DEFAULT_BUSINESS_SETTINGS,
        ...businessSettings,
        ...nextSettings,
        businessName: (nextSettings?.businessName || DEFAULT_BUSINESS_SETTINGS.businessName).trim(),
      };
      setBusinessSettings(merged);

      const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);
      if (isSupabaseConfigured && !isOffline) {
        try {
          const saved = await supabaseService.saveBusinessSettings(merged);
          if (saved) setBusinessSettings(saved);
          notify("Configuración del local guardada en Supabase");
          return saved || merged;
        } catch (err) {
          console.warn("No se pudo guardar configuración en Supabase:", err);
          notify("Configuración guardada localmente (" + parseDatabaseError(err) + ")");
          return merged;
        }
      }
      notify("Configuración del local guardada");
      return merged;
    },

    exportAll() {
      requireRole("admin", "exportar respaldos");
      return JSON.stringify({
        version: 3,
        exportedAt: new Date().toISOString(),
        businessSettings,
        products,
        customers,
        sales,
        payments,
        movements,
        cashMovements,
        suppliers,
        supplierPurchases,
        supplierPayments,
        cashClosings,
      });
    },

    importAll(json) {
      requireRole("admin", "restaurar respaldos");
      if (typeof json !== "string" || json.length === 0 || json.length > 10 * 1024 * 1024) {
        throw new ValidationError("El archivo de respaldo no es válido o supera el tamaño máximo (10 MB).");
      }

      const d = JSON.parse(json, (key, value) => {
        if (key === "__proto__" || key === "constructor" || key === "prototype") {
          return undefined;
        }
        return value;
      });

      if (!d || typeof d !== "object" || Array.isArray(d)) {
        throw new ValidationError("Archivo de respaldo no válido.");
      }
      if (!Array.isArray(d.products) || !Array.isArray(d.sales)) {
        throw new ValidationError("Archivo de respaldo no válido: faltan colecciones obligatorias.");
      }

      const optionalArrays = [
        "customers",
        "payments",
        "movements",
        "cashMovements",
        "suppliers",
        "supplierPurchases",
        "supplierPayments",
        "cashClosings",
      ];
      for (const field of optionalArrays) {
        if (d[field] !== undefined && !Array.isArray(d[field])) {
          throw new ValidationError(`Archivo de respaldo corrupto en la colección "${field}".`);
        }
      }

      if (d.businessSettings && typeof d.businessSettings === "object" && !Array.isArray(d.businessSettings)) {
        const bs = d.businessSettings;
        setBusinessSettings({
          ...DEFAULT_BUSINESS_SETTINGS,
          businessName: String(bs.businessName || DEFAULT_BUSINESS_SETTINGS.businessName).trim().slice(0, 120),
          address: String(bs.address || "").trim().slice(0, 200),
          phone: String(bs.phone || "").trim().slice(0, 40),
          cuit: String(bs.cuit || "").trim().slice(0, 20),
          paymentAlias: String(bs.paymentAlias || "").trim().slice(0, 100),
          receiptFooter: String(bs.receiptFooter || DEFAULT_BUSINESS_SETTINGS.receiptFooter).trim().slice(0, 300),
          scaleMode: bs.scaleMode === "price" ? "price" : "weight",
          scalePrefix: ["20", "21", "22"].includes(bs.scalePrefix) ? bs.scalePrefix : "20",
        });
      }

      setProducts(d.products);
      setCustomers(d.customers || []);
      setSales(d.sales);
      setPayments(d.payments || []);
      setMovements(d.movements || []);
      setCashMovements(d.cashMovements || []);
      setSuppliers(d.suppliers || []);
      setSupplierPurchases(d.supplierPurchases || []);
      setSupplierPayments(d.supplierPayments || []);
      setCashClosings(d.cashClosings || []);
    },

    async saveSupplier(supp) {
      requireRole("admin", "gestionar proveedores");
      if (!supp.name || !supp.name.trim()) {
        throw new ValidationError("El nombre del proveedor es obligatorio.");
      }
      const localSupp = {
        id: supp.id || uid(),
        name: supp.name.trim(),
        cuitDni: (supp.cuitDni || "").trim(),
        phone: (supp.phone || "").trim(),
        category: supp.category || "Frigorífico",
        notes: (supp.notes || "").trim(),
        balance: supp.balance || 0,
        createdAt: supp.createdAt || new Date().toISOString(),
      };

      setSuppliers((prev) =>
        prev.some((x) => x.id === localSupp.id)
          ? prev.map((x) => (x.id === localSupp.id ? { ...x, ...localSupp } : x))
          : [...prev, localSupp]
      );

      const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);
      if (isSupabaseConfigured && !isOffline) {
        try {
          const res = await supabaseService.saveSupplier(localSupp);
          if (res?.id) {
            setSuppliers((prev) => prev.map((x) => (x.id === localSupp.id ? { ...x, id: res.id } : x)));
          }
          notify("Proveedor guardado en la base de datos");
        } catch (err) {
          console.error("Error al guardar proveedor en Supabase:", err);
          setOutbox((prev) => [
            ...prev,
            { id: uid(), action: "saveSupplier", payload: localSupp, createdAt: new Date().toISOString() },
          ]);
          notify("Proveedor guardado localmente (" + parseDatabaseError(err) + ")");
        }
      } else if (isSupabaseConfigured && isOffline) {
        setOutbox((prev) => [
          ...prev,
          { id: uid(), action: "saveSupplier", payload: localSupp, createdAt: new Date().toISOString() },
        ]);
        notify("Proveedor guardado en modo offline");
      } else {
        notify("Proveedor guardado exitosamente");
      }
      return localSupp;
    },

    async deleteSupplier(id) {
      requireRole("admin", "eliminar proveedores");
      if (!id) return;
      const target = suppliers.find((s) => s.id === id);
      if (target && Number(target.balance || 0) > 0) {
        throw new ValidationError(`No podés eliminar a "${target.name}" mientras tenga deuda pendiente.`);
      }
      setSuppliers((prev) => prev.filter((s) => s.id !== id));
      if (isSupabaseConfigured) {
        try {
          await supabaseService.deleteSupplier(id);
        } catch (err) {
          console.error("Error al eliminar proveedor:", err);
          throw err;
        }
      }
      notify("Proveedor eliminado");
    },

    async addSupplierPurchase({ supplierId, invoiceNumber, total, paidAmount, method, notes }) {
      requireRole("admin", "registrar compras a proveedores");
      const numTotal = Number(total);
      if (isNaN(numTotal) || numTotal <= 0) {
        throw new ValidationError("El importe total de la compra debe ser mayor a 0.");
      }
      const numPaid = Number(paidAmount || 0);
      if (numPaid < 0 || numPaid > numTotal) {
        throw new ValidationError("El pago no puede ser negativo ni superar el total.");
      }

      const localId = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid();
      const unpaid = numTotal - numPaid;
      const status = numPaid === numTotal ? "paid" : numPaid > 0 ? "partial" : "pending";

      const localPurchase = {
        id: localId,
        supplierId,
        invoiceNumber: (invoiceNumber || "").trim(),
        total: numTotal,
        paidAmount: numPaid,
        status,
        date: new Date().toISOString(),
        notes: (notes || "").trim(),
        clientMutationId: localId,
      };

      setSupplierPurchases((prev) => [localPurchase, ...prev]);

      // Incrementar saldo deudor con el proveedor
      if (unpaid > 0) {
        setSuppliers((prev) =>
          prev.map((s) => (s.id === supplierId ? { ...s, balance: (s.balance || 0) + unpaid } : s))
        );
      }

      // Si hubo pago inicial, registrarlo
      if (numPaid > 0) {
        const payId = uid();
        setSupplierPayments((prev) => [
          {
            id: payId,
            supplierId,
            purchaseId: localId,
            amount: numPaid,
            method: method || "Efectivo",
            date: new Date().toISOString(),
            notes: `Pago inicial factura ${localPurchase.invoiceNumber || "S/N"}`,
            clientMutationId: payId,
          },
          ...prev,
        ]);

        if (method === "Efectivo") {
          const supp = suppliers.find((s) => s.id === supplierId);
          setCashMovements((prev) => [
            {
              id: uid(),
              date: new Date().toISOString(),
              type: "egreso",
              category: "Proveedores",
              amount: numPaid,
              note: `Pago compra ${supp?.name || "Proveedor"} (Fact: ${localPurchase.invoiceNumber || "S/N"})`,
            },
            ...prev,
          ]);
        }
      }

      const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);
      if (isSupabaseConfigured && !isOffline) {
        try {
          await supabaseService.addSupplierPurchase({
            supplierId,
            invoiceNumber: localPurchase.invoiceNumber,
            total: numTotal,
            paidAmount: numPaid,
            method: method || "Efectivo",
            notes: localPurchase.notes,
            clientMutationId: localId,
          });
          const [supps, purchs] = await Promise.all([
            supabaseService.getSuppliers(),
            supabaseService.getSupplierPurchases(),
          ]);
          if (supps.length) setSuppliers(supps);
          if (purchs.length) setSupplierPurchases(purchs);
        } catch (err) {
          console.error("Error al registrar compra en Supabase:", err);
          setOutbox((prev) => [
            ...prev,
            { id: uid(), action: "addSupplierPurchase", payload: { ...localPurchase, method: method || "Efectivo" }, createdAt: new Date().toISOString() },
          ]);
          notify("Compra guardada localmente (" + parseDatabaseError(err) + ")");
        }
      } else if (isSupabaseConfigured && isOffline) {
        setOutbox((prev) => [
          ...prev,
          { id: uid(), action: "addSupplierPurchase", payload: { ...localPurchase, method: method || "Efectivo" }, createdAt: new Date().toISOString() },
        ]);
        notify("Compra registrada en modo offline");
      }
      notify("Compra a proveedor registrada correctamente");
      return localPurchase;
    },

    async addSupplierPayment({ supplierId, purchaseId, amount, method, notes }) {
      requireRole("admin", "registrar pagos a proveedores");
      const numAmt = Number(amount);
      if (isNaN(numAmt) || numAmt <= 0) {
        throw new ValidationError("El importe del pago debe ser mayor a 0.");
      }

      const localId = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function" ? crypto.randomUUID() : uid();
      const localPay = {
        id: localId,
        supplierId,
        purchaseId: purchaseId || null,
        amount: numAmt,
        method: method || "Efectivo",
        date: new Date().toISOString(),
        notes: (notes || "").trim(),
        clientMutationId: localId,
      };

      setSupplierPayments((prev) => [localPay, ...prev]);

      // Disminuir saldo adeudado
      setSuppliers((prev) =>
        prev.map((s) => (s.id === supplierId ? { ...s, balance: Math.max(0, (s.balance || 0) - numAmt) } : s))
      );

      // Si fue en efectivo, registrar egreso de caja
      if (method === "Efectivo") {
        const supp = suppliers.find((s) => s.id === supplierId);
        setCashMovements((prev) => [
          {
            id: uid(),
            date: new Date().toISOString(),
            type: "egreso",
            category: "Proveedores",
            amount: numAmt,
            note: `Pago a proveedor: ${supp?.name || "Proveedor"} (${localPay.notes || ""})`,
          },
          ...prev,
        ]);
      }

      const isOffline = !isOnline || (typeof navigator !== "undefined" && !navigator.onLine);
      if (isSupabaseConfigured && !isOffline) {
        try {
          await supabaseService.addSupplierPayment({
            supplierId,
            purchaseId,
            amount: numAmt,
            method: localPay.method,
            notes: localPay.notes,
            clientMutationId: localId,
          });
          const [supps, pymts] = await Promise.all([
            supabaseService.getSuppliers(),
            supabaseService.getSupplierPayments(),
          ]);
          if (supps.length) setSuppliers(supps);
          if (pymts.length) setSupplierPayments(pymts);
        } catch (err) {
          console.error("Error al registrar pago en Supabase:", err);
          setOutbox((prev) => [
            ...prev,
            { id: uid(), action: "addSupplierPayment", payload: localPay, createdAt: new Date().toISOString() },
          ]);
          notify("Pago guardado localmente (" + parseDatabaseError(err) + ")");
        }
      } else if (isSupabaseConfigured && isOffline) {
        setOutbox((prev) => [
          ...prev,
          { id: uid(), action: "addSupplierPayment", payload: localPay, createdAt: new Date().toISOString() },
        ]);
        notify("Pago guardado en modo offline");
      }
      notify(`Pago a proveedor registrado: -$${numAmt.toLocaleString("es-AR")}`);
      return localPay;
    },
    async openCashShift({ openingCash = 0, notes = "" } = {}) {
      requireRole(["admin", "cajero"], "abrir turno de caja");
      const cleanCash = Math.max(0, Math.round(Number(openingCash || 0)));
      if (isSupabaseConfigured) {
        const res = await supabaseService.openCashShift({ openingCash: cleanCash, notes });
        if (res?.id) {
          setActiveShift({
            id: res.id,
            openedAt: res.openedAt,
            openingCash: Number(res.openingCash || 0),
            openedBy: res.openedBy,
            status: "open",
            notes: notes || "",
          });
          notify(res.alreadyOpen ? "Ya había un turno de caja abierto." : `Turno abierto con fondo inicial de $${cleanCash.toLocaleString("es-AR")}`);
          return res;
        }
      }
      const localShift = { id: uid(), openedAt: new Date().toISOString(), openingCash: cleanCash, status: "open", notes: notes || "" };
      setActiveShift(localShift);
      notify(`Turno abierto localmente con fondo de $${cleanCash.toLocaleString("es-AR")}`);
      return localShift;
    },

    async closeCashShift({ shiftId, countedCash = 0, notes = "" }) {
      requireRole(["admin", "cajero"], "cerrar turno de caja");
      const cleanCounted = Math.max(0, Math.round(Number(countedCash || 0)));
      if (isSupabaseConfigured && shiftId) {
        const res = await supabaseService.closeCashShift({ shiftId, countedCash: cleanCounted, notes });
        setActiveShift(null);
        const closings = await supabaseService.getCashClosings().catch(() => []);
        if (closings.length) setCashClosings(closings);
        notify("Turno de caja cerrado y auditado.");
        return res;
      }
      setActiveShift(null);
      return { status: "closed", countedCash: cleanCounted };
    },

    parkTicket({ lines, customerId, method, label }) {
      if (!Array.isArray(lines) || lines.length === 0) return null;
      const ticket = {
        id: uid(),
        label: label || `Espera (${lines.length} ${lines.length === 1 ? "corte" : "cortes"})`,
        lines,
        customerId: customerId || "",
        method: method || "Efectivo",
        createdAt: new Date().toISOString(),
      };
      setHeldTickets((prev) => [ticket, ...(prev || [])].slice(0, 5));
      notify(`Ticket pausado en espera (${ticket.label})`);
      return ticket;
    },

    removeHeldTicket(id) {
      setHeldTickets((prev) => (prev || []).filter((t) => t.id !== id));
    },
  };

  const value = {
    products,
    customers,
    sales,
    payments,
    movements,
    cashMovements,
    suppliers,
    supplierPurchases,
    supplierPayments,
    cashClosings,
    heldTickets,
    activeShift,
    businessSettings: { ...DEFAULT_BUSINESS_SETTINGS, ...(businessSettings || {}) },
    balances,
    outbox,
    outboxCount: outbox ? outbox.length : 0,
    flushOutbox,
    isOnline,
    isAdmin,
    notify,
    syncStatus,
    isSupabaseConfigured,
    getAuditLogs: (limit) => supabaseService.getAuditLogs(limit),
    ...actions,
  };

  return (
    <ToastCtx.Provider value={toast}>
      <Ctx.Provider value={value}>{children}</Ctx.Provider>
    </ToastCtx.Provider>
  );
}

export { STORAGE_KEYS };
