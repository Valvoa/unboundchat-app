// SPDX-License-Identifier: MIT
import packageInfo from "../package.json";

// Bun embeds JSON imports in compiled executables; no runtime package file.
export const VERSION = packageInfo.version;
