/**
 * Join class names, filtering falsy values. Zero-dependency stand-in for
 * clsx — keep it tiny.
 */
export function cn(...parts: Array<string | false | null | undefined>): string {
  return parts.filter(Boolean).join(" ");
}
