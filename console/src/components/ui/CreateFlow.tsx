"use client";

import Link from "next/link";
import { Fragment, useMemo, useState, type FormEvent, type ReactNode } from "react";
import { Button } from "@/components/ui/Button";
import { Checkbox } from "@/components/ui/Checkbox";
import { DropdownMenu } from "@/components/ui/DropdownMenu";
import { Field, Input, Select } from "@/components/ui/Field";
import { Icon } from "@/components/ui/Icon";
import { StageSection } from "@/components/ui/StageSection";
import { Switch } from "@/components/ui/Switch";
import { cn } from "@/lib/cn";

/**
 * Reusable creation workflow in two variants:
 *
 * - `simple` (default): Section title + description, field rows built from a
 *   static `FieldSpec` list (conditional groups included), an inline mono `$`
 *   error area, and Cancel/submit with busy state. Kept for providers,
 *   gateways and MCP servers, where a single narrow column is the right shape.
 *
 * - `workbench`: a desktop-first configuration workbench for complex flows
 *   (model creation). Top-level fields are grouped into numbered conceptual
 *   stages (`stage` on each spec), a sticky header keeps Cancel/submit and the
 *   breadcrumb in reach, and an optional right-hand sticky `summary` derives
 *   purely from current form state. Repeatable rows can opt into a custom
 *   `renderRow` (model-domain remote units) without the generic primitive
 *   knowing about models.
 *
 * `submit` owns the API call and returns `{ok:true}` (→ `onDone`, the caller
 * navigates back to the list which refetches) or `{ok:false,error}` (rendered
 * inline). Client validation mirrors the gateway bounds via
 * `maxLength`/`required`.
 */

export type CompositeValues = Record<string, string | boolean>;
export type CreateValues = Record<string, string | boolean | string[] | CompositeValues[]>;

type CompositeFieldSpec = Extract<FieldSpec, { kind: "text" | "password" | "select" | "checkbox" }>;

export type Stage = {
  number: string;
  title: string;
  description?: string;
  /** Workbench visual emphasis, derived from current values. */
  emphasis?: (values: CreateValues) => "default" | "muted" | "important";
};

export type FieldSpec =
  | {
      kind: "text" | "password";
      key: string;
      label: string;
      placeholder?: string;
      maxLength?: number;
      required?: boolean;
      defaultValue?: string;
      hint?: string;
      mono?: boolean;
      stage?: Stage;
    }
  | {
      kind: "select";
      key: string;
      label: string;
      options: { value: string; label: string }[];
      defaultValue?: string;
      hint?: string;
      mono?: boolean;
      required?: boolean;
      stage?: Stage;
    }
  | {
      kind: "multiselect";
      key: string;
      label: string;
      options: { value: string; label: string }[];
      placeholder?: string;
      mono?: boolean;
      stage?: Stage;
    }
  | {
      kind: "checkbox";
      key: string;
      label: string;
      defaultValue?: boolean;
      stage?: Stage;
    }
  | {
      kind: "toggle";
      key: string;
      label: string;
      defaultValue?: boolean;
      description?: string;
      stage?: Stage;
    }
  | {
      kind: "group";
      key: string;
      label: string;
      fields: FieldSpec[];
      when?: (values: CreateValues) => boolean;
      stage?: Stage;
    }
  | {
      kind: "repeatable";
      key: string;
      label: string;
      fields: CompositeFieldSpec[];
      defaultRows?: number;
      minItems?: number;
      maxItems?: number;
      addLabel?: string;
      /** Optional per-row label shown next to the row number (workbench). */
      rowLabel?: (row: CompositeValues, index: number, rows: CompositeValues[]) => string;
      stage?: Stage;
    };

/** Context handed to a custom workbench repeatable-row renderer. */
export type RepeatableRowContext = {
  spec: Extract<FieldSpec, { kind: "repeatable" }>;
  row: CompositeValues;
  rows: CompositeValues[];
  index: number;
  disabled: boolean;
  /** Stable id prefix for the row's controls (`flow-<key>-<index>`). */
  idPrefix: string;
  onChange: (next: CompositeValues) => void;
  onMoveUp: () => void;
  onMoveDown: () => void;
  onRemove: () => void;
  canMoveUp: boolean;
  canMoveDown: boolean;
  canRemove: boolean;
  /** Render a subset of the row's composite fields as Field controls. */
  renderFields: (fields: CompositeFieldSpec[]) => ReactNode;
};

