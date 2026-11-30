import { createMiddleware } from "hono/factory";

/** Public market data: browsers and proxies may keep it 5 minutes. */
const PUBLIC_CACHE_HEADERS = {
  "Cache-Control": "public, max-age=300, must-revalidate",
};

/** Content addressed by its hash (logos): never changes. */
const IMMUTABLE_HEADERS = {
  "Cache-Control": "public, max-age=31536000, immutable",
};

/** Per-user data: never cached. */
const NO_STORE_HEADERS = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
};

/** Sets `headers` on successful responses only. */
const setOnSuccess = (headers: Record<string, string>) =>
  createMiddleware(async (c, next) => {
    await next();
    if (c.res.ok) {
      for (const [name, value] of Object.entries(headers)) {
        c.res.headers.set(name, value);
      }
    }
  });

export const publicCache = setOnSuccess(PUBLIC_CACHE_HEADERS);

export const immutable = setOnSuccess(IMMUTABLE_HEADERS);

export const noStore = setOnSuccess(NO_STORE_HEADERS);
