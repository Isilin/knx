import { createHttpSource } from "./http.ts";
import type { DataSource } from "./source.ts";

export type * from "./source.ts";

/** The data of KNX: its own API under /api (the Hono server, in the container or on Vercel). */
export function createDataSource(): DataSource {
  return createHttpSource();
}