export type CreateFlowProps<T> = {
  title: string;
  description?: string;
  fields: FieldSpec[];
  submitLabel: string;
  /** Map the current field values onto the API request body. */
  buildInput: (values: CreateValues) => T;
  submit: (input: T) => Promise<{ ok: true } | { ok: false; error: string }>;
  /** Called after a successful submit — navigate back to the list. */
  onDone: () => void;
  /** Called by Cancel — back to the list. */
  onCancel?: () => void;
  cancelLabel?: string;
  validate?: (values: CreateValues) => string | null;
  /** "simple" (default) or "workbench". */
  variant?: "simple" | "workbench";
  /** Parent section for the workbench breadcrumb (e.g. Models → /models). */
  parent?: { label: string; href: string };
  /** Workbench-only: right-hand sticky summary derived from current values. */
  summary?: (values: CreateValues) => ReactNode;
  /** Workbench-only: custom renderer for repeatable rows. */
  renderRow?: (ctx: RepeatableRowContext) => ReactNode;
};

export function CreateFlow<T>({
  title,
  description,
  fields,
  submitLabel,
  buildInput,
  submit,
  onDone,
  onCancel,
  cancelLabel = "Cancel",
  validate,
  variant = "simple",
  parent,
  summary,
  renderRow,
}: CreateFlowProps<T>) {
  const initial = useMemo(() => defaultsFor(fields), [fields]);
  const [values, setValues] = useState<CreateValues>(initial);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  function setValue(key: string, value: CreateValues[string]) {
    setValues((current) => ({ ...current, [key]: value }));
  }

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy) return;
    const missing = requiredMissing(fields, values);
    if (missing.length > 0) {
      setError(`required: ${missing.join(", ")}`);
      return;
    }
    const validationError = validate?.(values);
    if (validationError) {
      setError(validationError);
      return;
    }
    setBusy(true);
    setError(null);
    try {
      const result = await submit(buildInput(values));
      if (!result.ok) {
        setError(result.error);
        return;
      }
      onDone();
    } finally {
      setBusy(false);
    }
  }

  const actions = (
    <>
      {onCancel ? (
        <Button type="button" variant="ghost" onClick={onCancel} disabled={busy} form="create-flow-form">
          {cancelLabel}
        </Button>
      ) : null}
      <Button type="submit" variant="primary" disabled={busy} form="create-flow-form">
        {busy ? `${submitLabel}…` : submitLabel}
      </Button>
    </>
  );

  const errorLine = error ? (
    <p role="alert" className="font-mono text-xs text-status-error">
      $ {error}
    </p>
  ) : null;

  if (variant === "workbench") {
    const groups = groupByStage(fields);
    return (
      <div className="flex w-full flex-col">
        <div
          data-surface="translucent"
          className="sticky top-12 z-20 border-b border-subtle bg-background/85 backdrop-blur-sm"
        >
          <div className="mx-auto flex w-full max-w-6xl items-center justify-between gap-4 px-1 py-2.5">
            {parent ? (
              <nav aria-label="breadcrumb" className="flex min-w-0 items-center gap-2 font-mono text-xs">
                <Link
                  href={parent.href}
                  className="shrink-0 text-tertiary transition-colors hover:text-primary"
                >
                  {parent.label}
                </Link>
                <span aria-hidden="true" className="shrink-0 text-visible">
                  /
                </span>
                <span aria-current="page" className="truncate text-secondary">
                  {title}
                </span>
              </nav>
            ) : (
              <h1 className="font-mono text-xs font-medium text-secondary">{title}</h1>
            )}
            <div className="flex shrink-0 items-center gap-2">{actions}</div>
          </div>
        </div>

        <form
          id="create-flow-form"
          onSubmit={handleSubmit}
          className="mx-auto flex w-full max-w-6xl flex-col gap-6 pt-6"
        >
          <div className="flex flex-col gap-1.5">
            <h1 className="text-2xl font-semibold tracking-tight text-primary">{title}</h1>
            {description ? (
              <p className="max-w-xl text-sm leading-relaxed text-tertiary">{description}</p>
            ) : null}
          </div>
          {errorLine}
          <div className="grid gap-8 lg:grid-cols-[minmax(0,1fr)_280px]">
            <div className="flex min-w-0 flex-col gap-10">
              {groups.map((group) =>
                group.stage ? (
                  <WorkbenchStage key={group.stage.number} stage={group.stage} values={values}>
                    {group.fields.map((spec) => (
                      <FieldRow
                        key={spec.key}
                        spec={spec}
                        values={values}
                        disabled={busy}
                        onChange={setValue}
                        variant="workbench"
                        renderRow={renderRow}
                      />
                    ))}
                  </WorkbenchStage>
                ) : (
                  <div key="ungrouped" className="flex flex-col gap-4">
                    {group.fields.map((spec) => (
                      <FieldRow
                        key={spec.key}
                        spec={spec}
                        values={values}
                        disabled={busy}
                        onChange={setValue}
                        variant="workbench"
                        renderRow={renderRow}
                      />
                    ))}
                  </div>
                ),
              )}
            </div>
            {summary ? (
              <aside className="lg:sticky lg:top-[6.5rem] lg:self-start">{summary(values)}</aside>
            ) : null}
          </div>
        </form>
      </div>
    );
  }

  return (
    <section className="mx-auto flex w-full max-w-2xl flex-col gap-3">
      <div className="flex flex-col gap-1">
        {parent ? (
          <nav aria-label="breadcrumb" className="flex items-center gap-2 font-mono text-xs">
            <Link href={parent.href} className="text-tertiary transition-colors hover:text-primary">
              {parent.label}
            </Link>
            <span aria-hidden="true" className="text-visible">/</span>
            <span aria-current="page" className="text-secondary">{title}</span>
          </nav>
        ) : null}
        <h1 className="text-2xl font-semibold tracking-tight text-primary">{title}</h1>
        {description ? (
          <p className="max-w-xl text-sm leading-relaxed text-tertiary">{description}</p>
        ) : null}
      </div>
      <form id="create-flow-form" onSubmit={handleSubmit} className="flex flex-col gap-4">
        {fields.map((spec) => (
          <FieldRow
            key={spec.key}
            spec={spec}
            values={values}
            disabled={busy}
            onChange={setValue}
            variant="simple"
          />
        ))}
        {errorLine}
        <div className="flex items-center gap-3">{actions}</div>
      </form>
    </section>
  );
}

