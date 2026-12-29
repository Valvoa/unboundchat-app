// SPDX-License-Identifier: MIT
import { retentionInvariantWalk } from "./retention-invariant-walk";

// Preserve default seeds, budgets and all assertions within this fixture group.
retentionInvariantWalk(undefined, true, undefined, "premigration");
