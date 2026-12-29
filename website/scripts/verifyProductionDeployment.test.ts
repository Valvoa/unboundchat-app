// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';

import { verifyProductionDeployment } from './verifyProductionDeployment';
import {
  AUTH_CALLBACK_SECURITY_HEADERS,
  WEBSITE_SECURITY_HEADERS,
} from '../worker/index';

function response(status: number, headers: HeadersInit = {}): Response {
  return new Response(null, { status, headers });
}

function securedResponse(status: number, headers: HeadersInit = {}): Response {
  return response(status, { ...WEBSITE_SECURITY_HEADERS, ...headers });
}

function securedBodyResponse(
  body: string,
  status: number,
  headers: HeadersInit = {}
): Response {
  return new Response(body, {
    status,
    headers: { ...WEBSITE_SECURITY_HEADERS, ...headers },
  });
}

describe('production deployment verification', () => {
  test('accepts only the public Worker routes with the reviewed headers', async () => {
    const requested: string[] = [];
    const fetchImpl = async (input: string | URL | Request) => {
      const url = String(input);
      requested.push(url);
      if (url.startsWith('https://www.')) {
        return securedResponse(308, {
          Location:
            'https://unboundchat.net/support/?deployment-check=1',
        });
      }
      if (url.startsWith('http://')) {
        return securedResponse(308, {
          Location:
            'https://unboundchat.net/support/?deployment-check=1',
        });
      }
      if (url.endsWith('/api/support')) {
        return securedResponse(405, { Allow: 'POST' });
      }
      if (url.endsWith('/api/account-deletion')) {
        return securedResponse(405, { Allow: 'POST' });
      }
      if (url.includes('/account-deletion/')) {
        return securedBodyResponse('Request account deletion', 200);
      }
      if (url.includes('/auth-callback/')) {
        return securedBodyResponse(
          'Continue in UnboundChat', 200, AUTH_CALLBACK_SECURITY_HEADERS
        );
      }
      return securedResponse(200);
    };

    await verifyProductionDeployment({
      fetch: fetchImpl,
      attempts: 1,
    });

    expect(requested).toEqual([
      'https://unboundchat.net/support/?deployment-check=1',
      'https://unboundchat.net/account-deletion/?deployment-check=1',
      'https://unboundchat.net/auth-callback/',
      'https://www.unboundchat.net/support/?deployment-check=1',
      'http://unboundchat.net/support/?deployment-check=1',
      'https://unboundchat.net/api/support',
      'https://unboundchat.net/api/account-deletion',
    ]);
  });

  for (const failure of ['missing', 'redirected', 'wrong-page', 'unsafe-headers']) {
    test(`refuses an unusable password recovery callback: ${failure}`, async () => {
      let callbackRequests = 0;
      const fetchImpl = async (input: string | URL | Request) => {
        const url = String(input);
        if (url.includes('/auth-callback/')) {
          callbackRequests++;
          if (failure === 'missing') return securedResponse(404);
          if (failure === 'redirected') {
            return securedResponse(308, { Location: 'http://localhost:3000/' });
          }
          if (failure === 'wrong-page') {
            return securedBodyResponse(
              'Home page', 200, AUTH_CALLBACK_SECURITY_HEADERS
            );
          }
          return securedBodyResponse('Continue in UnboundChat', 200);
        }
        if (url.startsWith('https://www.') || url.startsWith('http://')) {
          return securedResponse(308, {
            Location: 'https://unboundchat.net/support/?deployment-check=1',
          });
        }
        if (url.includes('/api/')) {
          return securedResponse(405, { Allow: 'POST' });
        }
        if (url.includes('/account-deletion/')) {
          return securedBodyResponse('Request account deletion', 200);
        }
        return securedResponse(200);
      };

      let message = '';
      try {
        await verifyProductionDeployment({ fetch: fetchImpl, attempts: 1 });
      } catch (error) {
        message = error instanceof Error ? error.message : String(error);
      }
      expect(message).toContain('password recovery callback');
      expect(callbackRequests).toBe(1);
    });
  }

  test('fails closed when the public route does not serve the Worker policy', async () => {
    let message = '';
    try {
      await verifyProductionDeployment({
        fetch: async () => response(200),
        attempts: 1,
      });
    } catch (error) {
      message = error instanceof Error ? error.message : String(error);
    }

    expect(message).toContain('does not match');
  });
});
