// SPDX-License-Identifier: MIT
import type { AdminApiError } from './api/client';

const DEFAULT_PROMO_REASON = 'promo';

export interface PromoGrantState {
  readonly open: boolean;
  readonly reason: string;
  readonly busy: boolean;
  readonly error: AdminApiError | null;
  readonly status: string | null;
}

export type PromoGrantAction =
  | { readonly type: 'open' }
  | { readonly type: 'reasonChanged'; readonly reason: string }
  | { readonly type: 'submit' }
  | { readonly type: 'failed'; readonly error: AdminApiError }
  | { readonly type: 'succeeded' }
  | { readonly type: 'cancel' }
  | { readonly type: 'reset' };

export const initialPromoGrantState: PromoGrantState = {
  open: false,
  reason: DEFAULT_PROMO_REASON,
  busy: false,
  error: null,
  status: null,
};

export function canSubmitPromoGrant(state: PromoGrantState): boolean {
  return state.open && !state.busy && state.reason.trim().length > 0;
}

export function promoGrantReducer(
  state: PromoGrantState,
  action: PromoGrantAction
): PromoGrantState {
  switch (action.type) {
    case 'open':
      if (state.busy) return state;
      return { ...initialPromoGrantState, open: true };
    case 'reasonChanged':
      if (state.busy) return state;
      return { ...state, reason: action.reason };
    case 'submit':
      if (!canSubmitPromoGrant(state)) return state;
      return { ...state, busy: true, error: null, status: null };
    case 'failed':
      if (!state.busy) return state;
      return { ...state, open: true, busy: false, error: action.error };
    case 'succeeded':
      if (!state.busy) return state;
      return {
        ...initialPromoGrantState,
        status: 'Promo access granted.',
      };
    case 'cancel':
      return state.busy ? state : initialPromoGrantState;
    case 'reset':
      return initialPromoGrantState;
  }
}
