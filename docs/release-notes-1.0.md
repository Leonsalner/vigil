# Vigil 1.0

2026-11-03 · macOS 14 or later

## Agents and keep awake

- T3 Code thread and agent list, including persisted background work.
- Automatic keep awake, manual and timed holds, and an Until lid opens option.
- Closed-lid protection with one-time administrator-approved setup, battery cutoff
  controls and a warning if restoring sleep fails.
- Optional sleep after work finishes, with a cancellable countdown.

## Usage limits

- Up to two Codex accounts and two Claude accounts, with configurable names and
  menu bar readouts.
- Reset times, average and recent pace projections, and a learned outlook when
  enough usable history shows it beating the simple forecasts. Local usage history can be disabled or deleted.
- Banked Codex reset counts and expiry details, with confirmation before use.
- Provider incident status alongside usage and refresh errors.

## Command line

- `vigil limits` shows usage and pace; account/provider filters, `--full` and JSON
  output are available. Cached readings work when the app is stopped.
- `vigil refresh` requests fresh readings; `status` reports agents and keep-awake state.
- `vigil hold` starts, changes or cancels a hold; `sleep` requests or cancels sleep
  when the corresponding setting is enabled.
- `vigil reset` requests a banked Codex reset with an in-app prompt. `--force`
  requires the separate opt-in in Settings › Accounts.

## Setup and notifications

- Setup assistant for accounts, the CLI, closed-lid protection and notifications.
- Add to PATH from Settings, optional open at login, and reopening after a crash.
- Configurable notifications for agents needing you, high usage, limit resets,
  provider incidents, ending holds and expiring banked resets.
- Panel, forecast popup, keyboard focus and account settings refinements.

## Known limits

- Force Quit counts as a crash and reopens Vigil when crash recovery is enabled
  and armed (30 seconds after launch). Use Quit Vigil for an intentional exit.
- Notification action buttons are available only in the packaged `Vigil.app`.
- The full test suite includes wall-clock-timing tests that can fail under heavy
  machine load.
