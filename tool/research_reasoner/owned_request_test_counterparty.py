# SPDX-License-Identifier: MIT
"""ZERO-INFERENCE test adapter. Actual process lifecycle; synthetic CLI/catalog."""
import argparse
import functools
import json
import time
from pathlib import Path
from unittest.mock import patch
import bridge_driver
from codex_reasoner import reason, ReasonerFailure
from owned_request_protocol import OwnedRequestProfile, OwnedRequest


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('directory',type=Path);p.add_argument('--cli',required=True)
    p.add_argument('--phases',default='main,compression');p.add_argument('--seconds',type=float,default=10)
    p.add_argument('--calls',type=int,default=24);p.add_argument('--tokens',type=int,default=400000)
    p.add_argument('--hold-first-ack',action='store_true',help='Fixture only: gate settled first ACK projection for at most 10 seconds')
    a=p.parse_args()
    native_publish_ack=OwnedRequest.publish_ack
    def fixture_publish_ack(owner,ack):
        if a.hold_first_ack and owner.sequence==1 and not owner.ack_path.exists():
            marker=a.directory/'fixture-first-ack-held.json'
            marker.write_text(json.dumps(ack));marker.chmod(0o600)
            deadline=time.monotonic()+10
            while not (a.directory/'fixture-release-first-ack').exists():
                if time.monotonic()>=deadline:raise ReasonerFailure('fixture_ack_gate_deadline')
                time.sleep(.01)
        return native_publish_ack(owner,ack)
    try:
        with patch.object(OwnedRequest,'publish_ack',fixture_publish_ack), patch('bridge_driver.reason',functools.partial(reason,executable=a.cli)), patch(
            'codex_reasoner.isolated_model_catalog',side_effect=lambda work,env:(work/'synthetic-catalog.json',{'synthetic_zero_inference':True})):
            result=bridge_driver.serve(a.directory,seconds=a.seconds,calls=a.calls,tokens=a.tokens,
                per_call_seconds=5,request_bytes=1048576,response_bytes=80000,
                owned_profile=OwnedRequestProfile(phases=a.phases.split(',')))
    except ReasonerFailure as error:result={'status':'failed','failure':str(error)}
    print(json.dumps(result));return int(result['status']=='failed')


if __name__=='__main__':raise SystemExit(main())
