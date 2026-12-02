import type { ReactNode } from "react";

export type AuditDetail = {
  label: string;
  value: ReactNode;
  technical?: boolean;
};

export function AuditDetails({ items }: { items: AuditDetail[] }) {
  return (
    <dl className="grid gap-x-8 gap-y-2 sm:grid-cols-[auto_1fr]">
      {items.map((item) => (
        <div key={item.label} className="contents">
          <dt className="text-xs text-tertiary">{item.label}</dt>
          <dd className={item.technical === false ? "text-sm text-primary" : "font-mono text-xs text-primary"}>
            {item.value}
          </dd>
        </div>
      ))}
    </dl>
  );
}
