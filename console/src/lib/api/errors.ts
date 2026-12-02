/**
 * Reduce an unknown failure (FastAPI error body, thrown Error, or
 * transport rejection) to a displayable one-liner for the mono error areas.
 */
export function errorText(err: unknown, fallback: string): string {
  if (err && typeof err === "object" && "detail" in err) {
    const detail = (err as { detail: unknown }).detail;
    if (typeof detail === "string" && detail) return detail;
    if (Array.isArray(detail)) {
      const messages = detail.flatMap((item) =>
        item && typeof item === "object" && "msg" in item && typeof item.msg === "string"
          ? [item.msg]
          : [],
      );
      if (messages.length) return messages.join("; ");
    }
  }
  if (err && typeof err === "object" && "error" in err) {
    const detail = (err as { error: unknown }).error;
    if (typeof detail === "string" && detail) return detail;
  }
  if (err instanceof Error && err.message) return err.message;
  return fallback;
}
