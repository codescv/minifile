import { useCallback, useEffect, useState } from 'react';
import {
  buildProbe5gStreamUrl,
  MINIFILE_STREAM_PREFIX,
  type MiniFilePlatform,
} from '@minifile/platform';

export interface SpikeProbeResult {
  readonly id: string;
  readonly status: 'PASS' | 'FAIL' | 'SKIP';
  readonly detail: string;
}

export interface SpikeRunReport {
  readonly ok: boolean;
  readonly platform: string;
  readonly results: readonly SpikeProbeResult[];
}

declare global {
  interface Window {
    __minifileSpikeRerun?: () => Promise<SpikeRunReport>;
    __minifileSpikeLastReport?: SpikeRunReport;
  }
}

/**
 * Hidden `?spike=1` verification harness for:
 * - iOS Forge-on-Mac `MiniFileStreamRangeTests` (`range_fetch_5gb`, `range_416_unsatisfiable`,
 *   `traversal_blocked_403`, `bridge_ping`)
 * - Android M0 on-device `<video>` seek gate (`video_seek_small`, `video_seek_gt2g`)
 */
export function StreamSpikeScreen({ platform }: { platform: MiniFilePlatform }) {
  const [report, setReport] = useState<SpikeRunReport | null>(null);
  const [running, setRunning] = useState(false);

  const runProbes = useCallback(async (): Promise<SpikeRunReport> => {
    setRunning(true);
    const results: SpikeProbeResult[] = [];
    let platformName = 'mock';

    // 1. bridge_ping
    try {
      const caps = await platform.system.getCapabilities();
      platformName = caps.platform;
      results.push({
        id: 'bridge_ping',
        status: caps.appVersion ? 'PASS' : 'FAIL',
        detail: `${caps.platform} v${caps.appVersion} (${caps.buildNumber})`,
      });
    } catch (err) {
      results.push({
        id: 'bridge_ping',
        status: 'FAIL',
        detail: err instanceof Error ? err.message : String(err),
      });
    }

    // 2. range_fetch_5gb (Mode B ?start=&end= on Android; Range header on iOS)
    try {
      const offset4G = 4_294_967_296; // 4 GiB
      const end4G = offset4G + 63;
      const isAndroid = platformName === 'android';
      const url = isAndroid
        ? buildProbe5gStreamUrl({ start: offset4G, end: end4G })
        : buildProbe5gStreamUrl();
      const resp = await fetch(url, isAndroid ? {} : { headers: { Range: `bytes=${offset4G}-${end4G}` } });
      const buf = await resp.arrayBuffer();
      const ok = resp.status === 206 && buf.byteLength === 64;
      results.push({
        id: 'range_fetch_5gb',
        status: ok ? 'PASS' : 'FAIL',
        detail: `status=${resp.status} bytes=${buf.byteLength} cr=${resp.headers.get('content-range') ?? 'none'}`,
      });
    } catch (err) {
      results.push({
        id: 'range_fetch_5gb',
        status: 'FAIL',
        detail: err instanceof Error ? err.message : String(err),
      });
    }

    // 3. range_416_unsatisfiable
    try {
      const hugeStart = 9_999_999_999_999;
      const isAndroid = platformName === 'android';
      const url = isAndroid
        ? buildProbe5gStreamUrl({ start: hugeStart, end: hugeStart + 63 })
        : buildProbe5gStreamUrl();
      const resp = await fetch(
        url,
        isAndroid ? {} : { headers: { Range: `bytes=${hugeStart}-${hugeStart + 63}` } },
      );
      results.push({
        id: 'range_416_unsatisfiable',
        status: resp.status === 416 ? 'PASS' : 'FAIL',
        detail: `status=${resp.status}`,
      });
    } catch (err) {
      results.push({
        id: 'range_416_unsatisfiable',
        status: 'FAIL',
        detail: err instanceof Error ? err.message : String(err),
      });
    }

    // 4. traversal_blocked_403
    try {
      const resp = await fetch(`${MINIFILE_STREAM_PREFIX}media/..%2F..%2Fshared_prefs%2Fminifile.xml`);
      const blocked = resp.status === 400 || resp.status === 403 || resp.status === 404;
      results.push({
        id: 'traversal_blocked_403',
        status: blocked ? 'PASS' : 'FAIL',
        detail: `status=${resp.status}`,
      });
    } catch (err) {
      results.push({
        id: 'traversal_blocked_403',
        status: 'FAIL',
        detail: err instanceof Error ? err.message : String(err),
      });
    }

    // 5 & 6. Android M0 `<video>` seek probes (only invoked when `?videoSmall=` / `?videoGt2g=` query params exist)
    const params = typeof window !== 'undefined' ? new URLSearchParams(window.location.search) : null;
    for (const [probeId, paramKey] of [
      ['video_seek_small', 'videoSmall'],
      ['video_seek_gt2g', 'videoGt2g'],
    ] as const) {
      const videoUrl = params?.get(paramKey);
      if (!videoUrl) {
        results.push({ id: probeId, status: 'SKIP', detail: `No ?${paramKey}= fixture URL provided` });
        continue;
      }
      const outcome = await probeHtml5VideoSeek(videoUrl);
      results.push({ id: probeId, status: outcome.ok ? 'PASS' : 'FAIL', detail: outcome.detail });
    }

    const ok = results.every((r) => r.status !== 'FAIL');
    const finalReport: SpikeRunReport = { ok, platform: platformName, results };
    if (typeof window !== 'undefined') {
      window.__minifileSpikeLastReport = finalReport;
    }
    setReport(finalReport);
    setRunning(false);
    return finalReport;
  }, [platform]);

  useEffect(() => {
    if (typeof window !== 'undefined') {
      window.__minifileSpikeRerun = runProbes;
    }
    void runProbes();
    return () => {
      if (typeof window !== 'undefined') {
        delete window.__minifileSpikeRerun;
      }
    };
  }, [runProbes]);

  return (
    <main className="mf-shell" data-testid="stream-spike-screen">
      <header className="mf-topbar">
        <h1 className="mf-topbar-title">MiniFile Stream Spike (?spike=1)</h1>
        <button
          type="button"
          className="mf-btn mf-btn-primary mf-btn-sm"
          disabled={running}
          onClick={() => void runProbes()}
        >
          {running ? 'Running…' : 'Rerun'}
        </button>
      </header>
      <div className="mf-scroll">
        <div className="mf-card mf-card-padded mf-flex-col" data-testid="spike-report">
          <strong>Overall: {report ? (report.ok ? 'PASS' : 'FAIL') : 'PENDING'}</strong>
          {(report?.results ?? []).map((r) => (
            <div key={r.id} className="mf-flex-between mf-mono" data-testid={`spike-${r.id}`}>
              <span>{r.id}</span>
              <span className={r.status === 'PASS' ? 'mf-badge mf-badge-live' : 'mf-badge'}>
                {r.status}
              </span>
              <span className="mf-text-muted">{r.detail}</span>
            </div>
          ))}
        </div>
      </div>
    </main>
  );
}

async function probeHtml5VideoSeek(url: string): Promise<{ ok: boolean; detail: string }> {
  return new Promise((resolve) => {
    const video = document.createElement('video');
    video.preload = 'metadata';
    video.muted = true;
    video.playsInline = true;

    const timer = setTimeout(() => {
      cleanup();
      resolve({ ok: false, detail: 'timeout waiting for seeked event' });
    }, 15_000);

    const cleanup = () => {
      clearTimeout(timer);
      video.src = '';
    };

    video.onloadedmetadata = () => {
      const target = Number.isFinite(video.duration) && video.duration > 1 ? video.duration * 0.75 : 5;
      video.currentTime = target;
    };
    video.onseeked = () => {
      const ct = video.currentTime;
      cleanup();
      resolve({ ok: ct > 0, detail: `seeked currentTime=${ct.toFixed(2)}s` });
    };
    video.onerror = () => {
      const code = video.error?.code ?? -1;
      cleanup();
      resolve({ ok: false, detail: `MediaError code=${code}` });
    };
    video.src = url;
  });
}
