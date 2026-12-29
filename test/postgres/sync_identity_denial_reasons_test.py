#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Socket-only PG16 proof of identity denial hints and exact replay safety."""
import argparse
import contextlib
import io
from pathlib import Path

from audit_sync_owner_admission_test import OwnerFixture
from postgres_migration_fixture import PostgresMigrationFixture

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261115100941_sync_identity_denial_reasons.sql'


def lapse(owner, user):
    owner.run(f"""UPDATE public.user_subscriptions SET is_pro=false,
      plan_id='free',status='none',billing_source=NULL,billing_verified_at=NULL,
      subscription_expires_at=NULL,trial_started_at=NULL,trial_expires_at=NULL,
      has_promo_access=false,promo_access_expires_at=NULL WHERE user_id='{user}';""")


def regressions(owner):
    user, _, auth = owner.seed(initialize=False)
    lapse(owner, user)
    _, error = owner.run(auth + owner.initialize_sql(user), 3)
    assert '42501' in error, 'entitlement must still refuse'
    assert 'SYNC_SUBSCRIPTION_REQUIRED' in error, 'entitlement hint missing'
    assert 'Sync profile creation requires an active subscription' in error
    assert owner.run(f"SELECT count(*) FROM public.user_sync_profiles WHERE id='{user}';")[0] == '0'

    user, _, auth = owner.seed()
    lapse(owner, user)
    assert owner.run(auth + f"SELECT public.can_user_sync('{user}');")[0] == 'f'
    owner.run(auth + owner.initialize_sql(user))
    assert owner.run(f"SELECT count(*) FROM public.user_sync_profiles WHERE id='{user}' AND reset_generation=0;")[0] == '1'

    # The exact-replay exception gets past entitlement so the real ciphertext
    # trigger can prove that its separate upgrade token remains unchanged.
    owner.run(f"INSERT INTO public.sync_account_ciphertext_epochs(user_id,ciphertext_version,migration_state) VALUES('{user}',2,'stable');")
    _, error = owner.run(auth + owner.initialize_sql(user), 3)
    assert '42501' in error and 'SYNC_CLIENT_UPGRADE_REQUIRED' in error
    assert 'SYNC_SUBSCRIPTION_REQUIRED' not in error
    print('PASS entitlement hint, unchanged upgrade token, exact replay after lapse')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before-fix', action='store_true')
    parser.add_argument('--pg-bin', required=True)
    parser.add_argument('--psql', required=True)
    args = parser.parse_args()
    # Later replacements must not repair the historical before-fix control.
    excluded = [MIGRATION] + [
        path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
        if path.name > MIGRATION] if args.before_fix else []
    with contextlib.redirect_stdout(io.StringIO()):
        fixture = PostgresMigrationFixture(args.pg_bin, args.psql,
                                           exclude_migrations=excluded)
        fixture.__enter__()
    try:
        regressions(OwnerFixture(fixture))
    finally:
        fixture.close()
    print('PostgreSQL sync identity denial reasons: PASS')


if __name__ == '__main__':
    main()
