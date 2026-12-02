/**
 * Shared datetime helpers for native `datetime-local` inputs.
 *
 * `datetime-local` values have no timezone (`YYYY-MM-DDTHH:mm`); the browser
 * parses them in the user's local time. These helpers bridge the ISO-8601 UTC
 * strings the control API uses and the local `datetime-local` input format.
 */

/** ISO (UTC) timestamp → local `YYYY-MM-DDTHH:mm` for a datetime-local input. */
export function isoToLocalInput(iso: string): string {
  const d = new Date(iso);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

/** Local datetime-local value → ISO-8601 UTC string (throws on invalid input). */
export function localInputToIso(input: string): string {
  const d = new Date(input);
  if (Number.isNaN(d.getTime())) throw new Error("invalid date-time value");
  return d.toISOString();
}
