// SPDX-License-Identifier: MIT
import { AUTH_CALLBACK_PATH } from '../lib/authCallback';
import {
  AUTH_CALLBACK_SECURITY_HEADERS,
  WEBSITE_SECURITY_HEADERS,
} from '../worker/index';

const PRODUCTION_ORIGIN = 'https://unboundchat.net';
const DEPLOYMENT_CHECK_PATH = '/support/?deployment-check=1';
const ACCOUNT_DELETION_CHECK_PATH =
  '/account-deletion/?deployment-check=1';

type FetchLike = (
  input: string | URL | Request,
  init?: RequestInit,
) => Promise<Response>;

export interface VerificationOptions {
  fetch?: FetchLike;
  attempts?: number;
  retryDelayMilliseconds?: number;
  sleep?: (milliseconds: number) => Promise<void>;
}

function requireStatus(
  response: Response,
  expected: number,
  label: string,
): void {
  if (response.status !== expected) {
    throw new Error(
      `${label}: expected HTTP ${expected}, received ${response.status}`,
    );
  }
}

function requireSecurityHeaders(
  response: Response,
  label: string,
  expectedHeaders: Readonly<Record<string, string>> = WEBSITE_SECURITY_HEADERS,
): void {
  for (const [name, expected] of Object.entries(expectedHeaders)) {
    const actual = response.headers.get(name);
    if (actual !== expected) {
      throw new Error(
        `${label}: ${name} does not match the reviewed production policy`,
      );
    }
  }
}

function requireRedirect(
  response: Response,
  expectedLocation: string,
  label: string,
): void {
  requireStatus(response, 308, label);
  const actualLocation = response.headers.get('location');
  if (actualLocation !== expectedLocation) {
    throw new Error(
      `${label}: expected redirect to ${expectedLocation}, received ${actualLocation ?? 'no Location header'}`,
    );
  }
  requireSecurityHeaders(response, label);
}

async function verifyOnce(fetchImpl: FetchLike): Promise<void> {
  const request = (url: string) =>
    fetchImpl(url, {
      method: 'GET',
      redirect: 'manual',
      headers: { 'User-Agent': 'UnboundChat deployment verification' },
    });

  const apex = await request(`${PRODUCTION_ORIGIN}${DEPLOYMENT_CHECK_PATH}`);
  requireStatus(apex, 200, 'HTTPS apex');
  requireSecurityHeaders(apex, 'HTTPS apex');

  const deletionPage = await request(
    `${PRODUCTION_ORIGIN}${ACCOUNT_DELETION_CHECK_PATH}`
  );
  requireStatus(deletionPage, 200, 'account deletion page');
  requireSecurityHeaders(deletionPage, 'account deletion page');
  const deletionHtml = await deletionPage.text();
  if (!deletionHtml.includes('Request account deletion')) {
    throw new Error(
      'account deletion page: recognizable deletion content was not found'
    );
  }

  // A healthy home/support page does not prove the recovery handoff is deployed.
  // Probe without a code so deployment checks never create or spend email links.
  const recoveryPage = await request(
    `${PRODUCTION_ORIGIN}${AUTH_CALLBACK_PATH}`
  );
  requireStatus(recoveryPage, 200, 'password recovery callback');
  requireSecurityHeaders(
    recoveryPage,
    'password recovery callback',
    AUTH_CALLBACK_SECURITY_HEADERS,
  );
  if (!(await recoveryPage.text()).includes('Continue in UnboundChat')) {
    throw new Error(
      'password recovery callback: recognizable handoff content was not found'
    );
  }

  const expectedCanonical = `${PRODUCTION_ORIGIN}${DEPLOYMENT_CHECK_PATH}`;
  requireRedirect(
    await request(`https://www.unboundchat.net${DEPLOYMENT_CHECK_PATH}`),
    expectedCanonical,
    'HTTPS www canonicalization',
  );
  requireRedirect(
    await request(`http://unboundchat.net${DEPLOYMENT_CHECK_PATH}`),
    expectedCanonical,
    'HTTP apex canonicalization',
  );

  const api = await request(`${PRODUCTION_ORIGIN}/api/support`);
  requireStatus(api, 405, 'support API routing');
  if (api.headers.get('allow') !== 'POST') {
    throw new Error('support API routing: expected Allow: POST');
  }
  requireSecurityHeaders(api, 'support API routing');

  const deletionApi = await request(
    `${PRODUCTION_ORIGIN}/api/account-deletion`
  );
  requireStatus(deletionApi, 405, 'account deletion API routing');
  if (deletionApi.headers.get('allow') !== 'POST') {
    throw new Error('account deletion API routing: expected Allow: POST');
  }
  requireSecurityHeaders(deletionApi, 'account deletion API routing');
}

export async function verifyProductionDeployment(
  options: VerificationOptions = {},
): Promise<void> {
  const fetchImpl = options.fetch ?? fetch;
  const attempts = options.attempts ?? 6;
  const retryDelayMilliseconds = options.retryDelayMilliseconds ?? 5_000;
  const sleep =
    options.sleep ??
    ((milliseconds: number) =>
      new Promise((resolve) => setTimeout(resolve, milliseconds)));

  let lastError: unknown;
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    try {
      await verifyOnce(fetchImpl);
      return;
    } catch (error) {
      lastError = error;
      if (attempt < attempts) await sleep(retryDelayMilliseconds);
    }
  }

  throw lastError;
}

if (import.meta.main) {
  try {
    await verifyProductionDeployment();
    console.log(
      'Production website, password recovery callback, account deletion resource, API routes, and security headers verified.'
    );
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    console.error(`Production website verification failed: ${message}`);
    process.exitCode = 1;
  }
}
