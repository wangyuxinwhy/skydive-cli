# skydive-cli

> Unofficial macOS CLI adapter for invoking OpenAI Skydive Computer Use from the command line and AI coding agents.

Pass any natural-language task to Skydive, let it operate your Mac directly, track its native task lifecycle, and receive its natural-language reply on `stdout`.

```sh
skydive 'Open Calculator and compute 48 × 73.'
```

## Features

- **Zero external dependencies**: Single native macOS Swift binary linked only against system frameworks (`Cocoa`, `ApplicationServices`, `SQLite3`).
- **Safe submission**: Protects existing drafts, preserves clipboard contents across paste, verifies exact input match before posting HID `Return`, and guards concurrent calls with a file lock.
- **Native lifecycle tracking**: Reads Skydive's local SQLite task store (`mode=ro`) to detect active tasks, confirm acceptance, and observe completion without guessing.
- **Dual execution modes**: Default mode collects Skydive's free-form natural-language reply via a minimal non-activating HUD panel; `--no-reply` runs headlessly and waits for native task completion.
- **Agent- & human-friendly I/O**: Clean modern terminal output (colors, status view, Braille spinner on `stderr` in TTY, respecting `NO_COLOR`), while keeping `stdout` strictly pure for scripting and agent consumption.

## Requirements

- macOS with **Skydive** installed and running.
- Xcode Command Line Tools (`swiftc`).
- Accessibility and keyboard event-posting permissions granted to the terminal / invoking process.

`skydive` never installs software, launches Skydive, or modifies system settings.

## Installation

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
| `--timeout <sec>` | Wait limit in seconds (default `120`, range `1–1800`; alias `--wait`) |
| `--no-reply` | Pure execution mode: no reply panel, wait for native task completion |
| `--verbose` | Print lifecycle details to `stderr` |
| `--allow-active` | Allow sending while another task or voice session is active |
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
- **`stderr`** carries interactive spinners (TTY only), `--verbose` notes, and formatted errors. Respects `NO_COLOR` and `CLICOLOR_FORCE`.
- Use `--` or stdin (`-`) when passing arbitrary dynamic task text:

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

## How It Works

1. **Submission (`Launcher.swift`)**: Locates `Skydive Launcher` via macOS Accessibility, verifies the input is empty and focused, backs up all pasteboard items/types, pastes via HID `Cmd+V`, checks byte-exact equality, immediately restores the clipboard, and posts HID `Return`. If focus changes before `Return`, exact inserted text is cleaned up automatically.
2. **Lifecycle tracking (`TaskStore.swift`)**: Opens Skydive's local SQLite store (`~/Library/Application Support/com.openai.sky.dive/Tasks/*/primary.sqlite3`) strictly read-only (`mode=ro`) to check whether any task is active, match the newly created `typed` task, and detect when it reaches `state = done`. Gracefully degrades if the store is unavailable.
3. **Reply channel (`Reply.swift`)**: Because Skydive delivers answers via speech and stores history ciphertexts locally, default mode opens a small non-activating HUD panel (`Skydive Reply`) on Skydive's display and closes it as soon as Skydive clicks **Send**. If the native task finishes without a text reply after a short grace period, the CLI exits early with code `3`.

## Testing

Offline unit tests mock the Accessibility launcher, SQLite task store, and reply channel without activating apps, touching the clipboard, or showing windows:

```sh
make test
```

## Caveats

- Skydive operates your real mouse, keyboard, and foreground windows while running—avoid competing for input during execution.
- Because this is an unofficial adapter built against Skydive's current Accessibility tree and local task database schema, upstream Skydive updates may require adjustments.
- Exit code `0` means a reply was received (or the native task ended in `--no-reply` mode); the reply itself may still report a blocker or partial result.

## License

[MIT](./LICENSE)
