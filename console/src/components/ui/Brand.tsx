import Image from "next/image";
import { cn } from "@/lib/cn";
import kosmoyLogo from "@/assets/kosmoy-logo-on-dark.png";

export type BrandProps = {
  /** `sidebar`: compact lockup for the app shell; `entry`: the sign-in page. */
  variant: "sidebar" | "entry";
  className?: string;
};

/**
 * Product identity: the Kosmoy logo plus the product name. The logo keeps its
 * official colours; it is the only brand colour in the UI. The collapsed
 * sidebar (below `lg`) is too narrow for the wordmark, so it shows a mono `K`.
 */
export function Brand({ variant, className }: BrandProps) {
  if (variant === "entry") {
    return (
      <div className={cn("flex flex-col gap-3", className)}>
        <Image src={kosmoyLogo} alt="Kosmoy" priority unoptimized className="h-8 w-auto self-start" />
        <span className="text-3xl font-semibold tracking-tight text-primary">Zig AI Gateway</span>
      </div>
    );
  }
  return (
    <div className={cn("flex flex-col gap-1.5", className)}>
      <span aria-hidden="true" className="font-mono text-sm font-semibold text-primary lg:hidden">
        K
      </span>
      <span className="sr-only lg:hidden">Kosmoy Zig AI Gateway</span>
      <Image src={kosmoyLogo} alt="Kosmoy" unoptimized className="hidden h-5 w-auto self-start lg:block" />
      <span className="hidden font-mono text-[10px] tracking-[0.14em] text-tertiary lg:block">
        Zig AI Gateway
      </span>
    </div>
  );
}
