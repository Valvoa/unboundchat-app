// SPDX-License-Identifier: MIT
// Bun discovers .test.ts, while the requested standalone fixture keeps its
// stock-hermes.e2e.ts name. Import it once through this discovery entry point.
import "./stock-hermes.e2e";
