import { formatBytes } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { BottomSheet } from './Primitives.js';

export function ActiveOperationsSheet({
  open,
  onClose,
}: {
  open: boolean;
  onClose: () => void;
}) {
  const { activeOperations, platform, t } = useApp();

  return (
    <BottomSheet open={open} title={t('active_operations')} onClose={onClose}>
      {activeOperations.length === 0 ? (
        <p className="mf-text-muted">{t('nothing_here_yet')}</p>
      ) : (
        <div className="mf-flex-col">
          {activeOperations.map((op) => {
            const pct =
              op.totalBytes > 0
                ? Math.min(100, Math.round((op.processedBytes / op.totalBytes) * 100))
                : op.totalItems > 0
                  ? Math.min(100, Math.round((op.processedItems / op.totalItems) * 100))
                  : 0;
            return (
              <div key={op.id} className="mf-card mf-card-padded mf-flex-col">
                <div className="mf-flex-between">
                  <strong>{op.title}</strong>
                  <span className="mf-text-muted">{pct}%</span>
                </div>
                <div className="mf-row-subtitle mf-truncate">{op.currentItem}</div>
                <div className="mf-progress-track">
                  <div className="mf-progress-fill" style={{ width: `${pct}%` }} />
                </div>
                <div className="mf-flex-between">
                  <span className="mf-text-muted">
                    {formatBytes(op.processedBytes)} / {formatBytes(op.totalBytes)}
                  </span>
                  {!op.finished && (
                    <button
                      type="button"
                      className="mf-btn mf-btn-text mf-btn-sm"
                      onClick={() => void platform.vfs.cancelOperation({ operationId: op.id })}
                    >
                      {t('cancel')}
                    </button>
                  )}
                  {op.errorSummary && (
                    <button
                      type="button"
                      className="mf-btn mf-btn-tonal mf-btn-sm"
                      onClick={() => void platform.vfs.retryOperation({ operationId: op.id })}
                    >
                      {t('retry')}
                    </button>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      )}
    </BottomSheet>
  );
}
