import { useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { createPortal } from 'react-dom';
import { useOptionalApp } from '../app/AppContext.js';
import { BackIcon, CloseIcon, MoreVertIcon } from './Icons.js';

export function TopAppBar({
  title,
  onBack,
  backLabel = 'Back',
  actions,
  contextual = false,
  leftSlot,
}: {
  title: ReactNode;
  onBack?: () => void;
  backLabel?: string;
  actions?: ReactNode;
  contextual?: boolean;
  leftSlot?: ReactNode;
}) {
  return (
    <header className={`mf-topbar${contextual ? ' mf-contextual' : ''}`}>
      {leftSlot}
      {onBack && (
        <button type="button" className="mf-icon-btn" onClick={onBack} aria-label={backLabel}>
          <BackIcon />
        </button>
      )}
      <h1 className="mf-topbar-title">{title}</h1>
      {actions && <div className="mf-topbar-actions">{actions}</div>}
    </header>
  );
}

export function SwitchControl({
  checked,
  onChange,
  label,
  disabled = false,
}: {
  checked: boolean;
  onChange: (next: boolean) => void;
  label: string;
  disabled?: boolean;
}) {
  return (
    <button
      type="button"
      role="switch"
      aria-checked={checked}
      aria-label={label}
      disabled={disabled}
      className="mf-switch"
      onClick={(e) => {
        e.stopPropagation();
        if (!disabled) onChange(!checked);
      }}
    >
      <span className="mf-switch-thumb" />
    </button>
  );
}

export function ModalDialog({
  open,
  title,
  onClose,
  children,
  footer,
  testId,
  disableBackClose = false,
}: {
  open: boolean;
  title: string;
  onClose: () => void;
  children: ReactNode;
  footer?: ReactNode;
  testId?: string;
  disableBackClose?: boolean;
}) {
  const app = useOptionalApp();
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && !disableBackClose) onCloseRef.current();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [open, disableBackClose]);

  useEffect(() => {
    if (!open || !app) return;
    return app.registerBackHandler(() => {
      if (!disableBackClose) onCloseRef.current();
      return true;
    });
  }, [open, app, disableBackClose]);

  if (!open) return null;
  const content = (
    <div className="mf-scrim" onClick={onClose} role="presentation">
      <div
        className="mf-dialog"
        role="dialog"
        aria-modal="true"
        aria-label={title}
        data-testid={testId}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="mf-modal-header">
          <h2 className="mf-modal-title">{title}</h2>
          <button type="button" className="mf-icon-btn" onClick={onClose} aria-label="Close">
            <CloseIcon size={18} />
          </button>
        </div>
        <div className="mf-modal-body">{children}</div>
        {footer && <div className="mf-modal-footer">{footer}</div>}
      </div>
    </div>
  );
  return typeof document !== 'undefined' ? createPortal(content, document.body) : content;
}

export function BottomSheet({
  open,
  title,
  onClose,
  children,
  footer,
  testId,
  disableBackClose = false,
}: {
  open: boolean;
  title: string;
  onClose: () => void;
  children: ReactNode;
  footer?: ReactNode;
  testId?: string;
  disableBackClose?: boolean;
}) {
  const app = useOptionalApp();
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && !disableBackClose) onCloseRef.current();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [open, disableBackClose]);

  useEffect(() => {
    if (!open || !app) return;
    return app.registerBackHandler(() => {
      if (!disableBackClose) onCloseRef.current();
      return true;
    });
  }, [open, app, disableBackClose]);

  if (!open) return null;
  const content = (
    <div className="mf-scrim mf-sheet-scrim" onClick={onClose} role="presentation">
      <div
        className="mf-sheet"
        role="dialog"
        aria-modal="true"
        aria-label={title}
        data-testid={testId}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="mf-sheet-handle" />
        <div className="mf-modal-header">
          <h2 className="mf-modal-title">{title}</h2>
          <button type="button" className="mf-icon-btn" onClick={onClose} aria-label="Close">
            <CloseIcon size={18} />
          </button>
        </div>
        <div className="mf-modal-body">{children}</div>
        {footer && <div className="mf-modal-footer">{footer}</div>}
      </div>
    </div>
  );
  return typeof document !== 'undefined' ? createPortal(content, document.body) : content;
}

