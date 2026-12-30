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
  const {
    activeOperations,
    failedOperations,
    retryFailedOperation,
    dismissFailedOperation,
    platform,
    handleBridgeError,
    t,
  } = useApp();

  const activeIds = new Set(activeOperations.map((op) => op.id));
  const extraFailed = failedOperations.filter((op) => !activeIds.has(op.id));
  const hasAny = activeOperations.length > 0 || extraFailed.length > 0;

  return (
    <BottomSheet
      open={open}
      title={t('active_operations')}
      onClose={onClose}
      testId="active-operations-sheet"
    >
      {!hasAny ? (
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
                      onClick={() =>
                        void platform.vfs
                          .cancelOperation({ operationId: op.id })
                          .catch((err) => handleBridgeError(err))
                      }
                    >
                      {t('cancel')}
                    </button>
                  )}
                  {op.errorSummary && (
                    <button
                      type="button"
                      className="mf-btn mf-btn-tonal mf-btn-sm"
                      onClick={() => void retryFailedOperation(op.id)}
                    >
                      {t('retry')}
                    </button>
                  )}
                </div>
              </div>
            );
          })}

          {extraFailed.map((op) => (
            <div
              key={op.id}
              className="mf-card mf-card-padded mf-flex-col"
              data-testid={`failed-op-${op.id}`}
            >
              <div className="mf-flex-between">
                <strong>{op.message || t('operation_failed')}</strong>
                <span className="mf-badge mf-text-error">{op.kind}</span>
              </div>
              <div className="mf-text-error">{op.error}</div>
              <div className="mf-flex-row" style={{ justifyContent: 'flex-end' }}>
                <button
                  type="button"
                  className="mf-btn mf-btn-text mf-btn-sm"
                  onClick={() => dismissFailedOperation(op.id)}
                >
                  {t('dismiss')}
                </button>
                <button
                  type="button"
                  className="mf-btn mf-btn-tonal mf-btn-sm"
                  data-testid={`retry-op-${op.id}`}
                  onClick={() => void retryFailedOperation(op.id)}
                >
                  {t('retry')}
                </button>
              </div>
            </div>
          ))}
        </div>
      )}
    </BottomSheet>
  );
}
