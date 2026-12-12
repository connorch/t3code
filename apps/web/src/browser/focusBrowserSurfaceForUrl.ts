import type { ScopedThreadRef } from "@t3tools/contracts";
import { parseUrl } from "@t3tools/shared/url";

import {
  isPreviewSupportedInRuntime,
  previewNavStatus,
  readThreadPreviewState,
  setActivePreviewTab,
} from "~/previewStateStore";
import {
  rightPanelHostRef,
  selectThreadRightPanelState,
  useRightPanelStore,
} from "~/rightPanelStore";

/** Reuses a browser surface at its current URL without navigating or reloading it. */
export function focusBrowserSurfaceForUrl(ref: ScopedThreadRef, url: string): boolean {
  const threadRef = rightPanelHostRef(ref);
  const target = parseUrl(url);
  if (!target) return false;

  const panel = useRightPanelStore.getState();
  const { surfaces } = selectThreadRightPanelState(panel.byThreadKey, threadRef);
  const { sessions, desktopByTabId } = readThreadPreviewState(threadRef);
  for (const surface of surfaces) {
    if (surface.kind !== "preview" || surface.resourceId === null) continue;
    const session = sessions[surface.resourceId] ?? null;
    // A desktop-run tab only renders in the desktop app; a web client needs its own tab.
    if (session?.runtime !== "server" && !isPreviewSupportedInRuntime()) continue;
    const status = previewNavStatus(session, desktopByTabId[surface.resourceId] ?? null);
    // A failed load should retry, not resurface the old error.
    if (status._tag === "Idle" || status._tag === "LoadFailed") continue;
    if (parseUrl(status.url)?.href !== target.href) continue;

    panel.activateSurface(threadRef, surface.id);
    setActivePreviewTab(threadRef, surface.resourceId);
    return true;
  }
  return false;
}
