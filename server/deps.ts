import type { Db } from "./db/client.ts";
import type { AuthRoutesDeps } from "./feature/auth/auth.routes.ts";
import type { ApiDeps } from "./feature/module/api.ts";
import type { AuthGate } from "./platform/auth.ts";

/** Services behind the routes: real ones in production (live.ts), fakes in tests. */
export interface Deps extends AuthRoutesDeps {
  /** The database of the data routes (they run their SQL as the caller). */
  readonly db: Db;
  /** Sign-in through dc-auth. */
  readonly auth: AuthGate;
  /** The game module's endpoints (/api/v1/releves, /api/v1/status). */
  readonly module: ApiDeps;
  /** Throws when the database is unreachable. */
  readonly checkDatabase: () => Promise<void>;
}
