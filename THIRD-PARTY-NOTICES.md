# Third-Party Notices

kiln is released under the MIT License (see [LICENSE](LICENSE)).

Compiled `bin/kiln` binaries statically link the Blood standard library and locked Blood packages
(`bsqlite`, `crypto`, `html`, `http`, `jwt`, `schedule`, `tls`, `tls.awslc`, `tls.io`, `toml`) and AWS-LC, and
compiled `bin/kiln-net` binaries statically link the locked Rust crates listed below from `net/Cargo.lock`. Each entry
lists the applicable upstream license and notices.

Note: Linux release archives also include the worker build-image recipe (`image/build.sh`,
`image/ubuntu-24.04.lock`, and `image/bin/*`). The recipe does not bundle third-party binaries; on
worker setup `image/build.sh` fetches pinned public Ubuntu 24.04 packages, Rust (MIT / Apache-2.0),
Zig (MIT), and `mr-boxington` (MIT) directly from their upstream URLs.

## Blood Standard Library and Packages — MIT License

kiln builds with Blood and links the Blood standard library and locked packages (`bsqlite`, `crypto`,
`html`, `http`, `jwt`, `schedule`, `tls`, `tls.awslc`, `tls.io`, `toml`).

- Copyright (c) 2026 Anomaly
- Licensed under the MIT License (text below)
- Source: <https://github.com/anomalyco/blood>

## Unicode Character Database — Unicode License V3

Unicode character data and property tables in Blood's `std/unicode.blood` and
`std/url/idna/data.blood`, and the normalization tables in `std/text/norm_data.blood`, are Copyright ©
1991-2026 Unicode, Inc.

- Licensed under the Unicode License V3 (text below)
- Source: <https://www.unicode.org/license.txt>

## Zstandard — BSD License

The 4 KiB backward-DP match planner in Blood's `std/compress/deflate/encode/dp.blood` and
`std/compress/deflate/encode/dispatch.blood` is re-implemented from Meta's Zstandard optimal
parser.

- Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved.
- Licensed under the BSD License (text below)
- Source: <https://github.com/facebook/zstd>

## libdeflate — MIT License

The dual-link lazy match search in Blood's `std/compress/deflate/encode/mid.blood` is
re-implemented from libdeflate's `deflate_compress.c`.

- Copyright 2016 Eric Biggers
- Copyright 2024 Google LLC
- Licensed under the MIT License (text below)
- Source: <https://github.com/ebiggers/libdeflate>

## FDLIBM — LicenseRef-FDLIBM

Portions of Blood's `std/math/` (`special.blood`, `exp.blood`, `trig.blood`, `atan.blood`) derive
from Sun Microsystems' FDLIBM.

- Licensed under `LicenseRef-FDLIBM` (Sun Microsystems permissive notices below)
- Source: <https://www.netlib.org/fdlibm/>

1993 notice (SunPro):

```text
Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.

Developed at SunPro, a Sun Microsystems, Inc. business.
Permission to use, copy, modify, and distribute this software
is freely granted, provided that this notice is preserved.
```

1993 notice (SunSoft):

```text
Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.

Developed at SunSoft, a Sun Microsystems, Inc. business.
Permission to use, copy, modify, and distribute this
software is freely granted, provided that this notice
is preserved.
```

2004 notice (`k_tan.c`):

```text
Copyright 2004 Sun Microsystems, Inc.  All Rights Reserved.

Permission to use, copy, modify, and distribute this
software is freely granted, provided that this notice
is preserved.
```

## Żmij — MIT License

The shortest round-trip IEEE-754 decimal formatting algorithm and power-of-ten table layout in
Blood's `std/text/f32.blood` and `std/text/f64.blood` follow Victor Zverovich's Żmij.

- Copyright (c) 2025 Victor Zverovich
- Licensed under the MIT License (text below)
- Source: <https://github.com/vitaut/zmij>

## Dragonbox — Apache License 2.0 with LLVM Exceptions

The shorter-interval check for exact powers of two and register layout conventions in Blood's
`std/text/f32.blood` and `std/text/f64.blood` follow Dragonbox.

- Copyright 2020-2025 Junekey Jeon
- Used under the Apache License, Version 2.0 with LLVM Exceptions (texts below)
- Source: <https://github.com/jk-jeon/dragonbox>

## AWS-LC 5.19.0 — Apache License 2.0, ISC and others

`bin/kiln` statically links `libssl` and `libcrypto` of AWS-LC, which Blood's `tls.awslc` package uses
for HTTPS.

- Source: <https://github.com/aws/aws-lc>

Its `NOTICE` file:

~~~~text
AWS-LC
Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
~~~~

Its `LICENSE` file:

~~~~text
AWS Libcrypto (AWS-LC)

AWS-LC is a fork of BoringSSL, which is itself a fork of OpenSSL.
Content from these and other sources retains their original licensing,
as described below. New files from AWS-LC are made available under the Apache-2.0 license OR the ISC
license. These licenses are reproduced at the bottom of this file.

```
Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
SPDX-License-Identifier: Apache-2.0 OR ISC
```


================================================================================
BoringSSL
================================================================================

BoringSSL is a Google-maintained fork of OpenSSL. Historically, code
authored by Google for BoringSSL was licensed under the ISC License.
BoringSSL has since relicensed upstream to Apache License 2.0. Existing
AWS-LC code originating from BoringSSL retains its ISC license, while
newer code taken from BoringSSL is licensed under Apache License 2.0.

```
Copyright (c) 2014-2024 Google Inc.
SPDX-License-Identifier: ISC
```

Additional individual contributions to BoringSSL-derived code are
covered under the ISC license:

  - Brian Smith (Copyright 2016)
  - Robert Nagy (Copyright 2022)
  - Arm Ltd (Copyright 2020)

```
Copyright (c) 2025-2026 Google Inc.
SPDX-License-Identifier: Apache-2.0
```

================================================================================
OpenSSL
================================================================================

Code derived from the OpenSSL project is licensed under the
Apache License, Version 2.0.

```
Copyright (c) 1998-2011 The OpenSSL Project. All rights reserved.
SPDX-License-Identifier: Apache-2.0
```

Some OpenSSL-derived files also carry the original SSLeay copyright:

```
Copyright (c) 1995-1998 Eric Young (eay@cryptsoft.com). All rights reserved.
SPDX-License-Identifier: Apache-2.0
```

Portions of OpenSSL-derived code include contributions from:

  - Sun Microsystems, Inc. (Copyright 2002)
  - Nokia (Copyright 2005)
  - Intel Corporation (Copyright 2012-2021)

