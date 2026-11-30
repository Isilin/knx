type Env = Readonly<Record<string, string | undefined>>;

const required = (env: Env, name: string): string => {
  const value = env[name];
  if (!value) {
    throw new Error(`Missing environment variable ${name}`);
  }
  return value;
};

export interface DatabaseConfig {
  readonly url: string;
  /** Connections of the pool (DATABASE_POOL_MAX, 10 by default). */
  readonly poolMax: number;
}

/**
 * A postgres:// URL, checked at startup: any other URL (an HTTP API URL for
 * instance) would leave connections hanging. Errors never show the password.
 */
const parsePostgresUrl = (name: string, value: string): URL => {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new Error(`${name} is not a valid URL`);
  }
  if (url.protocol !== "postgres:" && url.protocol !== "postgresql:") {
    throw new Error(`${name} must be a postgres:// URL, got ${url.protocol}//${url.host}`);
  }
  return url;
};

/**
 * `sslmode=require` as libpq means it (encrypted, certificate not checked):
 * node-postgres would check the certificate otherwise, and fail on servers
 * signed by a private CA.
 */
const withLibpqSslModes = (url: URL): string => {
  if (url.searchParams.get("sslmode") === "require" && !url.searchParams.has("uselibpqcompat")) {
    url.searchParams.set("uselibpqcompat", "true");
  }
  return url.toString();
};

/** dc-auth in production; DC_AUTH_ISSUER points elsewhere for tests. */
const DEFAULT_ISSUER = "https://dc-auth.isilinbn.fr/api/auth";

export interface AuthConfig {
  readonly issuer: string;
  readonly clientId: string;
  readonly clientSecret: string;
  /** Encrypts the short-lived sign-in cookie (32 characters at least). */
  readonly cookieSecret: string;
  /** Public origin (KNX_ORIGIN); the request's origin when unset (previews). */
  readonly origin: string | undefined;
}

/**
 * The dc-auth client of this deployment (`knx` in production, `knx-dev` for
 * previews and localhost). null without DC_AUTH_CLIENT_ID: sign-in is then
 * unavailable, everything else works (CI smoke tests, a fresh preview).
 */
export const readAuthConfig = (env: Env = process.env): AuthConfig | null => {
  const clientId = env.DC_AUTH_CLIENT_ID;
  if (!clientId) {
    return null;
  }
  const cookieSecret = required(env, "DC_AUTH_COOKIE_SECRET");
  if (cookieSecret.length < 32) {
    throw new Error("DC_AUTH_COOKIE_SECRET must hold 32 characters at least");
  }
  return {
    issuer: env.DC_AUTH_ISSUER || DEFAULT_ISSUER,
    clientId,
    clientSecret: required(env, "DC_AUTH_CLIENT_SECRET"),
    cookieSecret,
    origin: env.KNX_ORIGIN || undefined,
  };
};

/**
 * Postgres connection: DATABASE_URL (forge-pg in production, set in Coolify;
 * Neon on Vercel, set by its integration).
 */
export const readDatabaseConfig = (env: Env = process.env): DatabaseConfig => {
  const poolMax = Number(env.DATABASE_POOL_MAX ?? 10);
  if (!Number.isInteger(poolMax) || poolMax < 1) {
    throw new Error("DATABASE_POOL_MAX must be a positive integer");
  }
  const url = parsePostgresUrl("DATABASE_URL", required(env, "DATABASE_URL"));
  return { url: withLibpqSslModes(url), poolMax };
};
