# Agent workflow

How to work on task-aggregator as an agent. Every step below was run in this repo; the failure modes are ones we hit. Read [AGENTS.md](../AGENTS.md) first for the beads rules.

## 1. Start

```sh
bd ready                       # pick work (P1 bugs first)
bd show <id>                   # read the full description: it carries the context
bd update <id> --claim         # claim before you start
```

If the description is not enough, ask the user rather than guessing at a live-service detail.

## 2. Environment

```sh
nix develop                    # zig 0.17.0 (zig2nix), zls, jq, gh, bd, nixpkgs-fmt
```

- `pi` is expected on PATH; the dev shell does not provide it.
- The repo pins **zig 0.17.0** (`build.zig.zon` `minimum_zig_version`). CLAUDE.md still says 0.16.0; the code is what is built.
- The dev shell's `bd` may differ from the system `bd`. The repo's `.beads` database was written by 1.3.2. Confirm `bd ready` works in the shell before relying on it.

## 3. Zig changes

```sh
zig build                              # all adapters
zig build test                         # lib/twsync unit tests
zig build test-tw-ninja                # one adapter's tests (each adapter has test-<name>)
```

Adapter tests are **not** in `zig build test`. Run each `test-<name>` you touched, or run the full set as `twsync-unit-tests` does (see below).

Unit tests that spawn `task` need `task` on PATH. The `in_task_raw` test does that.

## 4. Nix changes

```sh
nix flake check --builders ""  # full check; run in background (takes minutes)
om ci run --systems x86_64-linux   # what CI runs: build, lockfile, flake-check, custom steps
nixpkgs-fmt --check flake.nix nix/home-manager.nix
```

Gotchas:

- **New files must be visible to git.** Flakes only see tracked files. Run `git add -N <file>` (intent-to-add) for a new file. That does not stage content and does not commit.
- **Use `--builders ""`** if a remote builder is listed but unreachable. Otherwise the build hangs on SSH.
- **`nix eval` of attribute names does not force values.** A broken check can still list fine. Build the check, or run `nix flake check`.
- **Editor diagnostics can be stale.** Trust a Nix eval or build over the squiggle.
- `nix flake check` only builds the host system. `aarch64-darwin` and `x86_64-darwin` are omitted unless run on those hosts.

## 5. Taskwarrior behaviour (verified)

These facts shape the adapters. Re-verify them in a sandbox before changing code that depends on them.

- Use a sandbox: `TASKDATA=<dir> TASKRC=<dir>/taskrc`, with the UDAs from `taskrc-snippet.conf`.
- `task import` **replaces the whole annotation set** of an existing UUID. Send the full set every time. An empty `"annotations":[]` clears it.
- An annotation's `entry` is kept as given. Use a stable key (the block start) so an edited block updates in place.
- Numeric UDAs export as `3600.000000`. Compare with `| floor` in scripts.
- UDAs have only the types `string`, `numeric`, `date`, `duration`, `uuid`. There is no list type.
- Timewarrior rejects overlapping intervals and has no upsert key. See beads `task-ag-x7y`.

## 6. Live services

Do **not** call GitHub, Microsoft Graph, or Invoice Ninja from a check or from an agent run without the user's go-ahead and a token they provide. Never print, log, or commit a token. Tokens are read from files (see the home-manager module). Live verification steps belong to the user; list them in the handoff.

## 7. Long commands

The shell times out at 120 seconds. Anything longer (flake check, first builds, `om ci run`) goes in the background:

```sh
LOG=<scratchpad>/x.log
nix flake check --builders "" -L > $LOG 2>&1; echo "EXIT $?" >> $LOG
```

Read the **log's exit line**, not the notification's status. A wrapper's trailing `echo` makes the notification report exit 0 even when the build failed.

## 8. Before you hand off

1. Re-run what you changed (section 3 or 4). Quote the actual result.
2. `bd close <id>` only for work that is verified. Otherwise leave it open with a note of what remains.
3. `git status`. List changed files. Do **not** commit or push unless the user asks.
4. Handoff message: changed files, what was verified and how, what was not verified (live services, other platforms), open beads ids, and the next command to run.

## Known open items

- `.github/workflows/ci.yml` still runs the old steps. It should call `om ci run` with an explicit `--systems`.
- CLAUDE.md is stale on the zig version (0.16.0 vs 0.17.0) and on the remctl design (see `task-ag-qhs`).
- The consumer flake (`~/code/nix/nix-flake-final`) does not yet import `homeModules.default`.