export interface DropdownMenuItemDef {
  readonly id: string;
  readonly label: string;
  readonly icon?: ReactNode;
  readonly danger?: boolean;
  readonly disabled?: boolean;
  readonly onClick: () => void;
}

export interface MenuAnchorRect {
  readonly top: number;
  readonly right: number;
  readonly bottom: number;
  readonly left: number;
  readonly width: number;
  readonly height: number;
}

export interface MenuInsets {
  readonly top: number;
  readonly right: number;
  readonly bottom: number;
  readonly left: number;
}

export interface ComputedMenuPosition {
  readonly top: number;
  readonly left: number;
  readonly maxHeight: number;
  readonly maxWidth: number;
  readonly placement: 'below' | 'above' | 'clamped';
}

export function computeMenuPosition({
  anchor,
  menuWidth,
  menuHeight,
  viewportWidth,
  viewportHeight,
  insets,
  gap = 4,
  minMargin = 8,
}: {
  anchor: MenuAnchorRect;
  menuWidth: number;
  menuHeight: number;
  viewportWidth: number;
  viewportHeight: number;
  insets?: Partial<MenuInsets>;
  gap?: number;
  minMargin?: number;
}): ComputedMenuPosition {
  const padTop = Math.max(minMargin, insets?.top ?? 0);
  const padRight = Math.max(minMargin, insets?.right ?? 0);
  const padBottom = Math.max(minMargin, insets?.bottom ?? 0);
  const padLeft = Math.max(minMargin, insets?.left ?? 0);

  const availW = Math.max(0, viewportWidth - padLeft - padRight);
  const availH = Math.max(0, viewportHeight - padTop - padBottom);
  const maxWidth = availW > 0 ? availW : Math.max(160, menuWidth);
  const effectiveW = Math.min(Math.max(0, menuWidth), maxWidth);

  // Horizontal: right-align to anchor's right edge, clamped within safe viewport bounds.
  const desiredLeft = anchor.right - effectiveW;
  const maxLeft = Math.max(padLeft, viewportWidth - padRight - effectiveW);
  const left = Math.round(Math.min(Math.max(desiredLeft, padLeft), maxLeft));

  const naturalH = Math.max(0, menuHeight);

  if (availH <= 0) {
    return {
      top: Math.round(anchor.bottom + gap),
      left,
      maxHeight: Math.max(120, Math.round(viewportHeight * 0.7)),
      maxWidth: Math.round(maxWidth),
      placement: 'below',
    };
  }

  const maxCap = Math.min(availH, Math.max(240, Math.round(viewportHeight * 0.75)));
  const topBelow = Math.max(padTop, anchor.bottom + gap);
  const spaceBelow = viewportHeight - padBottom - topBelow;
  const bottomAbove = Math.min(viewportHeight - padBottom, anchor.top - gap);
  const spaceAbove = bottomAbove - padTop;

  // Prefer opening below anchor when the full menu fits.
  if (spaceBelow > 0 && naturalH <= spaceBelow) {
    return {
      top: Math.round(topBelow),
      left,
      maxHeight: Math.max(1, Math.round(Math.min(maxCap, spaceBelow))),
      maxWidth: Math.round(maxWidth),
      placement: 'below',
    };
  }

  // Flip above anchor when the full menu fits above.
  if (spaceAbove > 0 && naturalH <= spaceAbove) {
    const maxHeight = Math.max(1, Math.round(Math.min(maxCap, spaceAbove)));
    const usedH = Math.min(naturalH, maxHeight);
    return {
      top: Math.round(Math.max(padTop, bottomAbove - usedH)),
      left,
      maxHeight,
      maxWidth: Math.round(maxWidth),
      placement: 'above',
    };
  }

  // Neither side fits the full menu cleanly. If both sides are tight (e.g. short landscape
  // viewport), clamp cleanly inside the safe viewport so the menu remains scrollable and visible.
  if (spaceBelow < 120 && spaceAbove < 120 && availH >= 120) {
    const usedH = Math.min(naturalH, availH);
    const clampedTop = Math.min(
      Math.max(padTop, anchor.bottom + gap),
      Math.max(padTop, viewportHeight - padBottom - usedH),
    );
    const clampedMaxH = Math.max(1, Math.round(Math.min(availH, viewportHeight - padBottom - clampedTop)));
    return {
      top: Math.round(clampedTop),
      left,
      maxHeight: clampedMaxH,
      maxWidth: Math.round(maxWidth),
      placement: 'clamped',
    };
  }

  if (spaceAbove > spaceBelow) {
    const maxHeight = Math.max(1, Math.round(Math.min(maxCap, Math.max(0, spaceAbove))));
    const usedH = Math.min(naturalH, maxHeight);
    return {
      top: Math.round(Math.max(padTop, bottomAbove - usedH)),
      left,
      maxHeight,
      maxWidth: Math.round(maxWidth),
      placement: 'above',
    };
  }

  return {
    top: Math.round(topBelow),
    left,
    maxHeight: Math.max(1, Math.round(Math.min(maxCap, Math.max(0, spaceBelow)))),
    maxWidth: Math.round(maxWidth),
    placement: 'below',
  };
}

