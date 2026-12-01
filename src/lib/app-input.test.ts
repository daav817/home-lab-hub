import { describe, expect, it } from "vitest";
import { appInput } from "./app-input";

const valid = {
  name: "Photos",
  description: "",
  url: "https://photos.energiapower.llc",
  statusUrl: "",
  category: "Family",
  audience: "everyone",
  hidden: false,
  sortOrder: 10,
};

describe("appInput", () => {
  it("accepts a normal app and blanks the empty status address", () => {
    const result = appInput.parse(valid);
    expect(result.statusUrl).toBeNull();
  });

  it.each(["javascript:alert(1)", "data:text/html,hi", "file:///etc/passwd", "not a url"])(
    "rejects %s as a tile link",
    (url) => {
      expect(appInput.safeParse({ ...valid, url }).success).toBe(false);
    },
  );

  it.each([
    "https://virus-scan@energiapower.llc",
    "https://user:secret@photos.energiapower.llc",
  ])("rejects %s because of the login part", (url) => {
    const result = appInput.safeParse({ ...valid, url });
    expect(result.success).toBe(false);
    expect(result.error?.issues[0].message).toContain('"@"');
  });

  it("rejects a login part in the status address too", () => {
    expect(appInput.safeParse({ ...valid, statusUrl: "http://x@server.ns.svc" }).success).toBe(false);
  });

  it("still accepts an @ in the path or query", () => {
    expect(appInput.safeParse({ ...valid, url: "https://photos.energiapower.llc/u/@me?to=a@b" }).success).toBe(true);
  });

  it("rejects a non-web status address", () => {
    expect(appInput.safeParse({ ...valid, statusUrl: "gopher://x" }).success).toBe(false);
  });

  it("rejects an unknown audience", () => {
    expect(appInput.safeParse({ ...valid, audience: "public" }).success).toBe(false);
  });

  it("rejects a blank name", () => {
    expect(appInput.safeParse({ ...valid, name: "   " }).success).toBe(false);
  });
});
