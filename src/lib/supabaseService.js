import { isSupabaseConfigured, supabase } from "./supabase.js";
import { DEFAULT_CATEGORIES, SEED_PRODUCTS, round3 } from "./format.js";

const isUUID = (str) =>
  typeof str === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(str.trim());

/**
 * Servicio de sincronización y persistencia con Supabase (PostgreSQL)
 */
export const supabaseService = {
  // ==========================================================================
  // CATEGORÍAS Y PRODUCTOS
  // ==========================================================================
  async getCategories() {
    if (!isSupabaseConfigured) return [];
    const { data, error } = await supabase
      .from("categories")
      .select("*")
      .order("name", { ascending: true });

    if (error) throw error;
    return data || [];
  },

  async ensureCategories() {
    if (!isSupabaseConfigured) return [];
    let { data, error } = await supabase.from("categories").select("*");
    if (error) {
      console.error("Error al consultar categorías:", error);
      return [];
    }
    if (!data || data.length === 0) {
      const rows = DEFAULT_CATEGORIES.map((name) => ({ name }));
      const { data: inserted, error: insErr } = await supabase.from("categories").insert(rows).select();
      if (insErr) {
        console.error("Error al sembrar categorías iniciales:", insErr);
        return [];
      }
      return inserted || [];
    }
    return data;
  },

  async getProducts() {
    if (!isSupabaseConfigured) return [];
    const { data, error } = await supabase
      .from("products")
      .select("*, categories(id, name)")
      .eq("is_active", true)
      .order("name", { ascending: true });

    if (error) throw error;

    return (data || []).map((p) => ({
      id: p.id,
      name: p.name,
      category: p.categories?.name || "Vaca",
      categoryId: p.category_id,
      unit: p.unit,
      price: Number(p.price),
      cost: Number(p.cost || 0),
      stock: Number(p.stock || 0),
      minStock: Number(p.min_stock || 0),
      plu: p.plu !== undefined && p.plu !== null ? Number(p.plu) : null,
      barcode: p.barcode || null,
    }));
  },

  async saveProduct(p) {
    if (!isSupabaseConfigured) return null;

    // Obtener o asegurar la categoría
    const categories = await this.ensureCategories();
    const reqCatName = (p.category || "").trim().toLowerCase();
    
    // Búsqueda inteligente: exacto, o por contención (ej: 'achuras' coincide con 'Achuras y Menudencias' si no hay otra)
    let cat = categories.find((c) => c.name.toLowerCase() === reqCatName);
    if (!cat && reqCatName) {
      cat = categories.find((c) => c.name.toLowerCase().includes(reqCatName) || reqCatName.includes(c.name.toLowerCase()));
    }

    if (!cat && reqCatName) {
      const { data: newCat, error: catError } = await supabase
        .from("categories")
        .insert({ name: p.category.trim() })
        .select()
        .single();
      if (!catError && newCat) {
        cat = newCat;
      }
    }

    if (!cat && categories.length > 0) {
      cat = categories.find((c) => c.name.toLowerCase() === "vaca") || categories[0];
    }

    const isUpdate = isUUID(p.id);
    const payload = {
      name: p.name.trim(),
      category_id: cat.id,
      unit: p.unit || "kg",
      price: Number(p.price),
      cost: Number(p.cost || 0),
      min_stock: Number(p.minStock || 0),
      is_active: true,
      updated_at: new Date().toISOString(),
    };

    // Solo definir stock inicial al crear; en ediciones nunca sobrescribir el stock concurrente del mostrador
    if (isUpdate) {
      payload.id = p.id;
    } else {
      payload.stock = Number(p.stock || 0);
    }

    if (p.plu !== undefined) {
      payload.plu = p.plu !== null && p.plu !== "" ? Number(p.plu) : null;
    }
    if (p.barcode !== undefined) {
      payload.barcode = p.barcode ? String(p.barcode).trim() : null;
    }

    // Intentar upsert con columnas completas (si la tabla ya tiene plu/barcode)
    // Si la tabla en Supabase aún no tiene esas columnas, hacer fallback sin ellas para que nunca falle el guardado
    let savedData = null;
    try {
      const { data, error } = await supabase
        .from("products")
        .upsert(payload, { onConflict: "id" })
        .select("*, categories(id, name)")
        .single();
      if (!error && data) {
        savedData = data;
      } else if (error) {
        throw error;
      }
    } catch (upsertErr) {
      if (upsertErr.message?.includes("column") || upsertErr.code === "PGRST204" || upsertErr.code === "42703") {
        delete payload.plu;
        delete payload.barcode;
        const { data: fbData, error: fbErr } = await supabase
          .from("products")
          .upsert(payload, { onConflict: "id" })
          .select("*, categories(id, name)")
          .single();
        if (fbErr) throw fbErr;
        savedData = fbData;
      } else {
        throw upsertErr;
      }
    }

    return {
      id: savedData.id,
      name: savedData.name,
      category: savedData.categories?.name || p.category,
      categoryId: savedData.category_id,
      unit: savedData.unit,
      price: Number(savedData.price),
      cost: Number(savedData.cost || 0),
      stock: Number(savedData.stock || 0),
      minStock: Number(savedData.min_stock || 0),
      plu: savedData.plu !== undefined && savedData.plu !== null ? Number(savedData.plu) : p.plu || null,
      barcode: savedData.barcode || p.barcode || null,
    };
  },

  async deleteProduct(id) {
    if (!isSupabaseConfigured) return;
    if (!isUUID(id)) return;
    const { error } = await supabase
      .from("products")
      .update({ is_active: false })
      .eq("id", id);

    if (error) throw error;
  },

  async bulkUpdatePrices({ categoryName = "Todas", type = "percentage", value = 0, roundTo = 10, targetField = "price" }) {
    if (!isSupabaseConfigured) {
      return { success: false, offline: true };
    }

    const { data, error } = await supabase.rpc("rpc_bulk_update_prices", {
      p_category_name: categoryName,
      p_type: type,
      p_value: Number(value),
      p_round_to: Number(roundTo),
      p_target_field: targetField,
    });

    if (error) throw error;
    return data;
  },

  // ==========================================================================
  // CLIENTES Y CUENTAS CORRIENTES
  // ==========================================================================
  async getCustomers() {
    if (!isSupabaseConfigured) return [];
    const { data, error } = await supabase
      .from("customers")
      .select("*")
      .eq("is_active", true)
      .order("name", { ascending: true });

    if (error) throw error;

    return (data || []).map((c) => ({
      id: c.id,
      name: c.name,
      dni: c.dni || "",
      phone: c.phone || "",
      address: c.address || "",
      balance: Number(c.balance || 0),
      creditLimit: Number(c.credit_limit || 0),
      allowCredit: c.allow_credit !== false,
    }));
  },

  async saveCustomer(c) {
    if (!isSupabaseConfigured) return null;

    const isUpdate = isUUID(c.id);
    const payload = {
      name: c.name.trim(),
      dni: c.dni?.trim() || null,
      phone: c.phone?.trim() || null,
      address: c.address?.trim() || null,
      credit_limit: Number(c.creditLimit || 0),
      allow_credit: c.allowCredit !== false,
      is_active: true,
      updated_at: new Date().toISOString(),
    };

    // En ediciones nunca pisar el saldo adeudado (balance solo muta por RPCs transaccionales)
    if (isUpdate) {
      payload.id = c.id;
    } else {
      payload.balance = Number(c.balance || 0);
    }

    const { data, error } = await supabase
      .from("customers")
      .upsert(payload, { onConflict: "id" })
      .select()
      .single();

    if (error) throw error;
    return {
      id: data.id,
      name: data.name,
      dni: data.dni || "",
      phone: data.phone || "",
      address: data.address || "",
      balance: Number(data.balance || 0),
      creditLimit: Number(data.credit_limit || 0),
      allowCredit: data.allow_credit !== false,
    };
  },

  async deleteCustomer(id) {
    if (!isSupabaseConfigured) return;
    if (!isUUID(id)) return;
    const { error } = await supabase
      .from("customers")
      .update({ is_active: false })
      .eq("id", id);

    if (error) throw error;
  },

  async addPayment({ customerId, amount, method, clientMutationId }) {
    if (!isSupabaseConfigured) return null;

    // Si el customerId no es UUID, buscamos en DB por nombre o dni
    let validCustomerId = customerId;
    if (!isUUID(validCustomerId)) {
      const custs = await this.getCustomers();
      const found = custs.find((c) => c.id === customerId);
      if (found && isUUID(found.id)) validCustomerId = found.id;
      else return null;
    }

    // Cobro atómico exclusivo vía RPC en PostgreSQL con bloqueo de fila (sin fallback REST inseguro)
    const { data: rpcPay, error: rpcErr } = await supabase.rpc("rpc_add_payment", {
      p_customer_id: validCustomerId,
      p_amount: amount,
      p_method: method || "Efectivo",
      p_client_mutation_id: isUUID(clientMutationId) ? clientMutationId : null,
    });

    if (rpcErr) throw rpcErr;
    if (!rpcPay?.id) {
      throw new Error("El servidor no devolvió confirmación del pago.");
    }

    return {
      id: rpcPay.id,
      date: rpcPay.date || new Date().toISOString(),
      customerId: validCustomerId,
      amount: Number(rpcPay.amount),
      method: rpcPay.method,
      newBalance: rpcPay.newBalance !== undefined && rpcPay.newBalance !== null ? Number(rpcPay.newBalance) : undefined,
    };
  },

  async getPayments(options = {}) {
    if (!isSupabaseConfigured) return [];
    const { limit = 250 } = options;
    const { data, error } = await supabase
      .from("customer_payments")
      .select("*")
      .order("created_at", { ascending: false })
      .limit(limit);

    if (error) throw error;

    return (data || []).map((p) => ({
      id: p.id,
      date: p.created_at,
      customerId: p.customer_id,
      amount: Number(p.amount),
      method: p.method,
    }));
  },

  // ==========================================================================
  // VENTAS Y TICKETS DE MOSTRADOR
  // ==========================================================================
  async getSales(options = {}) {
    if (!isSupabaseConfigured) return [];
    const { limit = 250, startDate = null, endDate = null } = options;

    let query = supabase
      .from("sales")
      .select("*, sale_items(*)")
      .eq("status", "completed")
      .order("created_at", { ascending: false });

    if (startDate) {
      const startIso = startDate.includes("T") ? startDate : new Date(`${startDate}T00:00:00`).toISOString();
      query = query.gte("created_at", startIso);
    }
    if (endDate) {
      const endIso = endDate.includes("T") ? endDate : new Date(`${endDate}T23:59:59.999`).toISOString();
      query = query.lte("created_at", endIso);
    }
    if (limit && !startDate && !endDate) {
      query = query.limit(limit);
    }

    const { data, error } = await query;
    if (error) throw error;

    return (data || []).map((s) => ({
      id: s.id,
      ticketNumber: s.ticket_number,
      date: s.created_at,
      customerId: s.customer_id,
      method: s.method,
      total: Number(s.total),
      tendered: Number(s.tendered || 0),
      change: Number(s.change_returned || 0),
      items: (s.sale_items || []).map((i) => ({
        productId: i.product_id,
        name: i.product_name,
        unit: i.unit,
        price: Number(i.unit_price),
        cost: i.unit_cost != null ? Number(i.unit_cost) : undefined,
        qty: Number(i.quantity),
        total: Number(i.total_price != null ? i.total_price : Math.round(Number(i.quantity) * Number(i.unit_price))),
      })),
    }));
  },

  async createSale({
    items,
    customerId,
    method,
    tendered,
    change,
    clientMutationId,
    overrideCreditLimit = false,
    payments = null,
    shiftId = null,
    discountAmount = 0,
    surchargeAmount = 0,
  }) {
    if (!isSupabaseConfigured) return null;

    const subtotal = items.reduce((s, i) => s + i.total, 0);
    const total = Math.max(1, Math.round(subtotal - Number(discountAmount || 0) + Number(surchargeAmount || 0)));

    // Resolver customer_id si es necesario
    let validCustomerId = null;
    if (isUUID(customerId)) {
      validCustomerId = customerId;
    } else if (customerId) {
      const custs = await this.getCustomers();
      const match = custs.find((c) => c.id === customerId);
      if (match && isUUID(match.id)) validCustomerId = match.id;
    }

    const rpcParams = {
      p_customer_id: validCustomerId,
      p_method: method || "Efectivo",
      p_items: items,
      p_tendered: tendered || total,
      p_change: change || 0,
      p_client_mutation_id: isUUID(clientMutationId) ? clientMutationId : null,
      p_override_credit_limit: Boolean(overrideCreditLimit),
    };

    if (Array.isArray(payments) && payments.length > 0) rpcParams.p_payments = payments;
    if (isUUID(shiftId)) rpcParams.p_shift_id = shiftId;
    if (Number(discountAmount || 0) > 0) rpcParams.p_discount_amount = Number(discountAmount);
    if (Number(surchargeAmount || 0) > 0) rpcParams.p_surcharge_amount = Number(surchargeAmount);

    // Transacción atómica exclusiva vía RPC en PostgreSQL con Row Locking
    const { data: rpcResult, error: rpcError } = await supabase.rpc("rpc_process_sale", rpcParams);

    if (rpcError) throw rpcError;
    if (!rpcResult?.id) {
      throw new Error("El servidor no devolvió confirmación de la venta.");
    }

    return {
      id: rpcResult.id,
      ticketNumber: rpcResult.ticketNumber,
      date: rpcResult.date || new Date().toISOString(),
      customerId: validCustomerId,
      method: method || "Efectivo",
      subtotal: Number(rpcResult.subtotal ?? subtotal),
      discountAmount: Number(rpcResult.discountAmount ?? discountAmount ?? 0),
      surchargeAmount: Number(rpcResult.surchargeAmount ?? surchargeAmount ?? 0),
      total: Number(rpcResult.total || total),
      tendered: Number(rpcResult.tendered || total),
      change: Number(rpcResult.change || 0),
      payments: Array.isArray(payments) && payments.length > 0 ? payments : null,
      shiftId: rpcResult.shiftId || shiftId || null,
      items,
    };
  },

  async voidSale(saleId, reason = "Anulación desde mostrador") {
    if (!isSupabaseConfigured) return;
    if (!isUUID(saleId)) {
      throw new Error("ID de venta inválido para anular en el servidor.");
    }

    // Anulación atómica exclusiva vía RPC en PostgreSQL
    const { data: rpcRes, error: rpcErr } = await supabase.rpc("rpc_void_sale", {
      p_sale_id: saleId,
      p_reason: reason,
    });

    if (rpcErr) throw rpcErr;
    return rpcRes;
  },

  // ==========================================================================
  // INVENTARIO Y MOVIMIENTOS
  // ==========================================================================
  async getMovements() {
    if (!isSupabaseConfigured) return [];
    const { data, error } = await supabase
      .from("inventory_movements")
      .select("*, products(name, unit)")
      .order("created_at", { ascending: false })
      .limit(50);

    if (error) throw error;

    return (data || []).map((m) => ({
      id: m.id,
      date: m.created_at,
      productId: m.product_id,
      productName: m.products?.name || "Corte",
      unit: m.products?.unit || "kg",
      type: m.type,
      delta: Number(m.delta),
      note: m.note || "",
      cost: Number(m.total_cost || 0),
    }));
  },

  async addMovement({ productId, type, qty, note, cost, clientMutationId }) {
    if (!isSupabaseConfigured) return null;

    let validPid = productId;
    if (!isUUID(validPid)) {
      const dbProducts = await this.getProducts();
      const match = dbProducts.find((p) => p.id === productId || p.name.toLowerCase() === (note || "").toLowerCase());
      if (match && isUUID(match.id)) validPid = match.id;
      else return null;
    }

    // Movimiento atómico exclusivo vía RPC en PostgreSQL con bloqueo de fila (sin fallback REST)
    const { data: rpcMov, error: rpcErr } = await supabase.rpc("rpc_add_inventory_movement", {
      p_product_id: validPid,
      p_type: type,
      p_qty: qty,
      p_cost: cost || 0,
      p_note: note || "",
      p_client_mutation_id: isUUID(clientMutationId) ? clientMutationId : null,
    });

    if (rpcErr) throw rpcErr;
    if (!rpcMov?.id) {
      throw new Error("El servidor no devolvió confirmación del movimiento de stock.");
    }

    return {
      id: rpcMov.id,
      date: rpcMov.createdAt || new Date().toISOString(),
      productId: validPid,
      type,
      delta: Number(rpcMov.delta),
      cost: Number(cost || 0),
      note: note || "",
    };
  },

  // ==========================================================================
  // CIERRES DE CAJA (REPORTE Z) Y MOVIMIENTOS DE CAJA
  // ==========================================================================
  async getCashMovements(options = {}) {
    if (!isSupabaseConfigured) return [];
    const { limit = 100 } = options;
    const { data, error } = await supabase
      .from("cash_movements")
      .select("*")
      .order("created_at", { ascending: false })
      .limit(limit);

    if (error) {
      console.warn("No se pudieron cargar movimientos de caja:", error);
      throw error;
    }

    return (data || []).map((m) => ({
      id: m.id,
      date: m.created_at,
      type: m.type,
      category: m.category,
      amount: Number(m.amount),
      note: m.note || "",
      clientMutationId: m.client_mutation_id || null,
    }));
  },

  async addCashMovement({ type, category, amount, note, clientMutationId }) {
    if (!isSupabaseConfigured) return null;

    // Registro atómico exclusivo vía RPC en PostgreSQL (sin fallback REST)
    const { data: rpcMov, error: rpcErr } = await supabase.rpc("rpc_add_cash_movement", {
      p_type: type,
      p_category: category || "Varios",
      p_amount: amount,
      p_note: note || "",
      p_client_mutation_id: isUUID(clientMutationId) ? clientMutationId : null,
    });

    if (rpcErr) throw rpcErr;
    if (!rpcMov?.id) {
      throw new Error("El servidor no devolvió confirmación del movimiento de caja.");
    }

    return {
      id: rpcMov.id,
      date: rpcMov.createdAt || new Date().toISOString(),
      type: rpcMov.type,
      category: rpcMov.category,
      amount: Number(rpcMov.amount),
      note: rpcMov.note || "",
    };
  },

  async getAuditLogs(limit = 50) {
    if (!isSupabaseConfigured) return [];
    try {
      const { data, error } = await supabase.rpc("rpc_get_audit_logs", { p_limit: limit });
      if (!error && data) return data;
    } catch {}

    const { data, error } = await supabase
      .from("audit_logs")
      .select("*")
      .order("created_at", { ascending: false })
      .limit(limit);

    if (error) return [];
    return data || [];
  },

  async getCashClosings(options = {}) {
    if (!isSupabaseConfigured) return [];
    const { limit = 100 } = options;
    const { data, error } = await supabase
      .from("cash_closings")
      .select("*")
      .order("date", { ascending: false })
      .limit(limit);

    if (error) throw error;
    return (data || []).map((c) => ({
      id: c.id,
      date: c.date || c.created_at,
      closing_date: c.date || c.created_at,
      total_sales: Number(c.total_sales || 0),
      physical_cash: Number(c.cash_in_drawer || 0),
      cash_in_drawer: Number(c.cash_in_drawer || 0),
      cash_difference: Number(c.cash_difference || 0),
      ticket_count: Number(c.sales_count || 0),
      sales_count: Number(c.sales_count || 0),
      notes: c.notes || "",
    }));
  },

  async saveCashClosing(closingData) {
    if (!isSupabaseConfigured) return null;

    const periodLabel = closingData.period_label || "Cierre Z";
    const summaryNote =
      closingData.notes ||
      `Período: ${periodLabel} | Esperado: $${Math.round(closingData.expected_cash || 0)} | Líquido: $${Math.round(closingData.total_liquid || 0)} | Kilos: ${closingData.total_kilos || 0} kg`;
    const mutationId = isUUID(closingData.clientMutationId) ? closingData.clientMutationId : null;

    // 1. Preferir RPC atómica con auditoría e idempotencia (rpc_create_cash_closing)
    const { data: rpcData, error: rpcErr } = await supabase.rpc("rpc_create_cash_closing", {
      p_date: closingData.closing_date || closingData.date || new Date().toISOString(),
      p_total_sales: Number(closingData.total_sales || 0),
      p_cash_in_drawer: Number(closingData.physical_cash ?? closingData.cash_in_drawer ?? 0),
      p_cash_difference: Number(closingData.cash_difference || 0),
      p_sales_count: Number(closingData.ticket_count ?? closingData.sales_count ?? 0),
      p_notes: summaryNote,
      p_client_mutation_id: mutationId,
    });

    if (!rpcErr && rpcData) return rpcData;
    if (rpcErr && rpcErr.code !== "PGRST202" && !rpcErr.message?.includes("Could not find the function")) {
      throw rpcErr;
    }

    // 2. Solo si la RPC aún no fue aplicada en la BD destino, insertar con client_mutation_id
    const payload = {
      date: closingData.closing_date || closingData.date || new Date().toISOString(),
      total_sales: Number(closingData.total_sales || 0),
      cash_in_drawer: Number(closingData.physical_cash ?? closingData.cash_in_drawer ?? 0),
      cash_difference: Number(closingData.cash_difference || 0),
      sales_count: Number(closingData.ticket_count ?? closingData.sales_count ?? 0),
      notes: summaryNote,
    };
    if (mutationId) payload.client_mutation_id = mutationId;

    const { data, error } = await supabase
      .from("cash_closings")
      .insert(payload)
      .select()
      .single();

    if (error) throw error;
    return data;
  },

  // ==========================================================================
  // PROVEEDORES Y CUENTAS POR PAGAR
  // ==========================================================================
  async getSuppliers() {
    if (!isSupabaseConfigured) return [];
    const { data, error } = await supabase
      .from("suppliers")
      .select("*")
      .eq("is_active", true)
      .order("name", { ascending: true });

    if (error) throw error;
    return (data || []).map((s) => ({
      id: s.id,
      name: s.name,
      cuitDni: s.cuit_dni,
      phone: s.phone,
      category: s.category,
      balance: Number(s.balance || 0),
      notes: s.notes,
      createdAt: s.created_at,
    }));
  },

  async saveSupplier({ name, cuitDni, phone, category, notes, id }) {
    if (!isSupabaseConfigured) return null;
    const { data, error } = await supabase.rpc("rpc_save_supplier", {
      p_name: name.trim(),
      p_cuit_dni: cuitDni || "",
      p_phone: phone || "",
      p_category: category || "Frigorífico",
      p_notes: notes || "",
      p_id: isUUID(id) ? id : null,
    });

    if (error) throw error;
    return data;
  },

  async getSupplierPurchases(options = {}) {
    if (!isSupabaseConfigured) return [];
    const { limit = 250 } = options;
    const { data, error } = await supabase
      .from("supplier_purchases")
      .select("*, suppliers(name)")
      .order("created_at", { ascending: false })
      .limit(limit);

    if (error) throw error;
    return (data || []).map((p) => ({
      id: p.id,
      supplierId: p.supplier_id,
      supplierName: p.suppliers?.name || "Proveedor",
      invoiceNumber: p.invoice_number,
      date: p.date || p.created_at,
      total: Number(p.total || 0),
      paidAmount: Number(p.paid_amount || 0),
      status: p.status || "pending",
      notes: p.notes,
      clientMutationId: p.client_mutation_id,
      createdAt: p.created_at,
    }));
  },

  async addSupplierPurchase({ supplierId, invoiceNumber, total, paidAmount, method, notes, clientMutationId }) {
    if (!isSupabaseConfigured) return null;
    const { data, error } = await supabase.rpc("rpc_add_supplier_purchase", {
      p_supplier_id: supplierId,
      p_invoice_number: invoiceNumber || "",
      p_total: Number(total),
      p_paid_amount: Number(paidAmount || 0),
      p_method: method || "Efectivo",
      p_notes: notes || "",
      p_client_mutation_id: isUUID(clientMutationId) ? clientMutationId : null,
    });

    if (error) throw error;
    return data;
  },

  async getSupplierPayments(options = {}) {
    if (!isSupabaseConfigured) return [];
    const { limit = 250 } = options;
    const { data, error } = await supabase
      .from("supplier_payments")
      .select("*, suppliers(name)")
      .order("created_at", { ascending: false })
      .limit(limit);

    if (error) throw error;
    return (data || []).map((p) => ({
      id: p.id,
      supplierId: p.supplier_id,
      supplierName: p.suppliers?.name || "Proveedor",
      purchaseId: p.purchase_id,
      amount: Number(p.amount || 0),
      method: p.method || "Efectivo",
      date: p.date || p.created_at,
      notes: p.notes,
      clientMutationId: p.client_mutation_id,
      createdAt: p.created_at,
    }));
  },

  async addSupplierPayment({ supplierId, purchaseId, amount, method, notes, clientMutationId }) {
    if (!isSupabaseConfigured) return null;
    const { data, error } = await supabase.rpc("rpc_add_supplier_payment", {
      p_supplier_id: supplierId,
      p_purchase_id: isUUID(purchaseId) ? purchaseId : null,
      p_amount: Number(amount),
      p_method: method || "Efectivo",
      p_notes: notes || "",
      p_client_mutation_id: isUUID(clientMutationId) ? clientMutationId : null,
    });

    if (error) throw error;
    return data;
  },

  async deleteSupplier(id) {
    if (!isSupabaseConfigured) return;
    if (!isUUID(id)) return;
    const { error } = await supabase
      .from("suppliers")
      .update({ is_active: false })
      .eq("id", id);

    if (error) throw error;
  },

  // ==========================================================================
  // TURNOS DE CAJA (APERTURA / CIERRE CON FONDO INICIAL Y ARQUEO CIEGO)
  // ==========================================================================
  async getActiveCashShift() {
    if (!isSupabaseConfigured) return null;
    try {
      const { data, error } = await supabase
        .from("cash_shifts")
        .select("*")
        .eq("status", "open")
        .order("opened_at", { ascending: false })
        .limit(1)
        .maybeSingle();
      if (error || !data) return null;
      return {
        id: data.id,
        openedBy: data.opened_by,
        openedAt: data.opened_at,
        openingCash: Number(data.opening_cash || 0),
        status: data.status,
        notes: data.notes || "",
      };
    } catch {
      return null;
    }
  },

  async openCashShift({ openingCash = 0, notes = "" } = {}) {
    if (!isSupabaseConfigured) return null;
    const { data, error } = await supabase.rpc("rpc_open_cash_shift", {
      p_opening_cash: Number(openingCash || 0),
      p_notes: (notes || "").trim(),
    });
    if (error) throw error;
    return data;
  },

  async closeCashShift({ shiftId, countedCash = 0, notes = "" }) {
    if (!isSupabaseConfigured) return null;
    const { data, error } = await supabase.rpc("rpc_close_cash_shift", {
      p_shift_id: shiftId,
      p_counted_cash: Number(countedCash || 0),
      p_notes: (notes || "").trim(),
    });
    if (error) throw error;
    return data;
  },

  // ==========================================================================
  // CONFIGURACIÓN DEL LOCAL Y BALANZA
  // ==========================================================================
  async getBusinessSettings() {
    if (!isSupabaseConfigured) return null;
    try {
      const { data, error } = await supabase
        .from("business_settings")
        .select("*")
        .eq("id", 1)
        .single();
      if (error || !data) return null;
      return {
        businessName: data.business_name || "Mi Carnicería",
        address: data.address || "",
        phone: data.phone || "",
        cuit: data.cuit || "",
        paymentAlias: data.payment_alias || "",
        receiptFooter:
          data.receipt_footer ||
          "Comprobante interno no válido como factura. ¡Gracias por su compra!",
        scaleMode: data.scale_mode === "price" ? "price" : "weight",
        scalePrefix: ["20", "21", "22"].includes(data.scale_prefix) ? data.scale_prefix : "20",
        cashDiscountPct: Number(data.cash_discount_pct || 0),
        cardSurchargePct: Number(data.card_surcharge_pct || 0),
      };
    } catch {
      return null;
    }
  },

  async saveBusinessSettings(settings) {
    if (!isSupabaseConfigured) return null;
    const businessName = (settings.businessName || "").trim();
    if (!businessName || businessName.length > 120) {
      throw new Error("El nombre del comercio es obligatorio y no puede superar los 120 caracteres.");
    }
    const payload = {
      id: 1,
      business_name: businessName,
      address: (settings.address || "").trim().slice(0, 200),
      phone: (settings.phone || "").trim().slice(0, 40),
      cuit: (settings.cuit || "").trim().slice(0, 20),
      payment_alias: (settings.paymentAlias || "").trim().slice(0, 100),
      receipt_footer: (
        settings.receiptFooter ||
        "Comprobante interno no válido como factura. ¡Gracias por su compra!"
      )
        .trim()
        .slice(0, 300),
      scale_mode: settings.scaleMode === "price" ? "price" : "weight",
      scale_prefix: ["20", "21", "22"].includes(settings.scalePrefix) ? settings.scalePrefix : "20",
      cash_discount_pct: Math.min(50, Math.max(0, Number(settings.cashDiscountPct || 0))),
      card_surcharge_pct: Math.min(50, Math.max(0, Number(settings.cardSurchargePct || 0))),
      updated_at: new Date().toISOString(),
    };

    let saved = null;
    const { data, error } = await supabase
      .from("business_settings")
      .upsert(payload, { onConflict: "id" })
      .select()
      .single();

    if (error && (error.code === "PGRST204" || error.code === "42703")) {
      delete payload.cash_discount_pct;
      delete payload.card_surcharge_pct;
      const retry = await supabase
        .from("business_settings")
        .upsert(payload, { onConflict: "id" })
        .select()
        .single();
      if (retry.error) throw retry.error;
      saved = retry.data;
    } else if (error) {
      throw error;
    } else {
      saved = data;
    }

    return {
      businessName: saved.business_name,
      address: saved.address || "",
      phone: saved.phone || "",
      cuit: saved.cuit || "",
      paymentAlias: saved.payment_alias || "",
      receiptFooter: saved.receipt_footer || "",
      scaleMode: saved.scale_mode,
      scalePrefix: saved.scale_prefix,
      cashDiscountPct: Number(saved.cash_discount_pct ?? settings.cashDiscountPct ?? 0),
      cardSurchargePct: Number(saved.card_surcharge_pct ?? settings.cardSurchargePct ?? 0),
    };
  },

  // ==========================================================================
  // SEMBRADO INICIAL
  // ==========================================================================
  async seedCatalogIfEmpty() {
    if (!isSupabaseConfigured) return;
    try {
      // Asegura las categorías estructurales indispensables para clasificar cortes
      await this.ensureCategories();
    } catch (e) {
      console.warn("No se pudieron verificar las categorías en Supabase:", e);
    }
  },
};


