// SPDX-License-Identifier: MIT
// Independently captured SHA-256 baselines from HEAD b386c955f6. Existing
// CHANGELOG pins remain authoritative for files already covered there.
export const extensionPins: Record<string, string> = {
  'protocol/extensions/agent_profile_v1.md': '65b64bad118a051157f607f70fb573ce3148d7dc5a740a6cefa49d59bbdade54',
  'protocol/extensions/boot_pairing_v1_admission.md': 'f1c2ffaa53a44e59bf498ee053d21554204186c9da6c27a83ab42803efda4b1a',
  'protocol/extensions/device_profiles_v1.md': '22b11d612c9b6ab5b9b799385369e041635324a9dd0f589b6d409dd8f02bd426',
  'protocol/extensions/guest_admission_v1.md': '9aa78d0ddb2ae171514c866c422dd91aabd40ace86426d2ad467c98c845a86ac',
  'protocol/extensions/hermes_native_approval_v1.md': 'ffa4eaf7db04bbc07807029928cd60094503c5e2f4f2f1f6fd1fb5b6a6d464f6',
  'protocol/extensions/hermes_native_clarify_v1.md': 'd36f9b5c37b5b981383109517087a839f59b7bf4564d62867b057aa407fd4019',
  'protocol/extensions/hosted_witness_v1.md': '308f4c0fbbbfa10ee0772f59f85c483d9c79ecebc8a179885485527e369b5286',
  'protocol/extensions/mailbox_delete_v1.md': '7c5d94fc644a333a6a2089a983421bac484f1daca19a56c16fc2983bb56591d2',
  'protocol/extensions/mailbox_push_v1.md': 'd128d43543e2fe8c8aa9e05a12e3e71533ef20aa87a3c153fe732ab667afb8fb',
  'protocol/extensions/mailbox_wake_v1.md': 'c8bf95e1f2106c722ebd11bf8b6f018c1ab4edd05f5b88afcbc693083cb068f9',
};

// Future exclusions must name an exact path and explain why it is unfrozen.
// Proposal/review wording alone is not an exemption: existing pins also cover
// review drafts, so conservatively protect every current extension's bytes.
export const unfrozenExtensions: Record<string, string> = {};
