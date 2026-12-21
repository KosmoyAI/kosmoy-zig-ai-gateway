import { forwardRef, type ButtonHTMLAttributes } from "react";
import { cn } from "@/lib/cn";

export type ButtonVariant = "primary" | "secondary" | "ghost" | "danger";
export type ButtonSize = "sm" | "md";

const variantClasses: Record<ButtonVariant, string> = {
  // White is the visual accent: solid white fill, black text. The single
  // primary action of a local context.
  primary: "bg-white text-black hover:bg-white/85",
  // Black fill + subtle border, quiet against the canvas.
  secondary:
    "bg-surface-2 text-primary border border-subtle hover:border-visible hover:bg-surface-3",
  ghost: "bg-transparent text-secondary hover:text-primary hover:bg-surface-hover",
  // Calm danger: reserved for destructive contexts only, red accents the
  // border/text, never a red fill.
  danger:
    "bg-transparent text-status-error border border-status-error/30 hover:bg-status-error/10 hover:border-status-error/60",
};

const sizeClasses: Record<ButtonSize, string> = {
  sm: "h-7 px-2.5 text-xs",
  md: "h-8 px-3 text-sm",
};

export type ButtonProps = ButtonHTMLAttributes<HTMLButtonElement> & {
  variant?: ButtonVariant;
  size?: ButtonSize;
};

export const Button = forwardRef<HTMLButtonElement, ButtonProps>(function Button(
  { variant = "secondary", size = "md", type = "button", className, ...props },
  ref,
) {
  return (
    <button
      ref={ref}
      type={type}
      className={cn(
        "inline-flex select-none items-center justify-center gap-2 rounded-md font-medium",
        // Hover is immediate (100ms), press responds on pointer-down.
        "transition-[color,background-color,border-color,transform] duration-100 ease-out",
        "active:scale-[0.98] active:duration-0",
        "disabled:pointer-events-none disabled:opacity-40",
        variantClasses[variant],
        sizeClasses[size],
        className,
      )}
      {...props}
    />
  );
});