/** Consecutive top-level fields sharing the same `stage` object form one stage. */
function groupByStage(fields: FieldSpec[]): { stage: Stage | null; fields: FieldSpec[] }[] {
  const groups: { stage: Stage | null; fields: FieldSpec[] }[] = [];
  for (const field of fields) {
    const stage = field.stage ?? null;
    const last = groups[groups.length - 1];
    if (last && last.stage === stage) {
      last.fields.push(field);
    } else {
      groups.push({ stage, fields: [field] });
    }
  }
  return groups;
}

function WorkbenchStage({
  stage,
  values,
  children,
}: {
  stage: Stage;
  values: CreateValues;
  children: ReactNode;
}) {
  const emphasis = stage.emphasis?.(values) ?? "default";
  return (
    <StageSection
      number={stage.number}
      title={stage.title}
      description={stage.description}
      emphasis={emphasis}
    >
      {children}
    </StageSection>
  );
}

function defaultsFor(fields: FieldSpec[]): CreateValues {
  const values: CreateValues = {};
  for (const spec of fields) {
    if (spec.kind === "group") {
      Object.assign(values, defaultsFor(spec.fields));
    } else if (spec.kind === "checkbox" || spec.kind === "toggle") {
      values[spec.key] = spec.defaultValue ?? false;
    } else if (spec.kind === "multiselect") {
      values[spec.key] = [];
    } else if (spec.kind === "repeatable") {
      values[spec.key] = Array.from({ length: spec.defaultRows ?? spec.minItems ?? 0 }, () =>
        defaultsForComposite(spec.fields),
      );
    } else {
      values[spec.key] = spec.defaultValue ?? "";
    }
  }
  return values;
}

