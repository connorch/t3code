import type { ScopedThreadRef } from "@t3tools/contracts";
import { parseUrl } from "@t3tools/shared/url";

import { previewNavStatus, readThreadPreviewState, setActivePreviewTab } from "~/previewStateStore";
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
    const status = previewNavStatus(
      sessions[surface.resourceId] ?? null,
      desktopByTabId[surface.resourceId] ?? null,
    );
    if (!status || status._tag === "Idle") continue;
    if (parseUrl(status.url)?.href !== target.href) continue;

    panel.activateSurface(threadRef, surface.id);
    setActivePreviewTab(threadRef, surface.resourceId);
    return true;
  }
  return false;
}
