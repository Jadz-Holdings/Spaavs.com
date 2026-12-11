"use client";

import { useEffect } from "react";

/** Registers /sw.js in production so the site can be installed and works offline. */
export function ServiceWorkerRegister() {
  useEffect(() => {
    if (process.env.NODE_ENV !== "production") return;
    if (!("serviceWorker" in navigator)) return;
    navigator.serviceWorker.register("/sw.js", { scope: "/" }).catch(() => {
      // Installability is optional; the site works without a service worker.
    });
  }, []);
  return null;
}
