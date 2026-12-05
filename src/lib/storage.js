import { useEffect, useRef, useState } from "react";
import { idbGet, idbSet, purgeSensitiveLocalStorage } from "./idb.js";

const PREFIX = "ca:";

export const STORAGE_KEYS = [
  "products",
  "customers",
  "sales",
  "payments",
  "movements",
  "sync_outbox",
  "cash_movements",
  "suppliers",
  "supplier_purchases",
  "supplier_payments",
  "cash_closings",
  "business_settings",
];

// Limpieza automática inmediata de datos comerciales o sensibles residuales de localStorage
if (typeof window !== "undefined") {
  purgeSensitiveLocalStorage();
}

/**
 * Hook de almacenamiento estrictamente reservado para preferencias cosméticas de UI
 * (ej: tema visual 'dark' | 'light').
 * NUNCA debe utilizarse para credenciales, clientes, inventario ni dinero.
 */
export function useStored(key, initial) {
  // Solo se permiten claves cosméticas explícitas en localStorage
  const ALLOWED_LOCAL_KEYS = ["theme"];
  if (!ALLOWED_LOCAL_KEYS.includes(key)) {
    console.warn(`[Seguridad] Se bloqueó el intento de guardar clave no cosmética en localStorage: "${key}".`);
  }

  const [value, setValue] = useState(() => {
    try {
      if (!ALLOWED_LOCAL_KEYS.includes(key)) return initial;
      const raw = localStorage.getItem(PREFIX + key);
      return raw ? JSON.parse(raw) : initial;
    } catch {
      return initial;
    }
  });

  useEffect(() => {
    try {
      if (!ALLOWED_LOCAL_KEYS.includes(key)) return;
      localStorage.setItem(PREFIX + key, JSON.stringify(value));
    } catch {
      // Ignorar fallos de cuota para preferencias cosméticas
    }
  }, [key, value]);

  return [value, setValue];
}

/**
 * Hook de almacenamiento asíncrono en IndexedDB (sandbox seguro del navegador)
 * para operar como réplica offline/local sin contaminar localStorage.
 */
export function useIndexedCollection(key, initialValue, { immediate = false } = {}) {
  const [value, setValueState] = useState(initialValue);
  const [isLoaded, setIsLoaded] = useState(false);
  const hasExternalWriteRef = useRef(false);
  const debounceTimerRef = useRef(null);

  const setValue = useRef((next) => {
    hasExternalWriteRef.current = true;
    setValueState((prev) => {
      const resolved = typeof next === "function" ? next(prev) : next;
      if (immediate) {
        idbSet(key, resolved);
      }
      return resolved;
    });
  }).current;

  // Carga asíncrona exclusiva desde IndexedDB al montar
  // Si hubo escrituras antes de hidratar, en sync_outbox fusionamos para no perder ítems previos.
  useEffect(() => {
    let isMounted = true;
    async function loadFromIndexedDB() {
      try {
        const stored = await idbGet(key, initialValue);
        if (isMounted) {
          if (stored !== undefined && stored !== null) {
            if (!hasExternalWriteRef.current) {
              setValueState(stored);
            } else if (key === "sync_outbox" && Array.isArray(stored) && stored.length > 0) {
              setValueState((prev) => {
                const existingIds = new Set((prev || []).map((i) => i.id));
                const merged = [...stored.filter((i) => !existingIds.has(i.id)), ...(prev || [])];
                idbSet(key, merged);
                return merged;
              });
            }
          }
          setIsLoaded(true);
        }
      } catch (err) {
        console.warn(`Error al leer colección ${key} de IndexedDB:`, err);
        if (isMounted) setIsLoaded(true);
      }
    }
    loadFromIndexedDB();
    return () => {
      isMounted = false;
    };
  }, [key]);

  // Persistencia hacia IndexedDB tras modificaciones (inmediata para outbox, diferida para catálogos)
  useEffect(() => {
    if (!isLoaded) return;

    if (immediate) {
      idbSet(key, value);
      return;
    }

    if (debounceTimerRef.current) {
      clearTimeout(debounceTimerRef.current);
    }

    debounceTimerRef.current = setTimeout(() => {
      idbSet(key, value);
    }, 250);

    return () => {
      if (debounceTimerRef.current) clearTimeout(debounceTimerRef.current);
    };
  }, [key, value, isLoaded, immediate]);

  return [value, setValue, isLoaded];
}
