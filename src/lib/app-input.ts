import { z } from "zod";

function parseUrl(value: string) {
  try {
    return new URL(value);
  } catch {
    return null;
  }
}

// Tile links are rendered as hrefs, so a javascript: URL would run in the viewer's browser.
// A login part (user@ or user:pass@) is refused too: browsers treat everything before "@" as a
// user name, so a typo like https://app@example.com silently opens example.com instead.
const webUrl = z
  .string()
  .trim()
  .max(500)
  .refine((value) => {
    const url = parseUrl(value);
    return url !== null && ["http:", "https:"].includes(url.protocol);
  }, "Must be a full http or https address")
  .refine((value) => {
    const url = parseUrl(value);
    return url === null || (url.username === "" && url.password === "");
  }, 'Must not contain "@" before the address. Did you mean a "." there?');

export const appInput = z.object({
  name: z.string().trim().min(1, "Name is required").max(80),
  description: z.string().trim().max(200),
  url: webUrl,
  statusUrl: z.union([z.literal(""), webUrl]).transform((value) => value || null),
  category: z.string().trim().min(1, "Category is required").max(40),
  audience: z.enum(["everyone", "family", "admin"]),
  hidden: z.boolean(),
  sortOrder: z.coerce.number().int().min(0).max(10000),
});

export type AppInput = z.output<typeof appInput>;

export function readAppForm(form: FormData) {
  return appInput.safeParse({
    name: form.get("name"),
    description: form.get("description") ?? "",
    url: form.get("url"),
    statusUrl: form.get("statusUrl") ?? "",
    category: form.get("category"),
    audience: form.get("audience"),
    hidden: form.get("hidden") === "on",
    sortOrder: form.get("sortOrder") ?? 100,
  });
}
