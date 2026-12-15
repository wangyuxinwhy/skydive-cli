# skydive-cli

[![CI](https://github.com/wangyuxinwhy/skydive-cli/actions/workflows/ci.yml/badge.svg)](https://github.com/wangyuxinwhy/skydive-cli/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)

> Unofficial macOS CLI adapter for invoking OpenAI Skydive Computer Use from the command line and AI coding agents.

Pass any natural-language task to Skydive, let it operate your Mac directly, track its native task lifecycle, and receive its natural-language reply on `stdout`.

```sh
skydive 'Open Calculator and compute 48 × 73.'
```

## Features

- **Zero external dependencies**: Single native macOS Swift binary linked only against system frameworks (`Cocoa`, `ApplicationServices`, `SQLite3`).
- **Safe submission**: Protects existing drafts, preserves clipboard contents across paste (checking `NSPasteboard.changeCount` before restoring), verifies exact input match before posting HID `Return`, cleans up exact inserted text on focus loss, and guards concurrent calls with a file lock.
- **Native lifecycle tracking**: Reads Skydive's local SQLite task store (`mode=ro`) on a background queue to detect active tasks, match the submitted task by exact request / correlation token, and observe completion without blocking UI events.
- **Dual execution modes**: Default mode collects Skydive's free-form natural-language reply via a minimal non-activating HUD panel; `--no-reply` runs without a reply panel and waits for native task completion (a live macOS desktop session is still required).
- **Agent- & human-friendly I/O**: Clean modern terminal output (colors, partial-fault-tolerant `status` diagnostics, Braille spinner on `stderr` in TTY, respecting `NO_COLOR` / `TERM=dumb`, cooperative `SIGINT`/`SIGTERM` cleanup), while keeping `stdout` strictly pure for scripting and agent consumption.

## Requirements

- macOS with **Skydive** installed and running.
- Xcode Command Line Tools (`swiftc`).
- Accessibility and keyboard event-posting permissions granted to the terminal / invoking process.

`skydive` never installs software, launches Skydive, or modifies system settings.

## Installation

### Homebrew (recommended)

```sh
brew install wangyuxinwhy/tap/skydive
```

Or tap first:

```sh
brew tap wangyuxinwhy/tap
brew install skydive
```

### From source

```sh
git clone https://github.com/wangyuxinwhy/skydive-cli.git
cd skydive-cli
make install
```

This builds `./skydive` and symlinks it to `~/.local/bin/skydive` (ensure `~/.local/bin` is on your `PATH`, or pass `BINDIR=/usr/local/bin`).

Verify the setup:

```sh
skydive status
```

Example output:

```text
Skydive
  ● App            running · pid 42180
  ● Tasks          idle · last #12
  ● Input          empty · background · unfocused
  ● Permissions    accessibility ✓  events ✓
```

## Usage

```text
skydive [options] [--] <task>
skydive [options] -                read task from stdin (UTF-8)
skydive status                     inspect Skydive UI, tasks, and permissions
skydive help [ask|status]          show help
skydive --version                  print version
```

### Options

| Flag | Description |
| --- | --- |
| `--timeout <sec>` | Wait limit after submission in seconds (default `120`, range `1–1800`; alias `--wait`) |
| `--no-reply` | Run without reply panel and wait for native task completion |
| `--verbose` | Print lifecycle details to `stderr` |
| `--allow-active` | Allow sending while another native task is active or voice mode is listening |
| `-V, --version` | Print version |
| `-h, --help` | Print help |

### Examples

```sh
skydive status
skydive 'Open Calculator and compute 48 × 73.'
skydive --no-reply 'Tile the two front windows side by side.'
printf '%s' "$task" | skydive --timeout 180 -
```

## Agent & Script Contract

- **`stdout`** prints only Skydive's natural-language reply (empty with `--no-reply`, no JSON wrapper, no ANSI codes).
- **`stderr`** carries interactive spinners (TTY only), `--verbose` lifecycle notes, and structured errors (`error[<code>]: <message>` + optional `hint:`). Respects `NO_COLOR`, `CLICOLOR_FORCE`, and `TERM=dumb`.
- Use `--` (note: `-- -` passes a literal `"-"`) or stdin (`-`, bounded to 65,536 bytes) when passing dynamic task text:

```sh
if reply=$(printf '%s' "$task" | skydive --timeout 180 -); then
  printf '%s\n' "$reply"
else
  rc=$?
  printf 'skydive failed (exit %s)\n' "$rc" >&2
  exit "$rc"
fi
```

### Exit Codes

| Code | Meaning |
| --- | --- |
| `0` | Completed (reply received, or native task finished with `--no-reply`) |
| `1` | Preflight blocked or submission failed (not running, draft present, active task, permissions) |
| `2` | Invalid arguments or task input |
| `3` | Submitted, but timed out, cancelled, unaccepted, or finished without reply |
| `130` | Interrupted by signal (`SIGINT` / `SIGTERM`) |

## Architecture

- `Errors.swift`: Typed domain errors (`SkydiveError`) unifying stable codes, exit codes, messages, and hints.
- `Models.swift`: Pure domain snapshots (`EditorState`, `VoiceState`, `NativeTaskState`), CLI parser, text normalizer, timing configs, and service protocols (`TaskSubmitter`, `TaskTracker`, `ReplyChannel`, `ProgressReporter`).
- `Launcher.swift`: macOS Accessibility layer (`MacLauncherUI`), `changeCount`-guarded `TemporaryPasteboard`, and `AXTaskSubmitter`.
- `TaskStore.swift`: Strict read-only SQLite reader (`SQLiteTaskStore`) for `~/Library/Application Support/com.openai.sky.dive/Tasks/*/primary.sqlite3`.
- `Reply.swift`: Multi-display non-activating HUD panel (`ReplyPanel` + `ReplyPanelChannel`) with `⌘↩` shortcut and IME-safe submission.
- `Coordinator.swift`: Explicit lifecycle coordination (`AskCoordinator`), strict `TaskMatcher`, background DB polling, and cooperative signal cancellation.
- `UI.swift`: Terminal styling, Braille spinner, partial-fault-tolerant `status` rendering, and help/error formatting.
- `main.swift`: Entry point, bounded `stdin` reader, file locking, and dependency wiring.

## Testing

Offline unit tests inject a deterministic `TestClock` and mock the launcher, task store, and reply channel without activating apps, touching the clipboard, or showing windows:

```sh
make test
```

## Caveats

- Skydive operates your real mouse, keyboard, and foreground windows while running—avoid competing for input during execution.
- Because this is an unofficial adapter built against Skydive's current Accessibility tree and local task database schema, upstream Skydive updates may require adjustments.
- Exit code `0` means a reply was received (or the native task ended in `--no-reply` mode); the reply itself may still report a blocker or partial result.

## License

[MIT](./LICENSE)
