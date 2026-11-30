import { z } from "@hono/zod-openapi";

/**
 * Wire body of every API error (outside the module's own contract):
 * `{ error, code? }`. `error` is the message shown to the operator, often
 * written by the SQL functions; `code` the Postgres error code when there is one.
 */
export const ErrorBody = z
  .object({
    error: z.string(),
    code: z.string().optional(),
  })
  .openapi("Error");

export type ErrorBody = z.infer<typeof ErrorBody>;

export type ErrorStatus = 400 | 401 | 403 | 404 | 409 | 422 | 500;

/**
 * Error answered as `status` with `{ error, code? }`. Thrown by handlers and
 * middlewares, rendered by the app's error handler.
 */
export class HttpError extends Error {
  readonly status: ErrorStatus;
  readonly code: string | undefined;

  constructor(status: ErrorStatus, error: string, code?: string) {
    super(error);
    this.name = "HttpError";
    this.status = status;
    this.code = code;
  }

  get body(): ErrorBody {
    return this.code === undefined
      ? { error: this.message }
      : { error: this.message, code: this.code };
  }
}

const httpError =
  (status: ErrorStatus) =>
  (error: string, code?: string): HttpError =>
    new HttpError(status, error, code);

export const badRequest = httpError(400);
export const unauthorized = httpError(401);
export const forbidden = httpError(403);
export const notFound = httpError(404);
export const conflict = httpError(409);
export const unprocessable = httpError(422);
export const internalError = httpError(500);

export const isHttpError = (value: unknown): value is HttpError => value instanceof HttpError;
