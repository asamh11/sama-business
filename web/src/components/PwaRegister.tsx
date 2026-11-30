"use client";

import { useEffect } from "react";
import { basePathScope, withBasePath } from "@/lib/base-path";

export function PwaRegister() {
  useEffect(() => {
    if (!("serviceWorker" in navigator)) return;
    let disposed = false;
    const basePath = process.env.NEXT_PUBLIC_BASE_PATH ?? "";
    const workerUrl = withBasePath("/sw.js", basePath);
    const scope = basePathScope(basePath);

    navigator.serviceWorker.register(workerUrl, { scope })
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
