import { useEffect, useState } from 'react';
import { formatBytes } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { ModalDialog, SwitchControl } from './Primitives.js';

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export function FeedbackDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { platform, settings, updateSettings, showSnackbar, handleBridgeError, t } = useApp();
  const [email, setEmail] = useState(settings.agentFeedbackEmail);
  const [title, setTitle] = useState('');
  const [desc, setDesc] = useState('');
  const [includeLogs, setIncludeLogs] = useState(true);
  const [image, setImage] = useState<{ uri: string; name: string; sizeBytes: number } | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (open) {
      setEmail(settings.agentFeedbackEmail);
      setError(null);
    }
  }, [open, settings.agentFeedbackEmail]);

  const handleSend = async () => {
    const trimmedEmail = email.trim();
    if (!EMAIL_RE.test(trimmedEmail)) {
      setError('Enter a valid email address');
      return;
    }
    if (!title.trim() && !desc.trim()) {
      setError('Enter a title or description');
      return;
    }
    try {
      if (trimmedEmail !== settings.agentFeedbackEmail) {
        await updateSettings({ agentFeedbackEmail: trimmedEmail });
      }
      await platform.system.sendAndroidFeedbackEmail({
        to: trimmedEmail,
        title: title.trim() || 'Files Feedback',
        description: desc.trim(),
        ...(image ? { imageUri: image.uri } : {}),
        includeRecentLogs: includeLogs,
      });
      setTitle('');
      setDesc('');
      setImage(null);
      showSnackbar(t('agent_feedback_compose'));
      onClose();
    } catch (err) {
      handleBridgeError(err);
    }
  };

  return (
    <ModalDialog
      open={open}
      title={t('agent_feedback_compose')}
      onClose={onClose}
      testId="feedback-dialog"
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
            {t('cancel')}
          </button>
          <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleSend()}>
            {t('feedback_send')}
          </button>
        </>
      }
    >
      <label className="mf-field">
        <span className="mf-field-label">{t('feedback_email_label')}</span>
        <input
          className="mf-input"
          type="email"
          placeholder="support@example.com"
          value={email}
          onChange={(e) => {
            setEmail(e.target.value);
            setError(null);
          }}
        />
      </label>
      <label className="mf-field">
        <span className="mf-field-label">{t('feedback_title_label')}</span>
        <input className="mf-input" value={title} onChange={(e) => setTitle(e.target.value)} />
      </label>
      <label className="mf-field">
        <span className="mf-field-label">{t('feedback_desc_label')}</span>
        <textarea className="mf-input" rows={4} value={desc} onChange={(e) => setDesc(e.target.value)} />
      </label>

      <div className="mf-flex-between">
        <span>{image ? `${image.name} (${formatBytes(image.sizeBytes)})` : t('feedback_add_image')}</span>
        {image ? (
          <button type="button" className="mf-btn mf-btn-text mf-btn-sm" onClick={() => setImage(null)}>
            {t('feedback_remove_image')}
          </button>
        ) : (
          <button
            type="button"
            className="mf-btn mf-btn-outlined mf-btn-sm"
            onClick={async () => {
              try {
                const picked = await platform.system.pickFeedbackImage();
                if (picked && typeof picked.uri === 'string' && picked.uri.trim().length > 0) {
                  setImage(picked);
                }
              } catch (err) {
                handleBridgeError(err);
              }
            }}
          >
            {t('add')}
          </button>
        )}
      </div>

      <div className="mf-flex-between">
        <span>{t('feedback_include_logs')}</span>
        <SwitchControl
          checked={includeLogs}
          onChange={setIncludeLogs}
          label={t('feedback_include_logs')}
        />
      </div>
      {error && <div className="mf-text-error">{error}</div>}
    </ModalDialog>
  );
}
