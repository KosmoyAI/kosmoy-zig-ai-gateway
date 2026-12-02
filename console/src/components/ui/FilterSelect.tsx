import { Field, Select } from "@/components/ui/Field";

export type FilterOption = { value: string; label: string };

export type FilterSelectProps = {
  label: string;
  id: string;
  /** Selected value or null for "all". */
  value: string | null;
  onChange: (value: string | null) => void;
  options: FilterOption[];
  className?: string;
};

/**
 * A labeled "all"-defaulting select used in list-table filter bars. The empty
 * option ("all") clears the filter; selecting a real option narrows the list.
 * Filters are explicit and honest: no combined "fuzzy" controls.
 */
export function FilterSelect({ label, id, value, onChange, options, className }: FilterSelectProps) {
  return (
    <Field label={label} htmlFor={id}>
      <Select
        id={id}
        value={value ?? ""}
        onChange={(event) => onChange(event.target.value === "" ? null : event.target.value)}
        className={className ?? "w-44 font-mono text-xs"}
      >
        <option value="">all</option>
        {options.map((option) => (
          <option key={option.value} value={option.value}>
            {option.label}
          </option>
        ))}
      </Select>
    </Field>
  );
}
