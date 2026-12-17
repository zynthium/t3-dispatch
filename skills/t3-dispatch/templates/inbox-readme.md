# T3 Dispatch Field Intelligence Inbox

Drop dated Markdown notes (`YYYY-MM-DD-<topic>.md`) here whenever you spot third-party channel discounts, sudden throttling, or reproducible community pitfalls (e.g. `gpt-6.2` edge cases).
- Prefix urgent notes with `[URGENT]` on line 1 so the lazy daily pulse inside `verify-diff.sh` surfaces them on your very next task.
- Standard notes are aggregated automatically every Monday by `collect-diff.sh --weekly`, cross-checked against `telemetry/outcomes.jsonl`, and moved into `processed/` after HITL confirmation.
