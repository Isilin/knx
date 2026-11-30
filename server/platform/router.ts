import { OpenAPIHono, type Hook, type z } from "@hono/zod-openapi";
import type { MiddlewareHandler } from "hono";

import { badRequest } from "./http-errors.ts";

/** Request validation failures (params, query, body) answer a generic 400. */
// oxlint-disable-next-line typescript/no-explicit-any -- any route
const defaultHook: Hook<any, any, any, undefined> = (result) => {
  if (!result.success) {
    throw badRequest("Requête invalide.", "INVALID_PAYLOAD");
  }
  return undefined;
};

/** Router of one feature. */
export const featureRouter = () => new OpenAPIHono({ defaultHook });

/**
 * Middlewares of a route, as the mutable tuple createRoute needs to type the
 * variables they set (c.var.user...).
 */
export const middlewares = <
  // oxlint-disable-next-line typescript/no-explicit-any -- any env
  M extends MiddlewareHandler<any, any, any>[],
>(
  ...handlers: M
): M => handlers;

/** JSON body of a response, for createRoute. */
export const jsonContent = <S extends z.ZodType>(schema: S, description: string) => ({
  description,
  content: { "application/json": { schema } },
});

/** Required JSON request body, for createRoute. */
export const jsonBody = <S extends z.ZodType>(schema: S) => ({
  // Required: without it, a request lacking Content-Type skips validation.
  required: true,
  content: { "application/json": { schema } },
});