These contributions are covered under the Apache-2.0 license.

================================================================================
mlkem-native
================================================================================

Code from the mlkem-native project is licensed under Apache License 2.0 or MIT or ISC.

```
Copyright (c) The mlkem-native project authors.
SPDX-License-Identifier: Apache-2.0 OR ISC OR MIT
```

================================================================================
mldsa-native
================================================================================

Code from the mldsa-native project is licensed under Apache License 2.0 or MIT or ISC

```
Copyright (c) The mldsa-native project authors.
SPDX-License-Identifier: Apache-2.0 OR ISC OR MIT
```

================================================================================
slhdsa-c
================================================================================

The SLH-DSA implementation in crypto/fipsmodule/slh_dsa is a port of the
slhdsa-c project, which is licensed under Apache License 2.0 or MIT or ISC.

```
Copyright (c) The slhdsa-c project authors.
SPDX-License-Identifier: Apache-2.0 OR ISC OR MIT
```

================================================================================
Third-Party Libraries (compiled into libcrypto/libssl)
================================================================================

Fiat Cryptography
-----------------
Synthesizing Correct-by-Construction Code for Cryptographic Primitives.
See third_party/fiat/LICENSE.

```
Copyright (c) 2015-2020 the fiat-crypto authors.
SPDX-License-Identifier: MIT
```

s2n-bignum
----------
Integer arithmetic routines for cryptography.
See third_party/s2n-bignum/s2n-bignum-imported/LICENSE.

```
Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
SPDX-License-Identifier: Apache-2.0 OR ISC OR MIT-0
```

Note: ML-KEM/SHA3 code within s2n-bignum is licensed as
Apache-2.0 OR ISC OR MIT (with attribution), sourced from the
mlkem-native project.

Jitter Entropy RNG
-------------------
CPU Jitter Random Number Generator Library.
See third_party/jitterentropy/jitterentropy-library/LICENSE.

The Jitter Entropy library is dual-licensed under a BSD-style license
and the GNU General Public License Version 2. Amazon expressly elects
to distribute the package under the 3-Clause BSD License and NOT under
GNU General Public License Version 2.

```
Copyright (C) 2017 - 2025, Stephan Mueller <smueller@chronox.de>.
SPDX-License-Identifier: BSD-3-Clause
```

Keccak / AES Reference Implementations
---------------------------------------
Public domain (CC0) contributions.
https://creativecommons.org/public-domain/cc0

Code from sources and by authors listed in comments on top of the respective files.


================================================================================
Third-Party Libraries (NOT compiled into libcrypto/libssl)
================================================================================

The following are used for testing and build tooling only. Distributing
code linked against AWS-LC (libcrypto/libssl) does NOT trigger these
license obligations.

Google Test
-----------
See third_party/googletest/LICENSE.

```
Copyright 2008 Google Inc.
SPDX-License-Identifier: BSD-3-Clause
```

Go Standard Library
-------------------
Code in ssl/test/runner/ is derived from the Go standard library.

```
Copyright (c) The Go Authors. All rights reserved.
SPDX-License-Identifier: BSD-3-Clause
```

Wycheproof Test Vectors
------------------------
Project Wycheproof is a community managed repository of test vectors that can be used by cryptography library
developers to test against known attacks, specification inconsistencies, and other various implementation bugs.

See third_party/wycheproof_testvectors/LICENSE.

```
SPDX-License-Identifier: Apache-2.0
```


================================================================================
Full License Texts
================================================================================

Apache License 2.0
------------------
Apache License
Version 2.0, January 2004
http://www.apache.org/licenses/

TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

    1. Definitions.

        "License" shall mean the terms and conditions for use, reproduction, and distribution as defined by Sections 1 through 9 of this document.

        "Licensor" shall mean the copyright owner or entity authorized by the copyright owner that is granting the License.

        "Legal Entity" shall mean the union of the acting entity and all other entities that control, are controlled by, or are under common control with that entity. For the purposes of this definition, "control" means (i) the power, direct or indirect, to cause the direction or management of such entity, whether by contract or otherwise, or (ii) ownership of fifty percent (50%) or more of the outstanding shares, or (iii) beneficial ownership of such entity.

        "You" (or "Your") shall mean an individual or Legal Entity exercising permissions granted by this License.

        "Source" form shall mean the preferred form for making modifications, including but not limited to software source code, documentation source, and configuration files.

        "Object" form shall mean any form resulting from mechanical transformation or translation of a Source form, including but not limited to compiled object code, generated documentation, and conversions to other media types.

        "Work" shall mean the work of authorship, whether in Source or Object form, made available under the License, as indicated by a copyright notice that is included in or attached to the work (an example is provided in the Appendix below).

        "Derivative Works" shall mean any work, whether in Source or Object form, that is based on (or derived from) the Work and for which the editorial revisions, annotations, elaborations, or other modifications represent, as a whole, an original work of authorship. For the purposes of this License, Derivative Works shall not include works that remain separable from, or merely link (or bind by name) to the interfaces of, the Work and Derivative Works thereof.

        "Contribution" shall mean any work of authorship, including the original version of the Work and any modifications or additions to that Work or Derivative Works thereof, that is intentionally submitted to Licensor for inclusion in the Work by the copyright owner or by an individual or Legal Entity authorized to submit on behalf of the copyright owner. For the purposes of this definition, "submitted" means any form of electronic, verbal, or written communication sent to the Licensor or its representatives, including but not limited to communication on electronic mailing lists, source code control systems, and issue tracking systems that are managed by, or on behalf of, the Licensor for the purpose of discussing and improving the Work, but excluding communication that is conspicuously marked or otherwise designated in writing by the copyright owner as "Not a Contribution."

        "Contributor" shall mean Licensor and any individual or Legal Entity on behalf of whom a Contribution has been received by Licensor and subsequently incorporated within the Work.
    2. Grant of Copyright License. Subject to the terms and conditions of this License, each Contributor hereby grants to You a perpetual, worldwide, non-exclusive, no-charge, royalty-free, irrevocable copyright license to reproduce, prepare Derivative Works of, publicly display, publicly perform, sublicense, and distribute the Work and such Derivative Works in Source or Object form.
    3. Grant of Patent License. Subject to the terms and conditions of this License, each Contributor hereby grants to You a perpetual, worldwide, non-exclusive, no-charge, royalty-free, irrevocable (except as stated in this section) patent license to make, have made, use, offer to sell, sell, import, and otherwise transfer the Work, where such license applies only to those patent claims licensable by such Contributor that are necessarily infringed by their Contribution(s) alone or by combination of their Contribution(s) with the Work to which such Contribution(s) was submitted. If You institute patent litigation against any entity (including a cross-claim or counterclaim in a lawsuit) alleging that the Work or a Contribution incorporated within the Work constitutes direct or contributory patent infringement, then any patent licenses granted to You under this License for that Work shall terminate as of the date such litigation is filed.
    4. Redistribution. You may reproduce and distribute copies of the Work or Derivative Works thereof in any medium, with or without modifications, and in Source or Object form, provided that You meet the following conditions:
        (a) You must give any other recipients of the Work or Derivative Works a copy of this License; and
        (b) You must cause any modified files to carry prominent notices stating that You changed the files; and
        (c) You must retain, in the Source form of any Derivative Works that You distribute, all copyright, patent, trademark, and attribution notices from the Source form of the Work, excluding those notices that do not pertain to any part of the Derivative Works; and
        (d) If the Work includes a "NOTICE" text file as part of its distribution, then any Derivative Works that You distribute must include a readable copy of the attribution notices contained within such NOTICE file, excluding those notices that do not pertain to any part of the Derivative Works, in at least one of the following places: within a NOTICE text file distributed as part of the Derivative Works; within the Source form or documentation, if provided along with the Derivative Works; or, within a display generated by the Derivative Works, if and wherever such third-party notices normally appear. The contents of the NOTICE file are for informational purposes only and do not modify the License. You may add Your own attribution notices within Derivative Works that You distribute, alongside or as an addendum to the NOTICE text from the Work, provided that such additional attribution notices cannot be construed as modifying the License.

    You may add Your own copyright statement to Your modifications and may provide additional or different license terms and conditions for use, reproduction, or distribution of Your modifications, or for any such Derivative Works as a whole, provided Your use, reproduction, and distribution of the Work otherwise complies with the conditions stated in this License.
    5. Submission of Contributions. Unless You explicitly state otherwise, any Contribution intentionally submitted for inclusion in the Work by You to the Licensor shall be under the terms and conditions of this License, without any additional terms or conditions. Notwithstanding the above, nothing herein shall supersede or modify the terms of any separate license agreement you may have executed with Licensor regarding such Contributions.
    6. Trademarks. This License does not grant permission to use the trade names, trademarks, service marks, or product names of the Licensor, except as required for reasonable and customary use in describing the origin of the Work and reproducing the content of the NOTICE file.
    7. Disclaimer of Warranty. Unless required by applicable law or agreed to in writing, Licensor provides the Work (and each Contributor provides its Contributions) on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied, including, without limitation, any warranties or conditions of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A PARTICULAR PURPOSE. You are solely responsible for determining the appropriateness of using or redistributing the Work and assume any risks associated with Your exercise of permissions under this License.
    8. Limitation of Liability. In no event and under no legal theory, whether in tort (including negligence), contract, or otherwise, unless required by applicable law (such as deliberate and grossly negligent acts) or agreed to in writing, shall any Contributor be liable to You for damages, including any direct, indirect, special, incidental, or consequential damages of any character arising as a result of this License or out of the use or inability to use the Work (including but not limited to damages for loss of goodwill, work stoppage, computer failure or malfunction, or any and all other commercial damages or losses), even if such Contributor has been advised of the possibility of such damages.
    9. Accepting Warranty or Additional Liability. While redistributing the Work or Derivative Works thereof, You may choose to offer, and charge a fee for, acceptance of support, warranty, indemnity, or other liability obligations and/or rights consistent with this License. However, in accepting such obligations, You may act only on Your own behalf and on Your sole responsibility, not on behalf of any other Contributor, and only if You agree to indemnify, defend, and hold each Contributor harmless for any liability incurred by, or claims asserted against, such Contributor by reason of your accepting any such warranty or additional liability.

END OF TERMS AND CONDITIONS

APPENDIX: How to apply the Apache License to your work.