function requiredMissing(fields: FieldSpec[], values: CreateValues): string[] {
  const missing: string[] = [];
  for (const spec of fields) {
    if (spec.kind === "group") {
      // Hidden conditional groups contribute no required fields.
      if (spec.when && !spec.when(values)) continue;
      missing.push(...requiredMissing(spec.fields, values));
    } else if (spec.kind === "repeatable") {
      const rows = (values[spec.key] as CompositeValues[] | undefined) ?? [];
      if (rows.length < (spec.minItems ?? 0)) missing.push(spec.label);
      rows.forEach((row, index) => {
        for (const field of spec.fields) {
          if ((field.kind === "text" || field.kind === "select") && field.required) {
            const value = row[field.key];
            if (typeof value !== "string" || value.trim() === "") {
              missing.push(`${spec.label} ${index + 1}: ${field.label}`);
            }
          }
        }
      });
    } else if (
      (spec.kind === "text" || spec.kind === "password" || spec.kind === "select") &&
      spec.required
    ) {
      const value = values[spec.key];
      if (typeof value !== "string" || value.trim() === "") missing.push(spec.label);
    }
  }
  return missing;
}

function defaultsForComposite(fields: CompositeFieldSpec[]): CompositeValues {
  return Object.fromEntries(fields.map((field) => [
    field.key,
    field.kind === "checkbox" ? field.defaultValue ?? false : field.defaultValue ?? "",
  ]));
}

function moveRows(rows: CompositeValues[], index: number, delta: -1 | 1): CompositeValues[] {
  const next = [...rows];
  const target = index + delta;
  if (target < 0 || target >= next.length) return next;
  [next[index], next[target]] = [next[target], next[index]];
  return next;
}

