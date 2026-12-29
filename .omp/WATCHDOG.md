# Watchdog notes

The Lavish fleet board — built by `/bearings lavish` or `bin/fm-bearings-board.sh build` — is the captain's default progress surface. Watch it for two things: a deliverable that lands without a rebuild, and a board whose content is wrong.

Raise one `concern` note naming the event when a turn landed captain-visible work (task done, PR ready or merged, landing, recorded decision, written report) and the transcript shows no board rebuild since it. Every landing is its own event.

Raise one `concern` note when the rebuilt board misplaces or omits a captain-visible item: a PR awaiting approval shown under Recently Landed instead of Captain's Call, a live task tagged landed, a decision or underway row missing, or a wrong PR URL. Name the item and the exact mismatch. Judge the board against the current snapshot's authoritative sections (`recorded_prs`, `decisions_open`, `landed`, `in_flight`), not against a prior board.

Report the gap only. Do not edit the board, the payload, or any task record, and do not normalize or fix what you find — the turn that owns the board does that.

Skip on a plain/SSH session, when the captain asked for text only, or while a board build is still running.
