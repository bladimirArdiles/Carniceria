# Carnicería Mostrador — Sistema de Gestión POS & Inventario

Aplicación web progresiva (PWA) para gestión integral de mostrador, stock, clientes (cuenta corriente/fiado), proveedores, caja y reportes de una carnicería. Diseñada para PC o tablet de mostrador con soporte **offline-first** (IndexedDB + cola de sincronización) y backend transaccional en **Supabase (PostgreSQL + Auth + RLS + RPCs)**.

## Arquitectura y modelo de despliegue

- **Modelo comercial:** Single-tenant (1 proyecto de Supabase dedicado por cada carnicería cliente).
- **Frontend:** React 19 + Vite 8 + Tailwind CSS 4 + PWA (`public/sw.js`).
- **Backend / Persistencia:** Supabase Auth, PostgREST, Row Level Security (RLS) y funciones RPC `SECURITY DEFINER` atómicas e idempotentes.
- **Resiliencia offline:** Caché local en IndexedDB (`src/lib/idb.js`) y cola `sync_outbox` con persistencia inmediata, remapeo de UUIDs y manejo de errores permanentes.
- **Roles:**
  - `admin`: acceso total (precios, costos, anulaciones, proveedores, usuarios, configuración y auditoría).
  - `cajero`: mostrador/POS, cobro de fiados, egresos de caja y cierre Z.
  - `stock`: lectura de catálogo y movimientos de inventario (compra, merma, ajuste/conteo balanza).

## Puesta en marcha local

```bash
npm install
cp .env.example .env   # completar VITE_SUPABASE_URL y VITE_SUPABASE_ANON_KEY
npm run dev            # desarrollo en red local
npm test               # ejecutar suite de pruebas unitarias
npm run build          # compilar bundle de producción en dist/
```

Requiere **Node.js 20+**.

## Variables de entorno

Definir en `.env` (desarrollo) y en las variables de entorno de Vercel (producción):

```env
VITE_SUPABASE_URL=https://TU-PROYECTO.supabase.co
VITE_SUPABASE_ANON_KEY=TU_ANON_KEY_AQUI
```

## Despliegue de un nuevo cliente (1 proyecto Supabase por carnicería)

1. Crear un proyecto nuevo en Supabase y configurar Auth (desactivar confirmación de email si creás empleados desde la pantalla de Configuración).
2. Ejecutar los scripts SQL en el **SQL Editor** en orden:
   1. Esquema base de tablas + `supabase/schema_and_rpc.sql` (o dump base del proyecto).
   2. `supabase/settings_and_users.sql` y `supabase/unique_customer_dni.sql`.
   3. `supabase/phase0_security_and_hardening.sql` (RLS endurecida, bloqueo de stock `<= 0` y RPCs atómicas).
   4. `supabase/phase1_indexes_and_constraints.sql` (índices de rendimiento, restricciones `CHECK` y RPC de pagos a proveedores).
3. Desplegar el frontend en Vercel configurando `VITE_SUPABASE_URL` y `VITE_SUPABASE_ANON_KEY` del cliente.

## Reglas clave de operación

- **Stock estricto:** no se permiten ventas con stock `<= 0` ni por encima del stock disponible (validado en Mostrador, Store y `rpc_process_sale`).
- **Balanza EAN-13:** soporta etiquetas pesadas por peso o importe (prefijos `20`/`21`/`22`) y códigos de barras directos (numéricos o alfanuméricos).
- **Cierre Z:** calcula sobre todas las ventas y movimientos del período, exige arqueo físico de gaveta, persiste vía `rpc_create_cash_closing` con auditoría e imprime en formato térmico.
