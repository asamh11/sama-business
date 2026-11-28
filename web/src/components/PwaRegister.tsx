"use client";

import { useEffect } from "react";

export function PwaRegister() {
  useEffect(() => {
    if (!("serviceWorker" in navigator)) return;
    let disposed = false;
    navigator.serviceWorker.register("/sw.js", { scope: "/" })
      .then(() => {
        if (disposed) return;
      })
      .catch((error: unknown) => {
        // Registration is an enhancement. Core online functionality remains available.
        console.warn("Sama PWA service worker registration failed", error);
      });
    return () => { disposed = true; };
  }, []);

  return null;
}
