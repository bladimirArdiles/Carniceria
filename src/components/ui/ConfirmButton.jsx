import { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { Trash, Warning, X } from "@phosphor-icons/react";

/**
 * Botón destructivo con modal de advertencia y consecuencias claras antes de eliminar.
 * Si no se pasan `confirmTitle` ni `consequences`, usa confirmación modal estándar de seguridad.
 */
export default function ConfirmButton({
  onConfirm,
  label = "Eliminar",
  text,
  children,
  disabled,
  className = "",
  confirmTitle,
  confirmMessage,
  consequences = [],
  confirmActionText = "Sí, eliminar",
}) {
  const [open, setOpen] = useState(false);

  useEffect(() => {
    if (!open) return;
    const onKey = (e) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopImmediatePropagation();
        setOpen(false);
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [open]);

  const handleConfirm = () => {
    setOpen(false);
    onConfirm?.();
  };

  return (
    <>
      <button
        type="button"
        aria-label={label}
        disabled={disabled}
        onClick={() => setOpen(true)}
        className={
          "inline-flex h-12 shrink-0 items-center justify-center gap-2 rounded-2xl border-2 border-zinc-300 bg-white px-4 text-sm font-bold text-zinc-950 transition hover:border-red-400 hover:bg-red-50 hover:text-red-700 active:scale-95 disabled:opacity-40 dark:border-zinc-700 dark:bg-zinc-900 dark:text-zinc-50 dark:hover:border-red-800 dark:hover:bg-red-950/40 dark:hover:text-red-300 " +
          className
        }
      >
        {children ? (
          children
        ) : (
          <>
            <Trash size={20} weight="bold" />
            {text}
          </>
        )}
      </button>

      {open &&
        typeof document !== "undefined" &&
        createPortal(
          <div
            role="alertdialog"
            aria-modal="true"
            aria-labelledby="confirm-delete-title"
            className="fixed inset-0 z-[70] flex items-center justify-center bg-zinc-950/75 p-4 backdrop-blur-sm"
            onMouseDown={(e) => e.target === e.currentTarget && setOpen(false)}
          >
            <div className="w-full max-w-md overflow-hidden rounded-3xl border-2 border-red-500/30 bg-white shadow-2xl dark:border-red-900/60 dark:bg-zinc-900">
              <div className="flex items-start justify-between gap-3 border-b border-zinc-200 p-5 dark:border-zinc-800">
                <div className="flex items-center gap-3">
                  <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-red-500/15 text-red-600 dark:text-red-400">
                    <Warning size={26} weight="fill" />
                  </div>
                  <div>
                    <h3 id="confirm-delete-title" className="text-lg font-extrabold tracking-tight text-zinc-950 dark:text-zinc-50">
                      {confirmTitle || `¿${label}?`}
                    </h3>
                    <p className="text-xs font-semibold text-red-700 dark:text-red-400">
                      Advertencia — Revisá las consecuencias antes de continuar
                    </p>
                  </div>
                </div>
                <button
                  type="button"
                  onClick={() => setOpen(false)}
                  aria-label="Cancelar"
                  className="btn-icon size-9"
                >
                  <X size={18} weight="bold" />
                </button>
              </div>

              <div className="space-y-4 p-5">
                {confirmMessage && (
                  <p className="text-sm font-medium text-zinc-700 dark:text-zinc-300">
                    {confirmMessage}
                  </p>
                )}

                {consequences.length > 0 && (
                  <div className="rounded-2xl border border-amber-500/40 bg-amber-50/80 p-3.5 text-xs text-amber-950 dark:border-amber-700/50 dark:bg-amber-950/30 dark:text-amber-200 space-y-2">
                    <p className="font-extrabold uppercase tracking-wider text-[11px] text-amber-800 dark:text-amber-300">
                      ¿Qué puede ocurrir si confirmás?
                    </p>
                    <ul className="list-disc pl-4 space-y-1.5 font-medium leading-relaxed">
                      {consequences.map((item, idx) => (
                        <li key={idx}>{item}</li>
                      ))}
                    </ul>
                  </div>
                )}

                <div className="flex gap-2.5 pt-1">
                  <button
                    type="button"
                    autoFocus
                    onClick={() => setOpen(false)}
                    className="btn-ghost h-12 flex-1 text-sm font-bold"
                  >
                    Cancelar
                  </button>
                  <button
                    type="button"
                    onClick={handleConfirm}
                    className="flex h-12 flex-1 items-center justify-center gap-2 rounded-2xl bg-red-600 px-4 text-sm font-extrabold text-white shadow-md transition hover:bg-red-700 active:scale-95"
                  >
                    <Trash size={18} weight="bold" />
                    {confirmActionText}
                  </button>
                </div>
              </div>
            </div>
          </div>,
          document.body
        )}
    </>
  );
}