export function OverflowMenu({
  items,
  label = 'More options',
  trigger,
  triggerClassName = 'mf-icon-btn',
  triggerTestId,
  menuRole = 'menu',
  itemRole = 'menuitem',
}: {
  items: readonly DropdownMenuItemDef[];
  label?: string;
  trigger?: ReactNode;
  triggerClassName?: string;
  triggerTestId?: string;
  menuRole?: 'menu' | 'group';
  itemRole?: 'menuitem' | 'button';
}) {
  const app = useOptionalApp();
  const [open, setOpen] = useState(false);
  const [pos, setPos] = useState<ComputedMenuPosition | null>(null);
  const wrapRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const layerRef = useRef<HTMLDivElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);
  const wasAnchorVisibleRef = useRef(false);
  const openedRouteKeyRef = useRef<string | null>(null);
  const hasAutoFocusedRef = useRef(false);

  const routeKey = app
    ? `${app.nav.activeTab}|${app.nav.currentDir ?? ''}|${app.nav.overlay?.kind ?? ''}|${app.nav.galleryLibraryActive ? '1' : '0'}`
    : '';

  const closeMenu = useCallback((restoreFocus = false) => {
    setOpen(false);
    setPos(null);
    wasAnchorVisibleRef.current = false;
    openedRouteKeyRef.current = null;
    hasAutoFocusedRef.current = false;
    if (restoreFocus) triggerRef.current?.focus();
  }, []);

  // Auto-close if navigation switches tabs, directories, or overlays while open.
  useEffect(() => {
    if (!open) {
      openedRouteKeyRef.current = null;
      return;
    }
    if (openedRouteKeyRef.current === null) {
      openedRouteKeyRef.current = routeKey;
    } else if (openedRouteKeyRef.current !== routeKey) {
      closeMenu(false);
    }
  }, [open, routeKey, closeMenu]);

  const updatePosition = useCallback(() => {
    const triggerEl = triggerRef.current;
    const menuEl = menuRef.current;
    if (!triggerEl || !menuEl || typeof window === 'undefined') return;

    const vv = window.visualViewport;
    const viewportWidth = vv
      ? Math.min(window.innerWidth, Math.round(vv.offsetLeft + vv.width))
      : window.innerWidth;
    const viewportHeight = vv
      ? Math.min(window.innerHeight, Math.round(vv.offsetTop + vv.height))
      : window.innerHeight;

    const tr = triggerEl.getBoundingClientRect();
    const hasSize = tr.width > 0 || tr.height > 0;
    const inViewport =
      tr.bottom > 0 &&
      tr.top < viewportHeight &&
      tr.right > 0 &&
      tr.left < viewportWidth;

    if (hasSize && inViewport) {
      wasAnchorVisibleRef.current = true;
    } else if (wasAnchorVisibleRef.current && (!triggerEl.isConnected || !hasSize || !inViewport)) {
      closeMenu(false);
      return;
    }

    const layerStyle = layerRef.current ? window.getComputedStyle(layerRef.current) : null;
    const insets: MenuInsets = {
      top: parseFloat(layerStyle?.paddingTop ?? '') || 0,
      right: parseFloat(layerStyle?.paddingRight ?? '') || 0,
      bottom: parseFloat(layerStyle?.paddingBottom ?? '') || 0,
      left: parseFloat(layerStyle?.paddingLeft ?? '') || 0,
    };

    const menuStyle = window.getComputedStyle(menuEl);
    const borderY =
      (parseFloat(menuStyle.borderTopWidth) || 0) +
      (parseFloat(menuStyle.borderBottomWidth) || 0);
    const menuWidth = menuEl.offsetWidth || 210;
    const menuHeight = menuEl.scrollHeight > 0 ? menuEl.scrollHeight + borderY : menuEl.offsetHeight;

    const next = computeMenuPosition({
      anchor: {
        top: tr.top,
        right: tr.right,
        bottom: tr.bottom,
        left: tr.left,
        width: tr.width,
        height: tr.height,
      },
      menuWidth,
      menuHeight,
      viewportWidth,
      viewportHeight,
      insets,
    });

    setPos((prev) =>
      prev &&
      prev.top === next.top &&
      prev.left === next.left &&
      prev.maxHeight === next.maxHeight &&
      prev.maxWidth === next.maxWidth &&
      prev.placement === next.placement
        ? prev
        : next,
    );
  }, [closeMenu]);

  useLayoutEffect(() => {
    if (!open) {
      setPos(null);
      wasAnchorVisibleRef.current = false;
      hasAutoFocusedRef.current = false;
      return;
    }
    updatePosition();
    let rafId = 0;
    const schedule = () => {
      if (rafId) return;
      rafId = window.requestAnimationFrame(() => {
        rafId = 0;
        updatePosition();
      });
    };
    const onScroll = (e: Event) => {
      const target = e.target;
      if (menuRef.current && target instanceof Node && menuRef.current.contains(target)) {
        return;
      }
      schedule();
    };
    let resizeObserver: ResizeObserver | null = null;
    if (typeof ResizeObserver !== 'undefined' && menuRef.current) {
      resizeObserver = new ResizeObserver(schedule);
      resizeObserver.observe(menuRef.current);
    }
    window.addEventListener('resize', schedule);
    window.addEventListener('scroll', onScroll, true);
    window.addEventListener('transitionend', schedule, true);
    window.visualViewport?.addEventListener('resize', schedule);
    window.visualViewport?.addEventListener('scroll', schedule);
    return () => {
      if (rafId) window.cancelAnimationFrame(rafId);
      resizeObserver?.disconnect();
      window.removeEventListener('resize', schedule);
      window.removeEventListener('scroll', onScroll, true);
      window.removeEventListener('transitionend', schedule, true);
      window.visualViewport?.removeEventListener('resize', schedule);
      window.visualViewport?.removeEventListener('scroll', schedule);
    };
  }, [open, items.length, updatePosition]);

  // Move focus into the portaled menu once positioned so keyboard/AT order stays unbroken.
  useEffect(() => {
    if (!open || !pos || hasAutoFocusedRef.current) return;
    const menuEl = menuRef.current;
    if (!menuEl) return;
    hasAutoFocusedRef.current = true;
    const firstEnabled = menuEl.querySelector<HTMLButtonElement>('button:not(:disabled)');
    (firstEnabled ?? menuEl).focus({ preventScroll: true });
  }, [open, pos]);

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        closeMenu(true);
      }
    };
    const onDocMouseDown = (e: MouseEvent) => {
      const target = e.target as Node | null;
      if (
        target &&
        !wrapRef.current?.contains(target) &&
        !layerRef.current?.contains(target)
      ) {
        closeMenu(false);
      }
    };
    window.addEventListener('keydown', onKey);
    document.addEventListener('mousedown', onDocMouseDown);
    return () => {
      window.removeEventListener('keydown', onKey);
      document.removeEventListener('mousedown', onDocMouseDown);
    };
  }, [open, closeMenu]);

  useEffect(() => {
    if (!open || !app) return;
    return app.registerBackHandler(() => {
      closeMenu(true);
      return true;
    });
  }, [open, app, closeMenu]);

  const stopPortalEvent = (e: { stopPropagation: () => void }) => {
    e.stopPropagation();
  };

  const handleMenuKeyDown = (e: React.KeyboardEvent<HTMLDivElement>) => {
    e.stopPropagation();
    if (e.key === 'Escape') {
      e.preventDefault();
      closeMenu(true);
      return;
    }
    if (e.key === 'Tab') {
      e.preventDefault();
      closeMenu(true);
      return;
    }
    if (
      e.key !== 'ArrowDown' &&
      e.key !== 'ArrowUp' &&
      e.key !== 'Home' &&
      e.key !== 'End'
    ) {
      return;
    }
    const menuEl = menuRef.current;
    if (!menuEl) return;
    const enabled = Array.from(menuEl.querySelectorAll<HTMLButtonElement>('button:not(:disabled)'));
    if (enabled.length === 0) return;
    e.preventDefault();
    const curIdx = enabled.indexOf(document.activeElement as HTMLButtonElement);
    let nextIdx = 0;
    if (e.key === 'ArrowDown') {
      nextIdx = curIdx >= 0 ? (curIdx + 1) % enabled.length : 0;
    } else if (e.key === 'ArrowUp') {
      nextIdx = curIdx >= 0 ? (curIdx - 1 + enabled.length) % enabled.length : enabled.length - 1;
    } else if (e.key === 'Home') {
      nextIdx = 0;
    } else if (e.key === 'End') {
      nextIdx = enabled.length - 1;
    }
    enabled[nextIdx]?.focus({ preventScroll: true });
  };

  const menuLayer = open ? (
    <div
      ref={layerRef}
      className="mf-menu-layer"
      onClick={stopPortalEvent}
      onPointerDown={stopPortalEvent}
      onPointerMove={stopPortalEvent}
      onPointerUp={stopPortalEvent}
      onPointerCancel={stopPortalEvent}
      onMouseDown={stopPortalEvent}
      onContextMenu={stopPortalEvent}
      onKeyDown={stopPortalEvent}
    >
      <div
        className="mf-menu-backdrop"
        aria-hidden="true"
        data-testid="overflow-menu-backdrop"
        onClick={(e) => {
          e.stopPropagation();
          closeMenu(false);
        }}
      />
      <div
        ref={menuRef}
        className={`mf-menu${pos ? ' mf-menu-ready' : ''}`}
        role={menuRole}
        tabIndex={-1}
        aria-label={label}
        onKeyDown={handleMenuKeyDown}
        {...(pos
          ? {
              'data-placement': pos.placement,
              style: {
                top: `${pos.top}px`,
                left: `${pos.left}px`,
                maxHeight: `${pos.maxHeight}px`,
              },
            }
          : {})}
      >
        {items.map((item) => (
          <button
            key={item.id}
            type="button"
            role={itemRole}
            disabled={item.disabled}
            className={`mf-menu-item${item.danger ? ' mf-danger' : ''}`}
            onClick={(e) => {
              e.stopPropagation();
              closeMenu(false);
              item.onClick();
            }}
          >
            {item.icon}
            <span>{item.label}</span>
          </button>
        ))}
      </div>
    </div>
  ) : null;

  return (
    <div className="mf-menu-anchor" ref={wrapRef}>
      <button
        ref={triggerRef}
        type="button"
        className={triggerClassName}
        aria-label={label}
        aria-haspopup={menuRole === 'menu' ? 'menu' : true}
        aria-expanded={open}
        {...(triggerTestId ? { 'data-testid': triggerTestId } : {})}
        onClick={(e) => {
          e.stopPropagation();
          if (open) {
            closeMenu(false);
          } else {
            setOpen(true);
          }
        }}
        onKeyDown={(e) => {
          if (e.key === 'Enter' || e.key === ' ') {
            e.stopPropagation();
          }
        }}
      >
        {trigger ?? <MoreVertIcon />}
      </button>
      {menuLayer && (typeof document !== 'undefined' ? createPortal(menuLayer, document.body) : menuLayer)}
    </div>
  );
}

export function SnackbarHost({
  message,
  actionLabel,
  onAction,
  onDismiss,
}: {
  message: string;
  actionLabel?: string;
  onAction?: () => void;
  onDismiss: () => void;
}) {
  return (
    <div className="mf-snackbar-host" role="status" aria-live="polite">
      <div className="mf-snackbar">
        <span className="mf-snackbar-msg">{message}</span>
        {actionLabel && onAction && (
          <button
            type="button"
            className="mf-snackbar-action"
            onClick={() => {
              onAction();
              onDismiss();
            }}
          >
            {actionLabel}
          </button>
        )}
      </div>
    </div>
  );
}
