# SPDX-License-Identifier: MIT
"""Contained composition settlement; preserve primary failure and unknown owners."""


def settle_tool_graph(worker, broker, publication, *, deadline, primary_failure=None, allow_publication_retirement=True):
    cleanup_error = None
    try:
        if broker is not None:
            broker.close(deadline=deadline, retire_publication=allow_publication_retirement)
        elif worker is not None:
            worker.close(deadline=deadline)
            if publication is not None and not publication.retired:
                if allow_publication_retirement:
                    publication.retire()
                else:
                    publication.close_handles()
        elif publication is not None and not publication.retired:
            # Constructor did not return an owner. Do not infer child retirement
            # from a None reference. Keep files, close local FDs, fail visibly.
            publication.close_handles()
            raise RuntimeError('startup_owner_reference_unavailable_publication_retained')
    except BaseException as error:
        errors = [error]
        if publication is not None and not publication.closed:
            try:
                publication.close_handles()
            except BaseException as handle_error:
                errors.append(handle_error)
        cleanup_error = errors[0] if len(errors) == 1 else BaseExceptionGroup('tool_and_handle_cleanup_failures', errors)
    if cleanup_error is not None:
        if primary_failure is not None:
            raise BaseExceptionGroup('primary_failure_and_owned_cleanup_failure',
                                     [primary_failure, cleanup_error]) from primary_failure
        raise cleanup_error
