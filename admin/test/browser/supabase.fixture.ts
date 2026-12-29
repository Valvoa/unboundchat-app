// SPDX-License-Identifier: MIT
/** No credentials or remote authentication are involved in the fixture. */
export function createBrowserSupabase() { return { auth: { signOut: async () => ({ error: null }) } }; }
