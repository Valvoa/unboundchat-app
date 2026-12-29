# Review lenses (vary the inspection between rounds)

Folded in from the Hermes `sdlc-review` skill by Jakub Wolniewicz
(@frizikk) + Hermes Agent (MIT), which is tied to Hermes' Kanban review lane
and is not bundled here. Only the lens technique is kept.

Vary how you look at the work on each review round instead of repeating the
same inspection. Decorrelated lenses catch different defect classes: a cold
read of the artifact surfaces design and correctness problems that the
implementer's narrative would have framed away, execution surfaces claims that
do not reproduce, and a strict contract audit surfaces quiet scope drift.
Repeating the round-1 lens on round 3 mostly re-finds what round 1 already
found.

The current round is the number of earlier "changes requested" verdicts on
this piece of work, plus one.

| Round | Lens | How to apply it |
|---|---|---|
| 1 | Artifact | Read the diff or deliverable cold, before the author's summary. Form an independent judgment, then compare it against the summary and investigate every mismatch. |
| 2 | Execution | Check out the work on the PC and actually run it via `terminal`: build, test, and exercise the reported behavior yourself. Verify each claim empirically instead of re-reading the artifact. |
| 3+ | Contract | Re-read the ORIGINAL request and acceptance criteria, then audit the deliverable strictly against them. Also verify that every item from every earlier "changes requested" round actually landed. |

The baseline checks in SKILL.md still apply on every round; the lens sets
which inspection you lead with and weight most heavily.

## Lens variation for parallel reviewers

When spawning several reviewers with `delegate_task`, give each a different
lens — one diff-only brief, one full-context brief, one checkout-and-run
brief — rather than identical briefs. Identical briefs produce correlated
verdicts and duplicate findings; varied briefs cover more defect classes for
the same review spend.

## Verdicts

Choose exactly one and back it with evidence:

| Verdict | When |
|---|---|
| Approve | Acceptance criteria and verification pass |
| Request changes | Correctable defects remain; list each with file/line and the check that fails |
| Escalate | A human decision or an external prerequisite is required |
