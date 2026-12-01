"use client";

import Link from "next/link";
import { useActionState, useState } from "react";
import type { FormState } from "./actions";
import type { ManagedApp } from "@/lib/db";

type Props = {
  action: (state: FormState, form: FormData) => Promise<FormState>;
  app?: ManagedApp;
  // Sections already in use, offered in the picker.
  categories: string[];
};

const input = "field";
const newSection = "__new__";

// Pick an existing section, or choose "New section…" to type one. Either way the form sends a
// single "category" field.
function SectionField({ categories, current }: { categories: string[]; current?: string }) {
  const [choice, setChoice] = useState(() => {
    if (current) return categories.includes(current) ? current : newSection;
    return categories[0] ?? newSection;
  });

  return (
    <div className="flex flex-col gap-1">
      <label htmlFor="category-choice">Section</label>
      <select
        id="category-choice"
        value={choice}
        onChange={(event) => setChoice(event.target.value)}
        className={input}
      >
        {categories.map((category) => (
          <option key={category} value={category}>
            {category}
          </option>
        ))}
        <option value={newSection}>New section…</option>
      </select>
      {choice === newSection ? (
        <input
          name="category"
          required
          maxLength={40}
          aria-label="New section name"
          placeholder="New section name"
          defaultValue={current && !categories.includes(current) ? current : ""}
          autoFocus={categories.length > 0}
          className={input}
        />
      ) : (
        <input type="hidden" name="category" value={choice} />
      )}
    </div>
  );
}

export function AppForm({ action, app, categories }: Props) {
  const [state, formAction, pending] = useActionState(action, {});

  return (
    <form action={formAction} className="panel flex max-w-xl flex-col gap-4 p-6">
      {state.error && (
        <p role="alert" className="rounded-lg border border-(--down) px-4 py-3 text-(--down)">
          {state.error}
        </p>
      )}
      <label className="flex flex-col gap-1">
        Name
        <input name="name" required maxLength={80} defaultValue={app?.name} className={input} />
      </label>
      <label className="flex flex-col gap-1">
        Description
        <input name="description" maxLength={200} defaultValue={app?.description} className={input} />
      </label>
      <label className="flex flex-col gap-1">
        Address
        <input name="url" type="url" required defaultValue={app?.url} placeholder="https://" className={input} />
      </label>
      <label className="flex flex-col gap-1">
        Status check address (optional, checked from inside the cluster)
        <input name="statusUrl" type="url" defaultValue={app?.statusUrl ?? ""} className={input} />
      </label>
      <SectionField categories={categories} current={app?.category} />
      <label className="flex flex-col gap-1">
        Who can see it
        <select name="audience" defaultValue={app?.audience ?? "family"} className={input}>
          <option value="everyone">Everyone, including limited members</option>
          <option value="family">Family and admins</option>
          <option value="admin">Admins only</option>
        </select>
      </label>
      <label className="flex flex-col gap-1">
        Order (lower comes first)
        <input name="sortOrder" type="number" min={0} max={10000} defaultValue={app?.sortOrder ?? 100} className={input} />
      </label>
      <label className="flex items-center gap-2">
        <input name="hidden" type="checkbox" defaultChecked={app?.hidden} />
        Hidden
      </label>
      <div className="flex items-center gap-3">
        <button type="submit" disabled={pending} className="btn-primary">
          {pending ? "Saving…" : "Save"}
        </button>
        <Link href="/manage" className="btn-quiet">
          Cancel
        </Link>
      </div>
    </form>
  );
}
