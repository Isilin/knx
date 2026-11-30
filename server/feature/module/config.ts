import type { CorsOrigins } from "./http.ts";

/** `KNX_CORS_ORIGINS`: `*` (default) or a comma-separated list of origins. */
export function parseCorsOrigins(value: string | undefined): CorsOrigins {
  const origins = (value ?? "")
    .split(",")
    .map((o) => o.trim())
    .filter(Boolean);
  return origins.length === 0 || origins.includes("*") ? "*" : origins;
}
