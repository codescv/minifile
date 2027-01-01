# Third-Party Notices

This repository includes code whose decoding algorithms are derived from the following third-party open-source software.

## libarchive

Files derived from libarchive (https://github.com/libarchive/libarchive, release v3.8.12):
- Android/JVM (`packages/host-android/android/app/src/main/java/com/minifile/explorer/core/ops/rar/`):
  `RarFormat.kt`, `RarHeaderReader.kt`, `RarBitReader.kt`, `RarHuffman.kt`, `Rar29Unpacker.kt`, `Rar29Filters.kt`, `RarPpmd7.kt`, `Rar5Unpacker.kt`, `RarArchiveReader.kt`
- iOS/Swift (`packages/host-ios/MiniFile/Kit/Core/Rar/`):
  `RarFormat.swift`, `RarHeaderReader.swift`, `RarBitReader.swift`, `RarHuffman.swift`, `Rar29Unpacker.swift`, `Rar29Filters.swift`, `RarPpmd7.swift`, `Rar5Unpacker.swift`, `RarArchiveReader.swift`

Specifically derived from:
- `libarchive/archive_read_support_format_rar.c` — Copyright (c) 2003-2007 Tim Kientzle; Copyright (c) 2011 Andres Mejia
- `libarchive/archive_read_support_format_rar5.c` — Copyright (c) 2018 Grzegorz Antoniak (http://antoniak.org)

Licensed under the BSD 2-Clause License:

```
Copyright (c) 2003-2007 Tim Kientzle
Copyright (c) 2011 Andres Mejia
Copyright (c) 2018 Grzegorz Antoniak (http://antoniak.org)
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer
   in this position and unchanged.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR(S) ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
IN NO EVENT SHALL THE AUTHOR(S) BE LIABLE FOR ANY DIRECT, INDIRECT,
INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT
NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF
THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

### PPMd7 (PPMd var.H)

The PPMd7 range-decoding and context-modeling algorithm (`RarPpmd7.kt` / `RarPpmd7.swift`) is derived from `libarchive/archive_ppmd7.c`, `libarchive/archive_ppmd7_private.h`, and `libarchive/archive_ppmd_private.h`:

```
Ppmd7.c -- PPMdH codec
2010-03-12 : Igor Pavlov : Public domain
This code is based on PPMd var.H (2001): Dmitry Shkarin : Public domain
```

### RAR4 solid streams

libarchive does not implement RAR4 solid archive extraction; solid stream continuation and end-of-block marker handling in `Rar29Unpacker` follow the documented RAR4 end-of-block semantics (symbol 256 NewFile/NewTable trailer in LZ blocks; escape + EOD/table-switch in PPMd blocks).
