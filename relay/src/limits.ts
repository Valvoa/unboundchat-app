// SPDX-License-Identifier: MIT
export const MAX_JSON_BODY_BYTES = 64 * 1024;
export const MAX_ENROLLMENT_BODY_BYTES = 16 * 1024;
export const MAX_AUTH_RESPONSE_BYTES = 64 * 1024;
export const MAX_APP_RESPONSE_BYTES = 128 * 1024;
export const AUTH_TIMEOUT_MS = 2_000;

export const ENROLLMENT_TTL_SECONDS = 15 * 60;
export const MAX_ENROLLMENT_TTL_SECONDS = 15 * 60;
export const MAX_PENDING_ENROLLMENTS = 3;
export const MAX_GATEWAYS_PER_ACCOUNT = 5;
export const MAX_CHANNELS_PER_GATEWAY = 32;
export const MAX_DEVICES_PER_GATEWAY = 10;
export const MAX_DEVICE_RECORDS_PER_GATEWAY = 100;
export const MAX_INBOUND_QUEUE = 500;
export const MAX_APP_EVENTS = 2_000;
export const MAX_USER_SUBMISSIONS = 2_000;
export const MAX_MEDIA_ACTIONS = 2_000;
export const MAX_OUTBOUND_REQUESTS = 10_000;
export const MAX_UNDELIVERED_BYTES = 8 * 1024 * 1024;

export const MEDIA_PLAINTEXT_CHUNK_BYTES = 256 * 1024;
export const MIN_MEDIA_PLAINTEXT_BYTES = 1;
export const MAX_MEDIA_PLAINTEXT_BYTES = 25 * 1024 * 1024;
export const MAX_MEDIA_STREAMS_PER_ISOLATE = 2;
export const MAX_MEDIA_STREAMS_PER_GATEWAY = 2;
// Replays only verify bytes; stalled or trickling retries must yield admission.
export const MEDIA_REPLAY_READ_IDLE_MS = 30_000;
export const MEDIA_REPLAY_READ_TOTAL_MS = 5 * 60_000;
export const MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY = 4;
export const MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY = 8;
export const MAX_MEDIA_UNKNOWN_CONTROLS_PER_KEY = 2;
export const MAX_MEDIA_CONTROLS_PER_ISOLATE = 2;
export const MAX_MEDIA_CONTROLS_PER_GATEWAY = 2;
export const MAX_UNREFERENCED_MEDIA_OBJECTS = 4;
export const MAX_UNREFERENCED_MEDIA_BYTES = 50 * 1024 * 1024;
export const MAX_REFERENCED_MEDIA_OBJECTS = 256;
export const MAX_REFERENCED_MEDIA_BYTES = 256 * 1024 * 1024;
export const MEDIA_STOCK_ORPHAN_MS = 15 * 60 * 1_000;
export const MAX_MEDIA_FILENAME_SCALARS = 255;
export const MAX_MEDIA_FILENAME_BYTES = 1_024;
export const MAX_MEDIA_MIME_BYTES = 127;

export const ABSOLUTE_MAX_RETENTION_MS = 30 * 24 * 60 * 60 * 1_000;
export const CONTENT_RETENTION_MS = 28 * 24 * 60 * 60 * 1_000;
export const MAX_RETENTION_MS = CONTENT_RETENTION_MS;
export const DEVICE_RETENTION_MS = CONTENT_RETENTION_MS;
export const INACTIVE_DEVICE_MS = 7 * 24 * 60 * 60 * 1_000;
export const CLEANUP_BATCH_ROWS = 200;
export const MAX_CHANNEL_NAME_LENGTH = 120;
export const MAX_CLIENT_MESSAGE_ID_LENGTH = 200;
export const MAX_PUSH_TOKEN_BYTES = 4 * 1024;
export const MIN_PUSH_TOKEN_BYTES = 16;

export const ENROLLMENT_RATE_LIMIT = 5;
export const ENROLLMENT_RATE_WINDOW_MS = 60 * 60 * 1_000;
export const APP_WRITE_RATE_LIMIT = 120;
export const APP_READ_RATE_LIMIT = 600;
export const APP_RATE_WINDOW_MS = 60 * 1_000;

export const PRE_AUTH_RATE_LIMIT = 120;
export const PRE_AUTH_RATE_WINDOW_MS = 60 * 1_000;
export const GATEWAY_AUTH_RATE_LIMIT = 60;
export const GATEWAY_AUTH_RATE_WINDOW_MS = 60 * 1_000;
export const AUTHENTICATED_HERMES_FRAME_RATE_LIMIT = 600;
export const AUTHENTICATED_HERMES_FRAME_RATE_WINDOW_MS = 60 * 1_000;
/** Cosmetic Hermes frames (typing/working indicators) spend their own window
 * of the same length. A chatty indicator loop must not close the socket that
 * carries real replies, and real traffic must not silence the indicator. */
export const AUTHENTICATED_HERMES_COSMETIC_FRAME_RATE_LIMIT = 600;
/** Read-only operator inspection gets its own bucket. Sharing the deletion
 * saga's failure limiter would let routine operator polling spend the budget a
 * terminal purge needs to make progress. */
export const OPERATOR_READ_RATE_LIMIT = 120;
export const OPERATOR_READ_RATE_WINDOW_MS = 60 * 1_000;
/** Operational key retirement gets its own bucket for the same reason operator
 * reads do, in the other direction: it is a fleet-wide sweep, so the deletion
 * saga's failure budget of ten would refuse a retirement run after ten
 * gateways and, worse, spend the allowance a terminal purge needs to finish.
 * Sized for one pass over a deployment's gateways per minute. */
export const OPERATOR_RETIRE_RATE_LIMIT = 60;
export const OPERATOR_RETIRE_RATE_WINDOW_MS = 60 * 1_000;
export const SERVICE_DELETE_FAILURE_RATE_LIMIT = 10;
export const SERVICE_DELETE_FAILURE_RATE_WINDOW_MS = 60 * 1_000;
export const INTERNAL_PROOF_TTL_SECONDS = 30;

/** Wait for a quiet channel before waking a phone for an answer. */
export const FINAL_WAKE_DEBOUNCE_MS = 6_000;

// guest_admission_v1 creation limits; independent of traffic and Cloud plans.
export const GUEST_GLOBAL_DAILY = 1000;
export const GUEST_DEVICE_PENDING = 2;
export const GUEST_DEVICE_DAILY = 3;
export const GUEST_PROOF_MAX_BYTES = 4096;
export const GUEST_PROOF_LIFETIME_MS = 60000;
export const GUEST_REPLAY_RETENTION_MS = 120000;

/** Lost-response retries may recover credentials only until this first-claim deadline. */
export const ENROLLMENT_CLAIM_GRACE_MS = 120 * 1000;
