import { describe, expect, it, vi } from "vite-plus/test";

import { resolveLinkTarget } from "./browserLinkTarget";

vi.mock("~/hooks/useSettings", () => ({
  ensureClientSettingsHydrated: async () => undefined,
  getClientSettings: () => ({ browserLinkTarget: "system", openLinksInPreviewPattern: "" }),
}));

import { urlMatchesPreviewLinkPattern } from "./previewLinkPattern";

describe("urlMatchesPreviewLinkPattern", () => {
  it("matches URLs against the pattern", () => {
    expect(
      urlMatchesPreviewLinkPattern(String.raw`^https://github\.com/`, "https://github.com/t3/t3"),
    ).toBe(true);
    expect(
      urlMatchesPreviewLinkPattern(String.raw`^https://github\.com/`, "https://example.com/"),
    ).toBe(false);
  });

  it("matches nothing for an empty or whitespace pattern", () => {
    expect(urlMatchesPreviewLinkPattern("", "https://example.com/")).toBe(false);
    expect(urlMatchesPreviewLinkPattern("   ", "https://example.com/")).toBe(false);
  });

  it("matches nothing for an invalid pattern", () => {
    expect(urlMatchesPreviewLinkPattern("(unclosed", "https://example.com/")).toBe(false);
  });

  it("recompiles when the pattern changes", () => {
    expect(urlMatchesPreviewLinkPattern("github", "https://github.com/")).toBe(true);
    expect(urlMatchesPreviewLinkPattern("gitlab", "https://github.com/")).toBe(false);
  });
});

describe("pattern link targets", () => {
  it("overrides the default while retaining modifier, scheme and runtime guards", () => {
    const input = {
      url: "https://example.com/docs",
      event: { metaKey: false, ctrlKey: false },
      preference: "system" as const,
      canOpenInApp: true,
      previewPattern: "example\\.com",
    };
    expect(resolveLinkTarget(input)).toBe("app");
    expect(resolveLinkTarget({ ...input, url: "https://other.com" })).toBe("system");
    for (const event of [
      { metaKey: true },
      { ctrlKey: true },
      { shiftKey: true },
      { altKey: true },
      { button: 1 },
    ]) {
      expect(resolveLinkTarget({ ...input, event: { ...input.event, ...event } })).toBe("system");
    }
    expect(resolveLinkTarget({ ...input, url: "mailto:a@example.com" })).toBe("system");
    expect(resolveLinkTarget({ ...input, canOpenInApp: false })).toBe("system");
    expect(resolveLinkTarget({ ...input, previewPattern: "[" })).toBe("system");
  });
});
