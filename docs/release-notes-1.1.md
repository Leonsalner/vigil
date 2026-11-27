# Vigil 1.1

2026-11-27 · macOS 14 or later

## Usage limits

- Optional Antigravity usage through Google's `agy` CLI. It shows Gemini 5-hour
  and weekly limits. Settings › Accounts has visibility switches for reported
  groups. Claude & GPT is hidden by default. Fresh hidden readings still enter
  local usage history when history is enabled.
- Optional Devin weekly usage in the panel, menu bar and `vigil limits`. Vigil
  reads a local usage file that the Devin CLI already writes. A reading older
  than an hour is shown as last known.
- The menu bar uses shorter limit labels and capitalized account names in Text
  mode. Limit names are configurable and the tooltip is shorter.
- Usage history can keep up to 24 streams. At capacity, a new stream can
  replace one that has been idle for at least 30 days.

## Keep awake

- Edit up to eight timed menu entries in Settings › Keep Awake. Each entry
  can hold the Mac for a duration or until a clock time. Custom… takes either
  form.
- **Put the Mac to sleep when a timed hold ends** is off by default. Use
  `vigil hold 1h --sleep` or `vigil hold 1h --no-sleep` to override it for one
  hold. Sleep still depends on the current activity and idle checks.

## Command line

- `vigil refresh` accepts account and provider names, for example
  `vigil refresh codex antigravity --wait`. Use `agy` as an alias for
  `antigravity` in `limits` and `refresh`.
- `vigil limits` includes Antigravity buckets and Devin's weekly reading in
  text and JSON. Use `bucketID` to identify an Antigravity bucket. The
  `displayName` is for presentation. Cached `limits` reads work without
  running provider tools.

## Setup and settings

- The setup assistant now has animated artwork and page transitions.
- Settings › Accounts groups accounts by provider.

## Changed

- The default timed entries are **For 30 min** and **For 60 min**. Add
  **For 15 min** or **For 120 min** in Settings if you use them.
- Unknown names in `limits` and `refresh` exit with status 1. Unknown
  `limits` names previously exited with status 2.

## Known limits

- Antigravity and Devin are off by default. Install and sign in to `agy`
  separately to use Antigravity. Vigil uses the default `agy` login and
  cannot detect when it changes. Use **Clear Antigravity history…** in
  Accounts after switching logins.
- If `agy` exits unsuccessfully, Vigil can try once more about a minute
  after the failed attempt started, subject to its refresh checks.
- Vigil cannot make Devin write a fresh reading. Neither Antigravity nor
  Devin offers banked resets or provider incident status in Vigil.
