<!--
Thank you for the pull request. An automated staged review reads this
description, and maintainers decide from it, so clear facts here save rounds.
Every pull request is read: @-mention a maintainer only for a disagreement,
a decision, or cross-PR coordination—not to ask for a review or a merge.
Remove HTML comments once filled in.
-->

## What and why

<!-- The concrete problem or need, and what this PR changes. Link the issue if there is one. -->

## Testing

<!--
What you ran and what you observed. For guest/restore/hypervisor/kernel/UI
changes, name the host Mac (Apple Silicon model, macOS version), guest device
and iOS/cloudOS versions, what you did, and what happened (before/after wall
and CPU time for performance work). State plainly what you could not test.
-->

## AI assistance

<!-- Harness and model, e.g. "Claude Code, Claude Opus ..."; "unknown" if your session does not tell you; "None" if no AI was used. -->

## Self Agent Review Report

<!--
Required for every pull request (enforced by the PR hygiene check).
Complete a staged self-review following .github/prompts/auto-code-review.md
before opening or updating the PR.
-->

### Stage 1: Requirement

<!-- Why this change is needed (fix vs addition), whether existing code already covers it, and why the scope is minimal. -->

### Stage 2: Implementation approach

<!-- Why this mechanism addresses the root cause, key invariants/contracts checked (no Python/Homebrew runtime deps, no private entitlements, kernel/patch-set rules, Launchpad/bundle compatibility), and what host/guest/UI evidence is attached or still pending. -->

### Stage 3: Code & Verification

<!-- Result of reviewing the full merge-base diff: edge cases, concurrency/memory/cleanup checks, tests run, and known limitations or remaining risks. -->

## Screenshots

<!--
Required when the PR changes visible UI (VPhoneLaunchpad or VM windows):
screenshot (or recording for motion) of each new or changed screen, before and
after when altering existing UI. Delete this section if there are no UI changes.
-->
