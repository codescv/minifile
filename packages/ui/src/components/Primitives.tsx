import { useEffect, useRef, useState, type ReactNode } from 'react';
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

export function OverflowMenu({
  items,
  label = 'More options',
  trigger,
}: {
  items: readonly DropdownMenuItemDef[];
  label?: string;
  trigger?: ReactNode;
}) {
  const [open, setOpen] = useState(false);
  const wrapRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!open) return;
    const onDoc = (e: MouseEvent) => {
      if (wrapRef.current && !wrapRef.current.contains(e.target as Node)) {
        setOpen(false);
      }
    };
    document.addEventListener('mousedown', onDoc);
    return () => document.removeEventListener('mousedown', onDoc);
  }, [open]);

  return (
    <div className="mf-menu-anchor" ref={wrapRef}>
      <button
        type="button"
        className="mf-icon-btn"
        aria-label={label}
        aria-expanded={open}
        onClick={(e) => {
          e.stopPropagation();
          setOpen((v) => !v);
        }}
      >
        {trigger ?? <MoreVertIcon />}
      </button>
      {open && (
        <div className="mf-menu" role="menu">
          {items.map((item) => (
            <button
              key={item.id}
              type="button"
              role="menuitem"
              disabled={item.disabled}
              className={`mf-menu-item${item.danger ? ' mf-danger' : ''}`}
              onClick={(e) => {
                e.stopPropagation();
                setOpen(false);
                item.onClick();
              }}
            >
              {item.icon}
              <span>{item.label}</span>
            </button>
          ))}
        </div>
      )}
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
