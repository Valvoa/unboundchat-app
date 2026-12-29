# Latest stock release only

**Rule:** a case named `*.latest.ts` in this folder runs only in the nightly's
latest-release job (`relay/test/run-stock-hermes.sh --latest-release`), never in
the PR gate.

- The name has no `.test` or `.spec`. So the PR gate (`connector/test/**/*.test.ts`)
  and a bare `bun test` never pick it up. Bun runs it only by explicit path.
- The nightly names each file in `stock_latest_only_cases`.
- The PR gate runs `latest-only.test.ts` here. It fails if this folder and that
  list differ, in either direction. It starts no case.
- The nightly's completion evidence prints each case by title
  (`Latest-only case ran: …`). A missing, skipped or zero-case file is red.

Why: the PR gate pins Hermes v0.22.5 on purpose. These cases check behaviour
that only the latest stock release has, so they would be red there.

## Cases

- `delegated-typed.latest.ts`, `delegated-timeout.latest.ts`,
  `delegated-oldest.latest.ts`: stock's default background delegation; a child's
  approval reaches the conversation as text and a typed `/approve` answers it.
- `delegated-card-gap.latest.ts`: known gap chatapp-yagur. The child's approval
  has no card. It fails loudly when cards come back.

Run one locally (worktree root, stock caches prepared):

```bash
cd connector && bash test/helpers/run-stock-tests.sh "$PWD/test/e2e/stock-approval-latest/delegated-typed.latest.ts"
```

`stock-approval-parallel.test.ts` stays in the PR gate under its gate title. It
runs with inline delegation (`stockApprovalSeed` in `../stock-approval.scenario.ts`).
