---
name: weekly-review-planning
description: "Use when running a weekly review or planning next week."
version: 0.1.0
author: Ben Barclay (benbarclay), Hermes Agent, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Weekly-Review, Planning, Tasks, Calendar, Productivity]
    related_skills: [google-workspace, email-inbox-triage]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/productivity/weekly-review-planning"
---

# Weekly Review and Planning

Run a bounded weekly reset across the user's chosen systems. This is a concrete recurring task, not a generic productivity methodology — it can run as a weekly `cronjob`.

## When to Use

- "Run my weekly review."
- "What did I commit to and what is slipping?"
- "Plan next week from my calendar, tasks, and notes."
- "Find stale projects and waiting items."
- A cron tick fires for a scheduled weekly review.

Don't use for: daily briefs (see the `google-workspace` daily-brief reference) or single-inbox triage (`email-inbox-triage`).

## Procedure

### 0. Schedule it (optional, once)

If the user wants it weekly, create the job after one foreground review has worked:

```
cronjob(action="create", name="Weekly review", schedule="every sunday 18:00",
        skills=["weekly-review-planning"],
        prompt="Run the weekly review for the systems and window recorded in /home/reviews/weekly-review.json. Make no changes; deliver the summary and proposed updates.")
```

Record the confirmed scope (step 1) in `/home/reviews/weekly-review.json` so each run is self-contained. Scheduled runs deliver to this chat with a notification; on phones the system may delay or skip a run while the app is closed, so tell the user that. A scheduled run cannot ask questions — it proposes, and the user approves changes in the chat.

### 1. Set systems and window

Confirm timezone, review period, planning horizon, authoritative task/project store, calendars, inboxes, and allowed writes. Default to recommendations/drafts, not mutations. Done when source-of-truth conflicts have a declared winner.

### 2. Review calendar evidence

Use the Calendar tools (see `google-workspace`). Inspect the completed week for meetings and commitments, then the next 1-2 weeks for deadlines, travel, preparation, and capacity. Capture follow-ups implied by past events and conflicts ahead. Done when both retrospective and horizon are covered.

### 3. Clear capture inboxes

Review the `tasks` list, notes the user keeps in `/home` or the attached project, starred or flagged email (`email-inbox-triage` owns thread-level triage), and other declared capture points. Convert each item to next action, project, waiting, scheduled, someday, reference, archive, or delete proposal. Do not mutate until scope is approved. Done when remaining unprocessed items are counted and stated.

### 4. Reconcile active projects

For each project identify desired outcome, next action, owner, deadline, blocker, last meaningful activity, and source link. Flag projects with no next action, missed dates, duplicate records, or contradictory status. Done when every active project is actionable or explicitly paused.

### 5. Review waiting and commitments

Find promises made by the user and items owed by others. Propose follow-ups with dates and channels. Do not infer that silence means completion. Done when each waiting item has an owner and next review/follow-up date.

### 6. Build a capacity-aware plan

Estimate fixed calendar load and select a small set of weekly outcomes plus near-term next actions. Rank by consequence, deadline, dependency, and effort; do not fill every free hour. Done when the plan fits actual capacity and names deferred work.

### 7. Apply approved updates

Update `tasks`, create calendar holds, archive processed items, and draft follow-ups only as approved. Calendar and email writes go through the app's confirmation draft. Read every changed record back. Done when verified writes match the review summary.

## Output Shape

1. Wins and completed commitments
2. Overdue or at risk
3. Waiting/follow-ups
4. Stalled or ambiguous projects
5. Next week's outcomes and calendar constraints
6. Proposed updates awaiting approval
7. Coverage gaps

## Pitfalls

- Planning from tasks without calendar capacity.
- Carrying every unfinished item forward as high priority.
- Marking projects active with no next action.
- Silently deleting or rescheduling personal commitments.
- Treating silence from others as completion.

## Verification

- [ ] Both the completed week and the planning horizon were covered, or gaps are stated.
- [ ] Every stalled/waiting flag traces to a specific record, event, or thread.
- [ ] No task, event, or note was mutated without approval; approved writes were read back.
- [ ] The plan names what was deferred, not just what was chosen.
