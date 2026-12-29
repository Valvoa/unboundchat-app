// SPDX-License-Identifier: MIT
/** Public binding data only. Auth is supplied at runtime and saved privately. */
export interface OpenClawBindingConfig {
  readonly id: string;
  readonly kind: "openclaw";
  readonly profile: string;
  readonly createdAt: string;
  readonly gatewayUrl: string;
}
