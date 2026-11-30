import { sql } from "drizzle-orm";
import { Hono } from "hono";

import { jsonValue, rows, withAnon, withUser, type Db } from "../../db/client.ts";
import type { AuthMiddlewares } from "../../platform/auth.ts";
import { noStore } from "../../platform/cache.ts";
import { badRequest } from "../../platform/http-errors.ts";
import { numericId } from "./define.ts";

/** The browser shrinks logos to a WebP of 256 px before sending them. */
const MAX_BYTES = 524_288;
/** A logo's address holds the hash of its content: it never changes. */
const IMMUTABLE = "public, max-age=31536000, immutable";
const TYPES = new Set(["image/webp", "image/png", "image/jpeg"]);

/**
 * Company logos, stored in Postgres (company_logos).
 *
 * - PUT /api/profiles/:id/logo: the image as the request body (admins);
 *   answers the profile's new logo_url.
 * - GET /api/logos/:profileId/:sha256: the image, cached forever since the
 *   address changes with the content. An outdated hash answers 404.
 */
export const logoRoutes = (db: Db, auth: AuthMiddlewares) =>
  new Hono()
    .put("/profiles/:id/logo", noStore, auth.requireAdmin, async (c) => {
      const profileId = numericId(c.req.param("id"));
      const type = (c.req.header("Content-Type") ?? "").split(";")[0]?.trim() ?? "";
      if (!TYPES.has(type)) {
        throw badRequest("Logo attendu en WebP, PNG ou JPEG.", "INVALID_PAYLOAD");
      }
      const declared = Number(c.req.header("Content-Length"));
      if (Number.isFinite(declared) && declared > MAX_BYTES) {
        throw badRequest("Logo trop lourd (512 ko au plus).", "INVALID_PAYLOAD");
      }
      const content = new Uint8Array(await c.req.arrayBuffer());
      if (content.byteLength === 0 || content.byteLength > MAX_BYTES) {
        throw badRequest("Logo vide ou trop lourd (512 ko au plus).", "INVALID_PAYLOAD");
      }
      const url = await withUser(db, c.var.user, (tx) =>
        jsonValue<string>(tx, sql`public.set_company_logo(${profileId}, ${content}, ${type})`),
      );
      return c.json({ logoUrl: url });
    })
    .get("/logos/:profileId/:sha", async (c) => {
      const profileId = numericId(c.req.param("profileId"));
      const sha = c.req.param("sha");
      const [logo] = await withAnon(db, (tx) =>
        rows<{ content: Uint8Array; content_type: string }>(
          tx,
          sql`select content, content_type from public.company_logos
              where profile_id = ${profileId} and sha256 = ${sha}`,
        ),
      );
      if (!logo) {
        return c.json({ error: "Logo introuvable." }, 404);
      }
      return c.body(new Uint8Array(logo.content), 200, {
        "Content-Type": logo.content_type,
        "Cache-Control": IMMUTABLE,
      });
    });
