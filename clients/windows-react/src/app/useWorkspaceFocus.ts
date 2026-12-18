import { useEffect, useRef } from "react";
import { getFocusableModalElements } from "./settingsAccessibility";

export function useWorkspaceFocus(activeSurface: string, onClose: (surface: "workspace") => void) {
  const settingsSurfaceRef = useRef<HTMLElement | null>(null);
  const settingsReturnFocusRef = useRef<HTMLElement | null>(null);
  const settingsOpenRef = useRef(false);

  const settingsOpen = activeSurface !== "workspace";

  useEffect(() => {
    if (!settingsOpen) {
      if (settingsOpenRef.current) {
        settingsOpenRef.current = false;
        const returnFocus = settingsReturnFocusRef.current;
        settingsReturnFocusRef.current = null;
        if (returnFocus?.isConnected) {
          const frame = window.requestAnimationFrame(() => returnFocus.focus({ preventScroll: true }));
          return () => window.cancelAnimationFrame(frame);
        }
      }
      return undefined;
    }

    const surface = settingsSurfaceRef.current;
    if (!surface) return undefined;
    if (!settingsOpenRef.current) {
      const activeElement = document.activeElement;
      if (activeElement instanceof HTMLElement && !surface.contains(activeElement)) {
        settingsReturnFocusRef.current = activeElement;
      }
      settingsOpenRef.current = true;
    }

    const focusable = getFocusableModalElements(surface);
    const initialFocus =
      focusable.find((element) => element.getAttribute("aria-current") === "page") ?? focusable[0];
    (initialFocus ?? surface).focus({ preventScroll: true });

    const handleSettingsKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      event.preventDefault();
      onClose("workspace");
    };
    surface.addEventListener("keydown", handleSettingsKeyDown);
    return () => surface.removeEventListener("keydown", handleSettingsKeyDown);
  }, [activeSurface, settingsOpen, onClose]);

  useEffect(() => {
    const visibleModal = () =>
      Array.from(document.querySelectorAll<HTMLElement>('[aria-modal="true"]'))
        .filter((modal) => !modal.hidden && modal.getAttribute("aria-hidden") !== "true")
        .filter((modal) => {
          const style = window.getComputedStyle(modal);
          return style.display !== "none" && style.visibility !== "hidden";
        })
        .at(-1);

    const focusNewModal = () => {
      const modal = visibleModal();
      if (!modal || modal.contains(document.activeElement)) return;
      const focusable = getFocusableModalElements(modal);
      (focusable.find((element) => element.hasAttribute("autofocus")) ?? focusable[0] ?? modal).focus({
        preventScroll: true,
      });
    };

    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Tab") return;
      const modal = visibleModal();
      if (!modal) return;
      const focusable = getFocusableModalElements(modal);
      if (focusable.length === 0) {
        event.preventDefault();
        modal.focus({ preventScroll: true });
        return;
      }
      if (!modal.contains(document.activeElement)) {
        event.preventDefault();
        focusable[0].focus({ preventScroll: true });
        return;
      }
      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      if (event.shiftKey && document.activeElement === first) {
        event.preventDefault();
        last.focus({ preventScroll: true });
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault();
        first.focus({ preventScroll: true });
      }
    };

    const knownModals = new Set<HTMLElement>();
    const syncModals = () => {
      const currentModals = Array.from(document.querySelectorAll<HTMLElement>('[aria-modal="true"]'));
      for (const modal of currentModals) {
        if (!knownModals.has(modal)) {
          knownModals.add(modal);
          focusNewModal();
        }
      }
      for (const modal of knownModals) {
        if (!currentModals.includes(modal)) knownModals.delete(modal);
      }
    };

    document.addEventListener("keydown", handleKeyDown, true);
    const observer = new MutationObserver(syncModals);
    observer.observe(document.body, {
      attributes: true,
      attributeFilter: ["aria-modal", "aria-hidden", "hidden"],
      childList: true,
      subtree: true,
    });
    syncModals();
    return () => {
      document.removeEventListener("keydown", handleKeyDown, true);
      observer.disconnect();
    };
  }, []);

  return { settingsSurfaceRef, settingsOpen };
}
