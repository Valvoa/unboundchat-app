// SPDX-License-Identifier: MIT
import { stockApprovalScenario } from '../stock-approval.scenario';

// Latest stock release only: see ./README.md.

// Known gap chatapp-yagur: on stock's background delegation path a child's
// approval has no card, only the durable text prompt. This check fails loudly
// in either direction; retire it when the cards come back.
stockApprovalScenario('delegated-card-gap');
