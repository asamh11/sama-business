export function normalizeBasePath(basePath: string | undefined): string {
  const segments = (basePath ?? "").trim().split("/").filter(Boolean);
  return segments.length ? `/${segments.join("/")}` : "";
}

export function withBasePath(path: string, basePath?: string): string {
  const normalizedPath = path.startsWith("/") ? path : `/${path}`;
  const normalizedBase = normalizeBasePath(basePath);

  if (
    !normalizedBase ||
    normalizedPath === normalizedBase ||
    normalizedPath.startsWith(`${normalizedBase}/`)
  ) {
    return normalizedPath;
  }

  return `${normalizedBase}${normalizedPath}`;
}

export function basePathScope(basePath?: string): string {
  return `${normalizeBasePath(basePath)}/`;
}
