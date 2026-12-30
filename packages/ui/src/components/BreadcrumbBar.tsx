import { Fragment } from 'react';
import { buildBreadcrumbs, type VfsPathString } from '@minifile/platform';
import { ChevronRightIcon } from './Icons.js';

export function BreadcrumbBar({
  currentDir,
  rootBase,
  rootLabel,
  onNavigate,
  onCopyPath,
}: {
  currentDir: VfsPathString;
  rootBase?: VfsPathString | null;
  rootLabel?: string | null;
  onNavigate: (path: VfsPathString) => void;
  onCopyPath?: (path: VfsPathString) => void;
}) {
  const crumbs = buildBreadcrumbs(currentDir, rootBase, rootLabel);

  return (
    <nav className="mf-breadcrumbs" aria-label="Breadcrumbs">
      {crumbs.map((crumb, idx) => {
        const isLast = idx === crumbs.length - 1;
        return (
          <Fragment key={crumb.path}>
            {idx > 0 && <ChevronRightIcon size={14} />}
            <button
              type="button"
              className={`mf-crumb${isLast ? ' mf-current' : ''}`}
              onClick={() => onNavigate(crumb.path)}
              onContextMenu={(e) => {
                if (onCopyPath) {
                  e.preventDefault();
                  onCopyPath(crumb.path);
                }
              }}
            >
              {crumb.label}
            </button>
          </Fragment>
        );
      })}
    </nav>
  );
}
