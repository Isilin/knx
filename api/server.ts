import { createApp } from "../server/app.ts";
import { makeLiveDeps } from "../server/live.ts";
import { toApiRequest } from "../server/vercel.ts";

const app = createApp(makeLiveDeps());

/**
 * Single Vercel function of the API (previews). vercel.json rewrites /api/*
 * here with the original path in `?__path=`.
 */
export default {
  fetch: (request: Request) => app.fetch(toApiRequest(request)),
};
