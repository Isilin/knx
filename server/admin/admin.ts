import { makeNodeDb } from "../db/pool.ts";
import { readDatabaseConfig } from "../platform/config.ts";
import { grantAdmin, listAdmins, revokeAdmin } from "./admin.commands.ts";

/**
 * Operations CLI, shipped in the image:
 *   node dist-server/admin.js admin:grant <id Dreadcast>
 *   node dist-server/admin.js admin:revoke <id Dreadcast>
 *   node dist-server/admin.js admin:list
 * Accounts and passwords live in dc-auth; this only manages who administers KNX.
 */
const USAGE = "Usage : admin:grant <id> | admin:revoke <id> | admin:list";

const [command, argument] = process.argv.slice(2);
const { db, pool } = makeNodeDb(readDatabaseConfig().url, 1);

try {
  switch (command) {
    case "admin:grant": {
      const result = await grantAdmin(db, argument);
      console.log(
        result === "granted" ? `${argument} est administrateur.` : `${argument} l'était déjà.`,
      );
      break;
    }
    case "admin:revoke": {
      const result = await revokeAdmin(db, argument);
      console.log(
        result === "revoked"
          ? `${argument} n'est plus administrateur.`
          : `${argument} n'était pas administrateur.`,
      );
      break;
    }
    case "admin:list":
      for (const admin of await listAdmins(db)) {
        console.log(
          `${admin.dreadcastId ?? "?"}  ${admin.name ?? ""}${admin.signedIn ? "" : "  (jamais connecté)"}`,
        );
      }
      break;
    default:
      console.error(USAGE);
      process.exitCode = 2;
  }
} catch (error) {
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
} finally {
  await pool.end();
}