To apply the Apache License to your work, attach the following boilerplate notice, with the fields enclosed by brackets "[]" replaced with your own identifying information. (Don't include the brackets!) The text should be enclosed in the appropriate comment syntax for the file format. We also recommend that a file or class name and description of purpose be included on the same "printed page" as the copyright notice for easier identification within third-party archives.

Copyright [yyyy] [name of copyright owner]

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.

ISC License
-----------
Permission to use, copy, modify, and/or distribute this software for
any purpose with or without fee is hereby granted, provided that the
above copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL
WARRANTIES WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE
AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL
DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR
PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER
TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR
PERFORMANCE OF THIS SOFTWARE.

MIT License
-----------
Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

BSD 3-Clause License
--------------------
Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived
   from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

MIT No Attribution (MIT-0)
--------------------------
Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE. 
~~~~

## kiln-net Rust Crates

`bin/kiln-net` statically links the crates below. Any crate offered under `Apache-2.0` (including
dual-licensed crates such as `MIT OR Apache-2.0`) is used under the Apache License 2.0 (text
below); none of those crates ship an upstream `NOTICE` file. Every other linked crate is listed
with its copyright notice below, followed by the full table of linked crates.

<!-- BEGIN KILN-NET CRATES (generated by scripts/kiln-net-notices.py from net/Cargo.lock) -->
Resolved from `net/Cargo.lock` for `x86_64-unknown-linux-gnu` and `aarch64-apple-darwin` (292 linked runtime crates: 199 used under Apache-2.0, 93 with copyright notices below; excludes dev-dependencies, build-dependencies, and compile-time proc-macro crates).

### Copyright Notices

- `aho-corasick`, `memchr`: Copyright (c) 2015 Andrew Gallant
- `block2`, `objc2`, `objc2-encode`: Copyright Mads Marquart
- `bytes`: Copyright (c) 2018 Carl Lerche
- `cordyceps`: Copyright (c) 2022 Eliza Weisman
- `curve25519-dalek`:
  - Copyright (c) 2016-2021 isis agora lovecruft. All rights reserved.
  - Copyright (c) 2016-2021 Henry de Valence. All rights reserved.
  - Copyright (c) 2022-2026 Tony Arcieri. All rights reserved.
  - Copyright (c) 2022-2026 Michael Rosenberg. All rights reserved.
  - Copyright (c) 2025-2026 The Beneficial AI Foundation. All rights reserved.
- `dashmap`: Copyright (c) 2019 Acrimon
- `data-encoding`, `data-encoding-macro`:
  - Copyright (c) 2015 Julien Cretin
  - Copyright (c) 2017 Google Inc.
- `derive_more`: Copyright (c) 2016 Jelte Fennema
- `ed25519-dalek`: Copyright (c) 2017-2019 isis agora lovecruft. All rights reserved.
- `foldhash`: Copyright (c) 2024 Orson Peters
- `futures-buffered`: Copyright (c) 2022 Conrad Ludgate
- `h2`: Copyright (c) 2017 h2 authors
- `http-body`, `http-body-util`: Copyright (c) 2019-2026 Sean McArthur & Hyper Contributors
- `hyper`: Copyright (c) 2014-2026 Sean McArthur
- `hyper-util`: Copyright (c) 2023-2025 Sean McArthur
- `icu_collections`, `icu_locale_core`, `icu_normalizer`, `icu_normalizer_data`, `icu_properties`, `icu_properties_data`, `icu_provider`, `litemap`, `potential_utf`, `tinystr`, `writeable`, `yoke`, `yoke-derive`, `zerofrom`, `zerofrom-derive`, `zerotrie`, `zerovec`, `zerovec-derive`: Copyright © 2020-2024 Unicode, Inc.
- `lru`: Copyright (c) 2016 Jerome Froelich
- `mac-addr`: Copyright (c) 2025 shellrow
- `matchers`, `sharded-slab`: Copyright (c) 2019 Eliza Weisman
- `mio`: Copyright (c) 2014 Carl Lerche and other MIO contributors
- `netdev`: Copyright (c) 2021-2026 shellrow
- `netlink-packet-core`, `netlink-packet-route`, `netlink-proto`, `netlink-sys`: Copyright Corentin Henry
- `nom`: Copyright (c) 2014-2019 Geoffroy Couprie
- `nu-ansi-term`:
  - Copyright (c) 2014 Benjamin Sago
  - Copyright (c) 2021-2022 The Nushell Project Developers
- `papaya`: Copyright Ibraheem Ahmed
- `pem`: Copyright (c) 2016 Jonathan Creekmore
- `plist`: Copyright (c) 2015 Edward Barnard
- `quick-xml`: Copyright (c) 2016 Johann Tuffe
- `reloadable-core`, `reloadable-state`, `rustls-cert-file-reader`, `rustls-cert-read`, `rustls-cert-reloadable-resolver`: Copyright (c) 2023 MOZGIII
- `ring`:
  - Copyright (c) 2009 The Go Authors. All rights reserved.
  - Copyright 2015 The Chromium Authors. All rights reserved.
  - Copyright 2015-2025 Brian Smith.
- `rustls-webpki`: Copyright 2015 Brian Smith.
- `seize`: Copyright (c) 2022 Ibraheem Ahmed
- `sha1_smol`:
  - Copyright (c) 2018, the respective contributors, as shown by the AUTHORS file.
  - Copyright (c) 2006-2009 Graydon Hoare
  - Copyright (c) 2009-2013 Mozilla Foundation
- `simple-dns`: Copyright (c) 2021 Ilson Roberto Balliego Junior
- `slab`: Copyright (c) 2019 Carl Lerche
- `slotmap`: Copyright (c) 2021 Orson Peters <orsonpeters@gmail.com>
- `spez`: Copyright (c) 2020, Mara Bos <m-ou.se@m-ou.se>
- `spin`: Copyright (c) 2014 Mathijs van de Nes
- `strsim`:
  - Copyright (c) 2015 Danny Guo
  - Copyright (c) 2016 Titus Wormer <tituswormer@gmail.com>
  - Copyright (c) 2018 Akash Kurdekar
- `strum`: Copyright (c) 2019 Peter Glotfelty
- `subtle`:
  - Copyright (c) 2016-2017 Isis Agora Lovecruft, Henry de Valence. All rights reserved.
  - Copyright (c) 2016-2024 Isis Agora Lovecruft. All rights reserved.
- `synstructure`: Copyright 2016 Nika Layzell
- `tokio`, `tokio-stream`, `tokio-util`: Copyright (c) Tokio Contributors
- `tokio-websockets`: Copyright (c) 2021 Jens Reidel
- `tower`, `tower-layer`, `tower-service`: Copyright (c) 2019 Tower Contributors
- `tower-http`: Copyright (c) 2019-2021 Tower Contributors
- `tracing`, `tracing-attributes`, `tracing-core`, `tracing-log`, `tracing-subscriber`: Copyright (c) 2019 Tokio Contributors
- `try-lock`:
  - Copyright (c) 2018-2023 Sean McArthur
  - Copyright (c) 2016 Alex Crichton
- `unicode-ident`: Copyright © 1991-2023 Unicode, Inc.
- `untrusted`: Copyright 2015-2016 Brian Smith.
- `want`: Copyright (c) 2018-2019 Sean McArthur
- `webpki-roots`: Mozilla root certificates from the Common CA Database (CCADB); distributed under CDLA-Permissive-2.0
- `winnow`: Copyright (c) winnow contributors (forked from nom; Geal and other nom contributors retain copyright on their contributions)
- `zmij`: Copyright David Tolnay

### Linked Crates

| Crate | Version | License |
| --- | --- | --- |
| `aead` | `0.6.1` | `MIT OR Apache-2.0` |
| `aes` | `0.9.4` | `MIT OR Apache-2.0` |
| `aes-gcm` | `0.11.1` | `Apache-2.0 OR MIT` |
| `aho-corasick` | `1.1.5` | `Unlicense OR MIT` |
| `anstream` | `1.0.1` | `MIT OR Apache-2.0` |
| `anstyle` | `1.0.15` | `MIT OR Apache-2.0` |
| `anstyle-parse` | `1.0.1` | `MIT OR Apache-2.0` |
| `anstyle-query` | `1.1.6` | `MIT OR Apache-2.0` |
| `anyhow` | `1.0.105` | `MIT OR Apache-2.0` |
| `arc-swap` | `1.9.5` | `MIT OR Apache-2.0` |
| `arrayvec` | `0.7.9` | `MIT OR Apache-2.0` |
| `asn1-rs` | `0.7.2` | `MIT OR Apache-2.0` |
| `asn1-rs-impl` | `0.2.0` | `MIT/Apache-2.0` |
| `async-trait` | `0.1.95` | `MIT OR Apache-2.0` |
| `atomic-waker` | `1.1.2` | `Apache-2.0 OR MIT` |
| `backon` | `1.7.1` | `Apache-2.0` |
| `base16ct` | `1.0.0` | `Apache-2.0 OR MIT` |
| `base64` | `0.22.1` | `MIT OR Apache-2.0` |
| `base64` | `0.23.1` | `MIT OR Apache-2.0` |
| `base64ct` | `1.8.3` | `Apache-2.0 OR MIT` |
| `bit-vec` | `0.9.1` | `Apache-2.0 OR MIT` |
| `bitflags` | `2.13.3` | `MIT OR Apache-2.0` |
| `blake3` | `1.8.9` | `CC0-1.0 OR Apache-2.0 OR Apache-2.0 WITH LLVM-exception` |
| `block-buffer` | `0.12.3` | `MIT OR Apache-2.0` |
| `block2` | `0.6.2` | `MIT` |
| `bytes` | `1.12.2` | `MIT` |
| `cfg-if` | `1.0.5` | `MIT OR Apache-2.0` |
| `chacha20` | `0.10.2` | `MIT OR Apache-2.0` |
| `cipher` | `0.5.3` | `MIT OR Apache-2.0` |
| `clap` | `4.6.10` | `MIT OR Apache-2.0` |
| `clap_builder` | `4.6.10` | `MIT OR Apache-2.0` |
| `clap_lex` | `1.1.2` | `MIT OR Apache-2.0` |
| `cmov` | `0.5.4` | `Apache-2.0 OR MIT` |
| `cobs` | `0.3.0` | `MIT OR Apache-2.0` |
| `colorchoice` | `1.0.6` | `MIT OR Apache-2.0` |
| `const-oid` | `0.10.3` | `Apache-2.0 OR MIT` |
| `constant_time_eq` | `0.6.2` | `CC0-1.0 OR MIT-0 OR Apache-2.0` |
| `cordyceps` | `0.3.5` | `MIT` |
| `core-foundation` | `0.10.1` | `MIT OR Apache-2.0` |
| `core-foundation-sys` | `0.8.7` | `MIT OR Apache-2.0` |
| `cpubits` | `0.1.1` | `MIT OR Apache-2.0` |
| `cpufeatures` | `0.3.2` | `MIT OR Apache-2.0` |
| `crossbeam-utils` | `0.8.23` | `MIT OR Apache-2.0` |
| `crypto-common` | `0.2.2` | `MIT OR Apache-2.0` |
| `ctr` | `0.10.1` | `MIT OR Apache-2.0` |
| `ctutils` | `0.4.9` | `Apache-2.0 OR MIT` |
| `curve25519-dalek` | `5.1.1` | `BSD-3-Clause` |
| `curve25519-dalek-derive` | `0.1.1` | `MIT/Apache-2.0` |
| `dashmap` | `6.2.1` | `MIT` |
| `data-encoding` | `2.12.0` | `MIT` |
| `data-encoding-macro` | `0.1.22` | `MIT` |
| `der` | `0.8.3` | `Apache-2.0 OR MIT` |
| `der-parser` | `10.0.0` | `MIT OR Apache-2.0` |
| `deranged` | `0.5.9` | `MIT OR Apache-2.0` |
| `derive_more` | `2.1.1` | `MIT` |
| `diatomic-waker` | `0.2.3` | `MIT OR Apache-2.0` |
| `digest` | `0.11.3` | `MIT OR Apache-2.0` |
| `dispatch2` | `0.3.1` | `Zlib OR Apache-2.0 OR MIT` |
| `displaydoc` | `0.2.7` | `MIT OR Apache-2.0` |
| `ed25519` | `3.0.0` | `Apache-2.0 OR MIT` |
| `ed25519-dalek` | `3.0.0` | `BSD-3-Clause` |
| `embedded-io` | `0.4.0` | `MIT OR Apache-2.0` |
| `embedded-io` | `0.6.1` | `MIT OR Apache-2.0` |
| `enum-assoc` | `1.5.0` | `MIT OR Apache-2.0` |
| `equivalent` | `1.0.3` | `Apache-2.0 OR MIT` |
| `errno` | `0.3.15` | `MIT OR Apache-2.0` |
| `fastrand` | `2.5.0` | `Apache-2.0 OR MIT` |
| `fixedbitset` | `0.5.9` | `MIT OR Apache-2.0` |
| `fnv` | `1.0.7` | `Apache-2.0 / MIT` |
| `foldhash` | `0.2.0` | `Zlib` |
| `form_urlencoded` | `1.2.3` | `MIT OR Apache-2.0` |
| `futures-buffered` | `0.2.14` | `MIT` |
| `futures-channel` | `0.3.34` | `MIT OR Apache-2.0` |
| `futures-core` | `0.3.34` | `MIT OR Apache-2.0` |
| `futures-io` | `0.3.34` | `MIT OR Apache-2.0` |
| `futures-lite` | `2.7.0` | `Apache-2.0 OR MIT` |
| `futures-sink` | `0.3.34` | `MIT OR Apache-2.0` |
| `futures-task` | `0.3.34` | `MIT OR Apache-2.0` |
| `futures-util` | `0.3.34` | `MIT OR Apache-2.0` |
| `getrandom` | `0.2.17` | `MIT OR Apache-2.0` |
| `getrandom` | `0.4.4` | `MIT OR Apache-2.0` |
| `ghash` | `0.6.0` | `Apache-2.0 OR MIT` |
| `h2` | `0.4.21` | `MIT` |
| `hashbrown` | `0.14.5` | `MIT OR Apache-2.0` |
| `hashbrown` | `0.17.2` | `MIT OR Apache-2.0` |
| `http` | `1.6.0` | `MIT OR Apache-2.0` |
| `http-body` | `1.1.0` | `MIT` |
| `http-body-util` | `0.1.5` | `MIT` |
| `httparse` | `1.10.1` | `MIT OR Apache-2.0` |
| `httpdate` | `1.0.4` | `MIT OR Apache-2.0` |
| `hybrid-array` | `0.4.16` | `MIT OR Apache-2.0` |
| `hyper` | `1.13.1` | `MIT` |
| `hyper-rustls` | `0.27.11` | `Apache-2.0 OR ISC OR MIT` |
| `hyper-util` | `0.1.23` | `MIT` |
| `icu_collections` | `2.4.0` | `Unicode-3.0` |
| `icu_locale_core` | `2.4.0` | `Unicode-3.0` |
| `icu_normalizer` | `2.4.0` | `Unicode-3.0` |
| `icu_normalizer_data` | `2.4.0` | `Unicode-3.0` |
| `icu_properties` | `2.4.0` | `Unicode-3.0` |
| `icu_properties_data` | `2.4.0` | `Unicode-3.0` |
| `icu_provider` | `2.4.0` | `Unicode-3.0` |
| `identity-hash` | `0.1.0` | `Apache-2.0 OR MIT` |
| `idna` | `1.1.0` | `MIT OR Apache-2.0` |
| `idna_adapter` | `1.2.2` | `Apache-2.0 OR MIT` |
| `indexmap` | `2.15.0` | `Apache-2.0 OR MIT` |
| `inout` | `0.2.6` | `MIT OR Apache-2.0` |
| `ipnet` | `2.12.3` | `MIT OR Apache-2.0` |
| `iroh` | `1.7.0` | `MIT OR Apache-2.0` |
| `iroh-base` | `1.7.0` | `MIT OR Apache-2.0` |
| `iroh-dns` | `1.7.0` | `MIT OR Apache-2.0` |
| `iroh-metrics` | `1.0.3` | `MIT OR Apache-2.0` |
| `iroh-relay` | `1.7.0` | `MIT OR Apache-2.0` |
| `is_terminal_polyfill` | `1.70.2` | `MIT OR Apache-2.0` |
| `itoa` | `1.0.19` | `MIT OR Apache-2.0` |
| `keccak` | `0.2.4` | `Apache-2.0 OR MIT` |
| `kem` | `0.3.0` | `Apache-2.0 OR MIT` |
| `lazy_static` | `1.5.1` | `MIT OR Apache-2.0` |
| `libc` | `0.2.192` | `MIT OR Apache-2.0` |
| `linux-raw-sys` | `0.12.1` | `Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT` |
| `litemap` | `0.8.3` | `Unicode-3.0` |
| `lock_api` | `0.4.14` | `MIT OR Apache-2.0` |
| `log` | `0.4.35` | `MIT OR Apache-2.0` |
| `lru` | `0.18.5` | `MIT` |
| `lru` | `0.19.3` | `MIT` |
| `lru-slab` | `0.1.3` | `MIT OR Apache-2.0 OR Zlib` |
| `mac-addr` | `0.3.0` | `MIT` |
| `manyhow` | `0.14.1` | `MIT OR Apache-2.0` |
| `matchers` | `0.2.0` | `MIT` |
| `memchr` | `2.8.4` | `Unlicense OR MIT` |
| `minimal-lexical` | `0.2.1` | `MIT/Apache-2.0` |
| `mio` | `1.2.6` | `MIT` |
| `ml-kem` | `0.3.8` | `Apache-2.0 OR MIT` |
| `module-lattice` | `0.2.7` | `Apache-2.0 OR MIT` |
| `n0-dns-resolver` | `0.1.2` | `MIT OR Apache-2.0` |
| `n0-error` | `1.0.3` | `MIT OR Apache-2.0` |
| `n0-future` | `0.3.2` | `MIT OR Apache-2.0` |
| `n0-watcher` | `1.0.1` | `MIT OR Apache-2.0` |
| `netdev` | `0.48.2` | `MIT` |
| `netlink-packet-core` | `0.9.0` | `MIT` |
| `netlink-packet-route` | `0.33.0` | `MIT` |
| `netlink-proto` | `0.13.0` | `MIT` |
| `netlink-sys` | `0.9.0` | `MIT` |
| `netwatch` | `0.20.3` | `MIT OR Apache-2.0` |
| `nom` | `7.1.3` | `MIT` |
| `noq` | `1.7.0` | `MIT OR Apache-2.0` |
| `noq-proto` | `1.7.0` | `MIT OR Apache-2.0` |
| `noq-udp` | `1.7.0` | `MIT OR Apache-2.0` |
| `nu-ansi-term` | `0.50.3` | `MIT` |
| `num-bigint` | `0.4.8` | `MIT OR Apache-2.0` |
| `num-conv` | `0.2.2` | `MIT OR Apache-2.0` |
| `num-integer` | `0.1.47` | `MIT OR Apache-2.0` |
| `num-traits` | `0.2.19` | `MIT OR Apache-2.0` |
| `num_enum` | `0.7.7` | `BSD-3-Clause OR MIT OR Apache-2.0` |
| `objc2` | `0.6.5` | `MIT` |
| `objc2-core-foundation` | `0.3.2` | `Zlib OR Apache-2.0 OR MIT` |
| `objc2-encode` | `4.1.0` | `MIT` |
| `objc2-security` | `0.3.2` | `Zlib OR Apache-2.0 OR MIT` |
| `objc2-system-configuration` | `0.3.2` | `Zlib OR Apache-2.0 OR MIT` |
| `oid-registry` | `0.8.1` | `MIT OR Apache-2.0` |
| `once_cell` | `1.21.4` | `MIT OR Apache-2.0` |
| `openssl-probe` | `0.2.2` | `MIT OR Apache-2.0` |
| `papaya` | `0.2.5` | `MIT` |
| `parking` | `2.2.1` | `Apache-2.0 OR MIT` |
| `parking_lot_core` | `0.9.12` | `MIT OR Apache-2.0` |
| `pem` | `4.0.1` | `MIT` |
| `pem-rfc7468` | `1.0.0` | `Apache-2.0 OR MIT` |
| `percent-encoding` | `2.3.2` | `MIT OR Apache-2.0` |
| `pin-project` | `1.2.0` | `Apache-2.0 OR MIT` |
| `pin-project-lite` | `0.2.19` | `Apache-2.0 OR MIT` |
| `pkcs8` | `0.11.0` | `Apache-2.0 OR MIT` |
| `plist` | `1.11.1` | `MIT` |
| `polyval` | `0.7.3` | `Apache-2.0 OR MIT` |
| `portable-atomic` | `1.15.0` | `Apache-2.0 OR MIT` |
| `postcard` | `1.2.0` | `MIT OR Apache-2.0` |
| `potential_utf` | `0.1.6` | `Unicode-3.0` |
| `powerfmt` | `0.2.1` | `MIT OR Apache-2.0` |
| `proc-macro2` | `1.0.113` | `MIT OR Apache-2.0` |
| `quick-xml` | `0.43.0` | `MIT` |
| `quote` | `1.0.47` | `MIT OR Apache-2.0` |
| `rand` | `0.10.5` | `MIT OR Apache-2.0` |
| `rand_core` | `0.10.1` | `MIT OR Apache-2.0` |
| `rand_pcg` | `0.10.3` | `MIT OR Apache-2.0` |
| `rcgen` | `0.14.12` | `MIT OR Apache-2.0` |
| `regex-automata` | `0.4.19` | `MIT OR Apache-2.0` |
| `regex-syntax` | `0.8.12` | `MIT OR Apache-2.0` |
| `reloadable-core` | `0.1.0` | `MIT` |
| `reloadable-state` | `0.1.0` | `MIT` |
| `reqwest` | `0.13.6` | `MIT OR Apache-2.0` |
| `ring` | `0.17.14` | `Apache-2.0 AND ISC` |
| `rustc-hash` | `2.1.5` | `Apache-2.0 OR MIT` |
| `rusticata-macros` | `4.1.0` | `MIT/Apache-2.0` |
| `rustix` | `1.1.7` | `Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT` |
| `rustls` | `0.23.49` | `Apache-2.0 OR ISC OR MIT` |
| `rustls-cert-file-reader` | `0.4.2` | `MIT` |
| `rustls-cert-read` | `0.3.0` | `MIT` |
| `rustls-cert-reloadable-resolver` | `0.7.1` | `MIT` |
| `rustls-native-certs` | `0.8.5` | `Apache-2.0 OR ISC OR MIT` |
| `rustls-pki-types` | `1.16.0` | `MIT OR Apache-2.0` |
| `rustls-platform-verifier` | `0.7.1` | `MIT OR Apache-2.0` |
| `rustls-webpki` | `0.103.17` | `ISC` |
| `rustversion` | `1.0.23` | `MIT OR Apache-2.0` |
| `ryu` | `1.0.23` | `Apache-2.0 OR BSL-1.0` |
| `scopeguard` | `1.2.0` | `MIT OR Apache-2.0` |
| `security-framework` | `3.7.0` | `MIT OR Apache-2.0` |
| `security-framework-sys` | `2.17.0` | `MIT OR Apache-2.0` |
| `seize` | `0.5.1` | `MIT` |
| `serde` | `1.0.230` | `MIT OR Apache-2.0` |
| `serde_bytes` | `0.11.19` | `MIT OR Apache-2.0` |
| `serde_core` | `1.0.230` | `MIT OR Apache-2.0` |
| `serde_json` | `1.0.158` | `MIT OR Apache-2.0` |
| `serde_spanned` | `1.1.3` | `MIT OR Apache-2.0` |
| `serdect` | `0.4.3` | `Apache-2.0 OR MIT` |
| `sha1` | `0.11.0` | `MIT OR Apache-2.0` |
| `sha1_smol` | `1.0.1` | `BSD-3-Clause` |
| `sha2` | `0.11.3` | `MIT OR Apache-2.0` |
| `sha3` | `0.12.0` | `MIT OR Apache-2.0` |
| `shake` | `0.1.0` | `MIT OR Apache-2.0` |
| `sharded-slab` | `0.1.7` | `MIT` |
| `signal-hook-registry` | `1.4.9` | `MIT OR Apache-2.0` |
| `signature` | `3.0.0` | `Apache-2.0 OR MIT` |
| `simdutf8` | `0.1.5` | `MIT OR Apache-2.0` |
| `simple-dns` | `0.13.1` | `MIT` |
| `slab` | `0.4.12` | `MIT` |
| `slotmap` | `1.1.1` | `Zlib` |
| `smallvec` | `1.16.7` | `MIT OR Apache-2.0` |
| `socket2` | `0.6.7` | `MIT OR Apache-2.0` |
| `spez` | `0.1.2` | `BSD-2-Clause` |
| `spin` | `0.10.1` | `MIT` |
| `spki` | `0.8.1` | `Apache-2.0 OR MIT` |
| `sponge-cursor` | `0.1.0` | `MIT OR Apache-2.0` |
| `stable_deref_trait` | `1.2.1` | `MIT OR Apache-2.0` |
| `strsim` | `0.11.1` | `MIT` |
| `strum` | `0.28.0` | `MIT` |
| `subtle` | `2.6.1` | `BSD-3-Clause` |
| `syn` | `2.0.119` | `MIT OR Apache-2.0` |
| `syn` | `3.0.14` | `MIT OR Apache-2.0` |
| `sync_wrapper` | `1.0.3` | `Apache-2.0` |
| `synstructure` | `0.14.0` | `MIT` |
| `system-configuration` | `0.8.0` | `MIT OR Apache-2.0` |
| `system-configuration-sys` | `0.6.0` | `MIT OR Apache-2.0` |
| `tempfile` | `3.27.0` | `MIT OR Apache-2.0` |
| `thiserror` | `2.0.27` | `MIT OR Apache-2.0` |
| `thread_local` | `1.1.10` | `MIT OR Apache-2.0` |
| `time` | `0.3.55` | `MIT OR Apache-2.0` |
| `time-core` | `0.1.9` | `MIT OR Apache-2.0` |
| `tinystr` | `0.8.5` | `Unicode-3.0` |
| `tinyvec` | `1.13.3` | `Zlib OR Apache-2.0 OR MIT` |
| `tokio` | `1.55.1` | `MIT` |
| `tokio-rustls` | `0.26.6` | `MIT OR Apache-2.0` |
| `tokio-rustls-acme` | `0.11.0` | `Apache-2.0 OR MIT` |
| `tokio-stream` | `0.1.19` | `MIT` |
| `tokio-util` | `0.7.20` | `MIT` |
| `tokio-websockets` | `0.13.4` | `MIT` |
| `toml` | `1.2.3+spec-1.1.0` | `MIT OR Apache-2.0` |
| `toml_datetime` | `1.1.3+spec-1.1.0` | `MIT OR Apache-2.0` |
| `toml_parser` | `1.1.7+spec-1.1.0` | `MIT OR Apache-2.0` |
| `toml_writer` | `1.2.0+spec-1.1.0` | `MIT OR Apache-2.0` |
| `tower` | `0.5.3` | `MIT` |
| `tower-http` | `0.7.1` | `MIT` |
| `tower-layer` | `0.3.3` | `MIT` |
| `tower-service` | `0.3.3` | `MIT` |
| `tracing` | `0.1.45` | `MIT` |
| `tracing-attributes` | `0.1.32` | `MIT` |
| `tracing-core` | `0.1.37` | `MIT` |
| `tracing-log` | `0.2.0` | `MIT` |
| `tracing-subscriber` | `0.3.24` | `MIT` |
| `try-lock` | `0.2.5` | `MIT` |
| `typenum` | `1.20.1` | `MIT OR Apache-2.0` |
| `unicode-ident` | `1.0.27` | `(MIT OR Apache-2.0) AND Unicode-3.0` |
| `universal-hash` | `0.6.1` | `MIT OR Apache-2.0` |
| `untrusted` | `0.9.0` | `ISC` |
| `url` | `2.5.9` | `MIT OR Apache-2.0` |
| `utf8_iter` | `1.1.0` | `Apache-2.0 OR MIT` |
| `utf8parse` | `0.2.2` | `Apache-2.0 OR MIT` |
| `utf_types` | `1.0.0` | `Apache-2.0 OR MIT` |
| `want` | `0.3.2` | `MIT` |
| `webpki-roots` | `1.0.12` | `CDLA-Permissive-2.0` |
| `winnow` | `1.0.5` | `MIT` |
| `writeable` | `0.6.4` | `Unicode-3.0` |
| `x509-parser` | `0.18.1` | `MIT OR Apache-2.0` |
| `yasna` | `0.6.0` | `MIT OR Apache-2.0` |
| `yoke` | `0.8.4` | `Unicode-3.0` |
| `yoke-derive` | `0.8.4` | `Unicode-3.0` |
| `zerocopy` | `0.8.66` | `BSD-2-Clause OR Apache-2.0 OR MIT` |
| `zerocopy-derive` | `0.8.66` | `BSD-2-Clause OR Apache-2.0 OR MIT` |
| `zerofrom` | `0.1.8` | `Unicode-3.0` |
| `zerofrom-derive` | `0.1.8` | `Unicode-3.0` |
| `zeroize` | `1.9.2` | `Apache-2.0 OR MIT` |
| `zerotrie` | `0.2.5` | `Unicode-3.0` |
| `zerovec` | `0.11.9` | `Unicode-3.0` |
| `zerovec-derive` | `0.11.7` | `Unicode-3.0` |
| `zmij` | `1.0.23` | `MIT` |
<!-- END KILN-NET CRATES -->

---

## MIT License

The MIT License below applies to each component above marked "MIT License", with the copyright
holder and year named in that component's entry:

```text
Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Unicode License V3

```text
UNICODE LICENSE V3

COPYRIGHT AND PERMISSION NOTICE

Copyright © 1991-2026 Unicode, Inc.

NOTICE TO USER: Carefully read the following legal agreement. BY
DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.

Permission is hereby granted, free of charge, to any person obtaining a
copy of data files and any associated documentation (the "Data Files") or
software and any associated documentation (the "Software") to deal in the
Data Files or Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, and/or sell
copies of the Data Files or Software, and to permit persons to whom the
Data Files or Software are furnished to do so, provided that either (a)
this copyright and permission notice appear with all copies of the Data
Files or Software, or (b) this copyright and permission notice appear in
associated Documentation.

THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
THIRD PARTY RIGHTS.

IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
FILES OR SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall
not be used in advertising or otherwise to promote the sale, use or other
dealings in these Data Files or Software without prior written
authorization of the copyright holder.
```

## BSD License (Zstandard)

```text
BSD License

For Zstandard software

Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved.

Redistribution and use in source and binary forms, with or without modification,
are permitted provided that the following conditions are met:

 * Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

 * Neither the name Facebook, nor Meta, nor the names of its contributors may
   be used to endorse or promote products derived from this software without
   specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO THE IMPLIED
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## Apache License 2.0

```text
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or
      Object form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies
      with the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS
```

## LLVM Exceptions to the Apache 2.0 License

```text
As an exception, if, as a result of your compiling your source code, portions
of this Software are embedded into an Object form of such source code, you
may redistribute such embedded portions in such Object form without complying
with the conditions of Sections 4(a), 4(b) and 4(d) of the License.

In addition, if you combine or link compiled forms of this Software with
software that is licensed under the GPLv2 ("Combined Software") and if a
court of competent jurisdiction determines that the patent provision (Section
3), the indemnity provision (Section 9) or other Section of the License
conflicts with the conditions of the GPLv2, you may retroactively and
prospectively choose to deem waived or otherwise exclude such Section(s) of
the License, but only in their entirety and only with respect to the Combined
Software.
```

## BSD 3-Clause License

```text
Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its contributors
   may be used to endorse or promote products derived from this software
   without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## BSD 2-Clause License

```text
Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## ISC License

```text
Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE,
DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER
TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE
OF THIS SOFTWARE.
```

## Zlib License

```text
This software is provided 'as-is', without any express or implied warranty. In
no event will the authors be held liable for any damages arising from the use of
this software.

Permission is granted to anyone to use this software for any purpose, including
commercial applications, and to alter it and redistribute it freely, subject to
the following restrictions:

1. The origin of this software must not be misrepresented; you must not claim
   that you wrote the original software. If you use this software in a product,
   an acknowledgment in the product documentation would be appreciated but is
   not required.

2. Altered source versions must be plainly marked as such, and must not be
   misrepresented as being the original software.

3. This notice may not be removed or altered from any source distribution.
```

## Community Data License Agreement — Permissive — Version 2.0

```text
Community Data License Agreement - Permissive - Version 2.0

This is the Community Data License Agreement - Permissive, Version
2.0 (the "agreement"). Data Provider(s) and Data Recipient(s) agree
as follows:

1. Provision of the Data

1.1. A Data Recipient may use, modify, and share the Data made
available by Data Provider(s) under this agreement if that Data
Recipient follows the terms of this agreement.

1.2. This agreement does not impose any restriction on a Data
Recipient's use, modification, or sharing of any portions of the
Data that are in the public domain or that may be used, modified,
or shared under any other legal exception or limitation.

2. Conditions for Sharing Data

2.1. A Data Recipient may share Data, with or without modifications, so
long as the Data Recipient makes available the text of this agreement
with the shared Data.

3. No Restrictions on Results

3.1. This agreement does not impose any restriction or obligations
with respect to the use, modification, or sharing of Results.

4. No Warranty; Limitation of Liability

4.1. All Data Recipients receive the Data subject to the following
terms:

THE DATA IS PROVIDED ON AN "AS IS" BASIS, WITHOUT REPRESENTATIONS,
WARRANTIES OR CONDITIONS OF ANY KIND, EITHER EXPRESS OR IMPLIED
INCLUDING, WITHOUT LIMITATION, ANY WARRANTIES OR CONDITIONS OF TITLE,
NON-INFRINGEMENT, MERCHANTABILITY OR FITNESS FOR A PARTICULAR PURPOSE.

NO DATA PROVIDER SHALL HAVE ANY LIABILITY FOR ANY DIRECT, INDIRECT,
INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING
WITHOUT LIMITATION LOST PROFITS), HOWEVER CAUSED AND ON ANY THEORY OF
LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THE DATA OR RESULTS,
EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGES.

5. Definitions

5.1. "Data" means the material received by a Data Recipient under
this agreement.

5.2. "Data Provider" means any person who is the source of Data
provided under this agreement and in reliance on a Data Recipient's
agreement to its terms.

5.3. "Data Recipient" means any person who receives Data directly
or indirectly from a Data Provider and agrees to the terms of this
agreement.

5.4. "Results" means any outcome obtained by computational analysis
of Data, including for example machine learning models and models'
insights.
```
