import type {
  InputHTMLAttributes,
  ReactNode,
  SelectHTMLAttributes,
  TextareaHTMLAttributes,
} from "react";
import { cn } from "@/lib/cn";

/**
 * Precision-form controls (HIG data entry): clear 12px/500 labels, groups
 * handled by the caller, consequences explained in `hint`, validation
 * surfaced near the field, unmistakable focus. Screens compose these via
 * `Field` and never inline their own styling.
 */
export type FieldProps = {
  label: string;
  htmlFor?: string;
  hint?: string;
  error?: string | null;
  children: ReactNode;
  className?: string;
};

export function Field({ label, htmlFor, hint, error, children, className }: FieldProps) {
  return (
    <div className={cn("flex flex-col gap-1.5", className)}>
      <label htmlFor={htmlFor} className="text-xs font-medium text-secondary">
        {label}
      </label>
      {children}
      {error ? (
        <p role="alert" className="font-mono text-xs text-status-error">
          {error}
        </p>
      ) : hint ? (
        <p className="text-xs leading-relaxed text-tertiary">{hint}</p>
      ) : null}
    </div>
  );
}

const controlBase =
  "w-full rounded-md border border-subtle bg-surface-2 px-3 py-2 text-sm text-primary " +
  "placeholder:text-tertiary transition-[color,background-color,border-color,box-shadow] duration-100 " +
  "hover:border-visible focus:border-focused focus:outline-none focus:ring-2 focus:ring-white/15 " +
  "disabled:pointer-events-none disabled:opacity-40";

export type InputProps = InputHTMLAttributes<HTMLInputElement>;

export function Input({ className, ...props }: InputProps) {
  return <input className={cn(controlBase, className)} {...props} />;
}

export type SelectProps = SelectHTMLAttributes<HTMLSelectElement>;

export function Select({ className, children, ...props }: SelectProps) {
  return (
    <div className="relative">
      <select className={cn(controlBase, "appearance-none pr-8", className)} {...props}>
        {children}
      </select>
      <span
        aria-hidden="true"
        className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 text-[10px] text-tertiary"
      >
        ▾
      </span>
    </div>
  );
}

export type TextareaProps = TextareaHTMLAttributes<HTMLTextAreaElement>;

export function Textarea({ className, ...props }: TextareaProps) {
  return <textarea className={cn(controlBase, "min-h-20 resize-y", className)} {...props} />;
}
