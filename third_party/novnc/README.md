# noVNC 1.7.0

Added on 2026-10-21. Owner: UnboundChat maintainer.
Unmodified core/, vendor/pako (required by static imports), LICENSE.txt and AUTHORS
from the preverified @novnc/novnc 1.7.0 npm tarball. A minimal source-identification manifest is retained for the vendor inventory;
no dependency resolution is needed. SHA256SUMS.json pins every copied source file.
Tarball SHA-512 (base64):
ucEJOx4T2avIRCleodk7YobZj5O2Ga2AeLfQ69A/yjG9HHba2+PDgwSkN3FttrmG+70ZGx21sElNFouK13RzyA==

noVNC is MPL-2.0; pako retains its own MIT/zlib notices. Copies of both licences
are under tool/oss_export/. This directory is distributed as corresponding
source alongside the generated local HTML asset.

Regenerate with `python3 tool/desktop_viewer/build.py`. It rewrites module imports
in the generated asset only, using an inline import map and data module URLs.
The output lives in the already-declared assets/agent_code/ Flutter bundle.
No pubspec or lockfile edit is needed. Dart keeps all stream crypto.

The Dart vendored-package runner handles Flutter packages only and runs pub get;
this JavaScript source is checked by the viewer asset contract test instead.
Upgrade only with explicit approval, source-hash review, protocol and viewer
checks, and on-device WebView qualification. Remove when the bundled viewer is
retired or replaced with another explicitly approved renderer.
