// SPDX-License-Identifier: MIT
/** Match stock runtime metadata's atomic publication. The readiness helper
 * reads concurrently with these child processes, including during truncation.
 */
export const runtimeStateWriter = String.raw`
def write_runtime_state(path, state):
    temporary = path.with_name(path.name + '.' + str(os.getpid()) + '.tmp')
    temporary.write_text(json.dumps(state))
    os.replace(temporary, path)
`;
