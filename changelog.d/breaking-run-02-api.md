category: breaking

- Extend the shared `cancel!` function for queue jobs. Use Run 0.2's process and CLI helpers.
- Pass `ship_id` through setup, verification and detached execution. Resubmit jobs pinned with the removed `run_id` keyword after shipping again. Existing rows can still be inspected and cancelled.
