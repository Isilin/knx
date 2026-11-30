import type { ApiDeps } from "./feature/module/api.ts";

/** Services behind the routes: real ones in production (live.ts), fakes in tests. */
export interface Deps {
  /** The game module's endpoints (/api/v1/releves, /api/v1/status). */
  readonly module: ApiDeps;
  /** Throws when the database is unreachable. */
  readonly checkDatabase: () => Promise<void>;
}
