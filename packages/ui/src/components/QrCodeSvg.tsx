import { useMemo } from 'react';
import {
  encodeQrText,
  qrModulesToSvgGeometry,
  unpackQrMatrixDto,
  type QrMatrixDto,
} from '@minifile/platform';

export function QrCodeSvg({
  matrix,
  text,
  sizePx = 200,
  label = 'QR code',
}: {
  matrix?: QrMatrixDto | null;
  text?: string;
  sizePx?: number;
  label?: string;
}) {
  const geom = useMemo(() => {
    try {
      if (matrix) {
        return qrModulesToSvgGeometry(unpackQrMatrixDto(matrix), 4);
      }
      if (text) {
        const encoded = encodeQrText(text);
        return qrModulesToSvgGeometry(encoded.modules, 4);
      }
    } catch {
      return null;
    }
    return null;
  }, [matrix, text]);

  if (!geom) {
    return null;
  }

  return (
    <div className="mf-qr-frame">
      <svg
        width={sizePx}
        height={sizePx}
        viewBox={geom.viewBox}
        role="img"
        aria-label={label}
        shapeRendering="crispEdges"
      >
        <rect width={geom.viewBoxSize} height={geom.viewBoxSize} fill="#ffffff" />
        <path d={geom.path} fill="#111318" />
      </svg>
    </div>
  );
}
