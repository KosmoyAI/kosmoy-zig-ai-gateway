export type DecimalParseResult =
  | { ok: true; value: string | null }
  | { ok: false; error: string };

export function parseDecimalRate(
  value: string,
  label: string,
  options: { optional?: boolean } = {},
): DecimalParseResult {
  const trimmed = value.trim();
  if (!trimmed && options.optional) return { ok: true, value: null };
  if (!/^\d{1,10}(?:\.\d{1,8})?$/.test(trimmed)) {
    return { ok: false, error: `${label} must be a decimal with at most 10 integer digits and 8 fractional digits` };
  }
  return { ok: true, value: trimmed };
}

export function formatDecimal(value: string | number): string {
  const source = String(value);
  const [integer, fraction] = source.split(".");
  const grouped = integer.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return fraction === undefined ? grouped : `${grouped}.${fraction}`;
}

export function formatChargeAmount(amount: string | number, currency: string): string {
  return `${formatDecimal(amount)} ${currency.toUpperCase()}`;
}

export function formatChargeRate(rate: string | number, currency: string, unit: string): string {
  return `${formatDecimal(rate)} ${currency.toUpperCase()}/${unit}`;
}