function FieldRow({
  spec,
  values,
  disabled,
  onChange,
  variant,
  renderRow,
}: {
  spec: FieldSpec;
  values: CreateValues;
  disabled: boolean;
  onChange: (key: string, value: CreateValues[string]) => void;
  variant: "simple" | "workbench";
  renderRow?: (ctx: RepeatableRowContext) => ReactNode;
}) {
  switch (spec.kind) {
    case "repeatable": {
      const rows = (values[spec.key] as CompositeValues[] | undefined) ?? [];
      const updateRows = (next: CompositeValues[]) => onChange(spec.key, next);
      const addRow = () => updateRows([...rows, defaultsForComposite(spec.fields)]);
      const atMax = rows.length >= (spec.maxItems ?? Infinity);
      if (variant === "workbench" && renderRow) {
        return (
          <div className="flex flex-col gap-3">
            {rows.map((row, index) => (
              <Fragment key={index}>
                {renderRow({
                  spec,
                  row,
                  rows,
                  index,
                  disabled,
                  idPrefix: `flow-${spec.key}-${index}`,
                  onChange: (next) =>
                    updateRows(rows.map((entry, rowIndex) => (rowIndex === index ? next : entry))),
                  onMoveUp: () => updateRows(moveRows(rows, index, -1)),
                  onMoveDown: () => updateRows(moveRows(rows, index, 1)),
                  onRemove: () => updateRows(rows.filter((_, rowIndex) => rowIndex !== index)),
                  canMoveUp: index > 0,
                  canMoveDown: index < rows.length - 1,
                  canRemove: rows.length > (spec.minItems ?? 0),
                  renderFields: (fields) => (
                    <>
                      {fields.map((field) => (
                        <CompositeFieldRow
                          key={field.key}
                          spec={field}
                          value={row[field.key]}
                          id={`flow-${spec.key}-${index}-${field.key}`}
                          disabled={disabled}
                          onChange={(value) =>
                            updateRows(
                              rows.map((entry, rowIndex) =>
                                rowIndex === index ? { ...entry, [field.key]: value } : entry,
                              ),
                            )
                          }
                        />
                      ))}
                    </>
                  ),
                })}
              </Fragment>
            ))}
            <div className="flex items-center gap-3">
              <Button
                type="button"
                variant="secondary"
                size="sm"
                disabled={disabled || atMax}
                onClick={addRow}
              >
                <Icon name="plus" size={13} className="text-tertiary" />
                {spec.addLabel ?? "Add"}
              </Button>
              {atMax ? (
                <p className="font-mono text-xs text-tertiary">$ maximum {spec.maxItems}</p>
              ) : null}
            </div>
          </div>
        );
      }
      return (
        <div className="flex flex-col gap-3">
          <p className="text-xs font-medium text-secondary">{spec.label}</p>
          {rows.map((row, index) => (
            <div key={index} className="flex flex-col gap-3 rounded-md border border-subtle bg-surface-2 p-4">
              <div className="flex items-center justify-between gap-3">
                <p className="font-mono text-xs text-tertiary">
                  {variant === "workbench" ? String(index + 1).padStart(2, "0") : index + 1}
                  {variant === "workbench" && spec.rowLabel ? (
                    <span className="ml-2 text-secondary">{spec.rowLabel(row, index, rows)}</span>
                  ) : null}
                </p>
                <div className="flex items-center gap-1">
                  <Button type="button" variant="ghost" size="sm" disabled={disabled || index === 0} onClick={() => updateRows(moveRows(rows, index, -1))}>up</Button>
                  <Button type="button" variant="ghost" size="sm" disabled={disabled || index === rows.length - 1} onClick={() => updateRows(moveRows(rows, index, 1))}>down</Button>
                  <Button type="button" variant="ghost" size="sm" disabled={disabled || rows.length <= (spec.minItems ?? 0)} onClick={() => updateRows(rows.filter((_, rowIndex) => rowIndex !== index))}>remove</Button>
                </div>
              </div>
              <div className={cn(variant === "workbench" && "grid gap-3 sm:grid-cols-2")}>
                {spec.fields.map((field) => (
                  <CompositeFieldRow
                    key={field.key}
                    spec={field}
                    value={row[field.key]}
                    id={`flow-${spec.key}-${index}-${field.key}`}
                    disabled={disabled}
                    onChange={(value) => updateRows(rows.map((entry, rowIndex) => rowIndex === index ? { ...entry, [field.key]: value } : entry))}
                  />
                ))}
              </div>
            </div>
          ))}
          <div>
            <Button type="button" variant="secondary" size="sm" disabled={disabled || atMax} onClick={addRow}>
              {spec.addLabel ?? "Add"}
            </Button>
          </div>
        </div>
      );
    }
    case "group": {
      if (spec.when && !spec.when(values)) return null;
      const visible = spec.fields.filter((field) => {
        if (field.kind !== "group") return true;
        return !field.when || field.when(values);
      });
      return (
        <div className="flex flex-col gap-3 rounded-md border border-subtle bg-surface-2 p-4">
          <p className="text-xs font-medium text-tertiary">{spec.label}</p>
          {visible.length === 0 ? (
            <p className="font-mono text-xs text-tertiary">$ no options available</p>
          ) : (
            visible.map((field) => (
              <FieldRow
                key={field.key}
                spec={field}
                values={values}
                disabled={disabled}
                onChange={onChange}
                variant={variant}
                renderRow={renderRow}
              />
            ))
          )}
        </div>
      );
    }
    case "checkbox": {
      const checked = values[spec.key] === true;
      return (
        <Checkbox
          id={`flow-${spec.key}`}
          label={spec.label}
          checked={checked}
          onChange={(next) => onChange(spec.key, next)}
          disabled={disabled}
        />
      );
    }
    case "toggle": {
      const checked = values[spec.key] === true;
      return (
        <Switch
          id={`flow-${spec.key}`}
          label={spec.label}
          description={spec.description}
          checked={checked}
          onChange={(next) => onChange(spec.key, next)}
          disabled={disabled}
        />
      );
    }
    case "multiselect": {
      const selected = (values[spec.key] as string[] | undefined) ?? [];
      const labelFor = new Map(spec.options.map((option) => [option.value, option.label]));
      return (
        // `htmlFor` resolves against the DropdownMenu trigger button, which
        // carries the same `flow-${spec.key}` id.
        <Field label={spec.label} htmlFor={`flow-${spec.key}`}>
          <div className="flex flex-col gap-1.5">
            <DropdownMenu
              id={`flow-${spec.key}`}
              label={spec.label}
              placeholder={spec.placeholder ?? "add…"}
              options={spec.options.filter((option) => !selected.includes(option.value))}
              onChange={(value) => onChange(spec.key, [...selected, value])}
              disabled={disabled}
            />
            {selected.length > 0 ? (
              <ul className="flex flex-wrap gap-1.5">
                {selected.map((value) => (
                  <li
                    key={value}
                    className="flex items-center gap-1.5 rounded-sm border border-subtle bg-surface-2 px-2 py-1"
                  >
                    <span className={cn("text-xs text-secondary", spec.mono && "font-mono")}>
                      {labelFor.get(value) ?? value}
                    </span>
                    <button
                      type="button"
                      aria-label={`remove ${value}`}
                      disabled={disabled}
                      onClick={() => onChange(spec.key, selected.filter((entry) => entry !== value))}
                      className="text-tertiary transition-colors hover:text-primary disabled:opacity-50"
                    >
                      <Icon name="close" size={12} />
                    </button>
                  </li>
                ))}
              </ul>
            ) : null}
          </div>
        </Field>
      );
    }
    case "select": {
      const value = (values[spec.key] as string | undefined) ?? "";
      return (
        <Field label={spec.label} htmlFor={`flow-${spec.key}`} hint={spec.hint}>
          <Select
            id={`flow-${spec.key}`}
            value={value}
            onChange={(event) => onChange(spec.key, event.target.value)}
            disabled={disabled}
            className={cn(spec.mono && "font-mono")}
          >
            <option value="" disabled>
              select…
            </option>
            {spec.options.map((option) => (
              <option key={option.value} value={option.value}>
                {option.label}
              </option>
            ))}
          </Select>
        </Field>
      );
    }
    case "text":
    case "password": {
      const value = (values[spec.key] as string | undefined) ?? "";
      return (
        <Field label={spec.label} htmlFor={`flow-${spec.key}`} hint={spec.hint}>
          <Input
            id={`flow-${spec.key}`}
            type={spec.kind}
            value={value}
            placeholder={spec.placeholder}
            maxLength={spec.maxLength}
            required={spec.required}
            autoComplete="off"
            disabled={disabled}
            className={cn(spec.mono && "font-mono")}
            onChange={(event) => onChange(spec.key, event.target.value)}
          />
        </Field>
      );
    }
  }
}

function CompositeFieldRow({ spec, value, id, disabled, onChange }: {
  spec: CompositeFieldSpec;
  value: string | boolean;
  id: string;
  disabled: boolean;
  onChange: (value: string | boolean) => void;
}) {
  if (spec.kind === "checkbox") {
    return <Checkbox id={id} label={spec.label} checked={value === true} onChange={onChange} disabled={disabled} />;
  }
  if (spec.kind === "select") {
    return (
      <Field label={spec.label} htmlFor={id} hint={spec.hint}>
        <Select id={id} value={String(value)} required={spec.required} disabled={disabled} className={cn(spec.mono && "font-mono")} onChange={(event) => onChange(event.target.value)}>
          <option value="" disabled>select…</option>
          {spec.options.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
        </Select>
      </Field>
    );
  }
  return (
    <Field label={spec.label} htmlFor={id} hint={spec.hint}>
      <Input id={id} type={spec.kind} value={String(value)} maxLength={spec.maxLength} required={spec.required} disabled={disabled} className={cn(spec.mono && "font-mono")} onChange={(event) => onChange(event.target.value)} />
    </Field>
  );
}
