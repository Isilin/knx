import { createMiddleware } from "hono/factory";

/**
 * Never cached: the API's answers depend on who asks (row level security).
 * Set on successful responses only.
 */
export const noStore = createMiddleware(async (c, next) => {
  await next();
  if (c.res.ok) {
    c.res.headers.set("Cache-Control", "no-store, no-cache, must-revalidate");
    c.res.headers.set("Pragma", "no-cache");
  }
});
