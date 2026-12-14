# task-aggregator

Zig 0.16.0 CLI adapters that pull tasks from external sources into [Taskwarrior](https://taskwarrior.org/) via `task import`. Each adapter writes newline-delimited JSON to stdout; you pipe it to `task import`.

Imports are **idempotent** — each adapter queries for an existing task by `source_id` before emitting, so running the same adapter twice updates existing tasks rather than creating duplicates.

Imports **keep your edits**. `task import` replaces the whole task, so an adapter lays its fields over the existing task's exported JSON. It sets description, project, due, priority, `source*` fields and its own annotations; tags are merged. Your tags, scheduled date, dependencies, start time and notes survive. A task you completed or deleted in Taskwarrior is never re-emitted, so an import cannot reopen it.

**Run imports on one host.** Dedup looks only at the local database. With taskchampion sync, two hosts importing between syncs each create a copy of the same item.

## Adapters

| Binary | Source | Auth |
|---|---|---|
| `tw-gh` | GitHub Issues | `GH_TOKEN` env var |
| `tw-mstodo` | Microsoft To Do | OAuth2 device flow |
| `tw-outlook-cal` | Outlook Calendar | Shared token with tw-mstodo |
| `tw-reminders` | Apple Reminders | macOS only (`remctl` / osascript) |
| `tw-ninja` | Invoice Ninja | `NINJA_TOKEN` env var |

---

## Quick start

### 1. Register UDAs

```sh
cat taskrc-snippet.conf >> ~/.taskrc
```

### 2. Enter the dev shell (provides Zig 0.16.0, task, jq, gh)

```sh
nix develop
```

### 3. Build all adapters

```sh
zig build
# binaries land in ./zig-out/bin/
```

### 4. Safe test run (sandbox — does not touch ~/.task)

Before importing into your real Taskwarrior database, test in an isolated sandbox:

```sh
# Create a sandbox with only the UDAs configured
mkdir -p /tmp/tw-test
cat > /tmp/tw-test/taskrc << 'EOF'
data.location=/tmp/tw-test
confirmation=no
verbose=nothing
uda.source.type=string
uda.source.label=Source
uda.source_id.type=string
uda.source_id.label=Source ID
uda.source_url.type=string
uda.source_url.label=Source URL
uda.gh_repo.type=string
uda.gh_repo.label=GitHub Repo
EOF

# Run an adapter and import into the sandbox
GH_TOKEN=ghp_xxx TASKDATA=/tmp/tw-test TASKRC=/tmp/tw-test/taskrc \
  ./zig-out/bin/tw-gh --repo owner/repo --state open | \
  TASKDATA=/tmp/tw-test TASKRC=/tmp/tw-test/taskrc task import

# Inspect results
TASKDATA=/tmp/tw-test TASKRC=/tmp/tw-test/taskrc task list
```

### 5. Import into your real instance

Once satisfied:

```sh
GH_TOKEN=ghp_xxx tw-gh --org myorg | task import
NINJA_TOKEN=xxx   tw-ninja           | task import
```

---

## Installation (Nix)

```sh
nix build .#default          # build all five adapters
nix build .#tw-gh            # build one adapter
nix flake check --no-build   # validate flake structure
```

Add to your NixOS/home-manager config:

```nix
environment.systemPackages = [
  inputs.task-aggregator.packages.${system}.default
];
```

---

## Adapter reference

### tw-gh — GitHub Issues

```
tw-gh [flags]
  --org <name>          Fetch all repos in org (repeatable)
  --repo <owner/name>   Fetch a specific repo (repeatable)
  --label <label>       Filter by label, OR logic (repeatable)
  --assignee <login>    Filter by assignee
  --since <ISO-date>    Only issues updated after this date
  --state open|closed|all   (default: open)
  --project <prefix>    Taskwarrior project prefix (default: org name)
  --help / --version
```

**Env vars:**
- `GH_TOKEN` (required) — PAT with `repo` + `read:org` scopes
- `GH_API_URL` (optional) — GitHub Enterprise Server base URL

**Taskwarrior mapping:**

| GitHub field | Taskwarrior field |
|---|---|
| title | `description` |
| `owner/repo#N` | `source_id` |
| `html_url` | `source_url` |
| labels | `tags` (spaces replaced with `_`) |
| milestone `due_on` | `due` (noon UTC) |
| org or `--project` | `project` |
| body (first 200 chars) | annotation |

```sh
GH_TOKEN=ghp_xxx tw-gh --org myorg --state open | task import
GH_TOKEN=ghp_xxx tw-gh --repo owner/repo --label bug | task import
```

---

### tw-mstodo — Microsoft To Do

**First-time auth (device flow):**

```sh
MSTODO_CLIENT_ID=<azure-app-id> tw-mstodo --auth
# Prints a code and URL — open the URL and enter the code
# Token saved to ~/.config/tw-mstodo/token.json (mode 0600)
# Token is refreshed automatically on subsequent runs
```

```
tw-mstodo [flags]
  --all-lists                    Fetch from all lists (default)
  --list <displayName>           Fetch specific list (repeatable)
  --auth                         Run device flow and save token
  --writeback-complete <id>      Mark task complete in MS To Do
  --help / --version
```

**Env vars:**
- `MSTODO_CLIENT_ID` (required) — Azure app registration client ID
- `MSTODO_TENANT_ID` (optional, default: `consumers`)
- `MSTODO_TOKEN_FILE` (optional, default: `~/.config/tw-mstodo/token.json`)

**Taskwarrior mapping:**

| MS To Do field | Taskwarrior field |
|---|---|
| title | `description` |
| task `id` | `source_id` |
| `webLink` | `source_url` |
| `dueDateTime` | `due` |
| importance (high/normal/low) | `priority` (H/M/L) |
| list `displayName` | `project` |

```sh
MSTODO_CLIENT_ID=xxx tw-mstodo --all-lists | task import
```

---

### tw-outlook-cal — Outlook Calendar

Reuses the `tw-mstodo` token and refreshes it the same way. Run `tw-mstodo --auth` first. Set `MSTODO_CLIENT_ID` too, because refresh needs it. Events get `source=outlook`, and times come from Graph in UTC.

```
tw-outlook-cal [flags]
  --days <n>          Lookahead window in days (default: 14)
  --calendar <name>   Specific calendar (default: primary)
  --help / --version
```

Events get `+calendar` tag; all-day events also get `+allday`. `wait` is set to one hour before event start as a reminder to prepare.

```sh
tw-outlook-cal --days 7 | task import
```

---

### tw-reminders — Apple Reminders

**macOS only.** On Linux/other platforms the binary exits 0 with a message on stderr — it compiles everywhere but does nothing off-Darwin.

Requires [`remctl`](https://github.com/jcs/remctl) on PATH, with `osascript` as a fallback if remctl is unavailable or fails.

```
tw-reminders [flags]
  --lists <name,...>   Comma-separated list names (default: all)
  --complete <id>      Mark reminder complete (used by writeback hook)
  --help / --version
```

```sh
tw-reminders --lists "Personal,Work" | task import
```

---

### tw-ninja — Invoice Ninja

```
tw-ninja [flags]
  --project-filter <name>   Only tasks in this project
  --client-filter <name>    Only tasks for this client
  --complete <id>           Set status to NINJA_DONE_STATUS_ID (required)
  --help / --version
```

**Env vars:**

- `NINJA_TOKEN` (required) — Settings → API Tokens in Invoice Ninja
- `NINJA_URL` (optional, default: `https://invoicing.co`) — self-hosted base URL

```sh
NINJA_TOKEN=xxx tw-ninja | task import
# Writeback (hook) also needs: NINJA_DONE_STATUS_ID=<encoded id of your Done status>
NINJA_TOKEN=xxx NINJA_URL=https://ninja.example.com tw-ninja | task import
```

**Time logs for billing:** each task carries `ninja_secs`, the sum of its closed
`time_log` entries (running entries are skipped), and `client` with the client
name. Billable seconds per client can be totalled from the task database:

```sh
task client:"Acme" export | jq '[.[].ninja_secs // 0] | add / 3600'
```

Each closed block also becomes an annotation, keyed by its start time, so the
per-block breakdown shows in `task info`:

```
ninja: 2023-11-14 22:13 to 2023-11-14 23:13 (1.00h) review
```

Sync owns every annotation whose text starts with `ninja: `. Those are rewritten
on each run, and blocks removed in Invoice Ninja disappear. Your own annotations
are kept. Running blocks are skipped until they close.

Whether every time-log entry is billable is not yet verified against the live
API. The current code counts all closed entries.

---

## Taskwarrior UDAs

All adapters set these custom fields. Register them once with:

```sh
cat taskrc-snippet.conf >> ~/.taskrc
```

| UDA | Values | Set by |
| --- | --- | --- |
| `source` | `github`, `mstodo`, `outlook`, `reminders`, `ninja` | all adapters |
| `source_id` | e.g. `owner/repo#42`, task UUID | all adapters |
| `source_url` | URL to original item | tw-gh, tw-mstodo, tw-outlook-cal |
| `gh_repo` | `owner/repo` | tw-gh only |
| `ninja_secs` | billable seconds logged (closed, billable `time_log` entries) | tw-ninja only |
| `client` | Invoice Ninja client name | tw-ninja only |
| `wb` | `done` once the completion was written back | tw-writeback, hook |

> `tw-outlook-cal` uses `source=outlook`. Its events are read-only, so the hook has no writeback for them.

---

## Writeback

### tw-writeback (recommended)

Run on the importing host after `task sync` (the home-manager `sync` service does this). It finds completed tasks from a source with writeback and no `wb` value, completes them at the source, and sets `wb:done`. A completion made on any host reaches it through sync, so credentials live on one machine. Failures are retried on the next run.

```sh
scripts/tw-writeback
```

### Hook

When you mark a task `done` in Taskwarrior, the hook propagates the completion back to the source system. It needs the adapters and their credentials on every host where you complete tasks. It never blocks `task done`: a failed writeback is logged and left for `tw-writeback`; a successful one sets `wb:done`.

```sh
chmod +x hooks/on-modify-writeback
ln -s "$(pwd)/hooks/on-modify-writeback" ~/.task/hooks/on-modify-writeback
```

| Source | Writeback behaviour |
|---|---|
| `github` | **No writeback** — close issues manually |
| `mstodo` | Marks task complete via MS Graph |
| `ninja` | Sets the status to `NINJA_DONE_STATUS_ID` via Invoice Ninja API |
| `reminders` | Calls `remctl complete <id>` |

---

## Automation

### NixOS (systemd timer, every 30 min)

```nix
systemd.user.services.tw-sync = {
  description = "Sync external tasks to Taskwarrior";
  path = [ pkgs.taskwarrior3 pkgs.jq ];
  script = ''
    tw-gh --org myorg | task import
    tw-mstodo --all-lists | task import
    tw-outlook-cal --days 14 | task import
    tw-ninja | task import
  '';
  serviceConfig.Type = "oneshot";
};
systemd.user.timers.tw-sync = {
  wantedBy = [ "timers.target" ];
  timerConfig.OnCalendar = "*:0/30";
};
```

### macOS (launchd, every 15 min — Reminders + full sync)

```sh
cp launchd/com.sc2.tw-reminders.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/com.sc2.tw-reminders.plist
```

The plist runs `tw-reminders | task import` every 900 seconds. Edit it to add other adapters or adjust the interval.

---

## Development

```sh
nix develop                              # enter shell with Zig 0.16.0, task, jq, gh
zig build                               # build all adapters
zig build -Dtool=tw-gh                  # build one adapter
zig build test                          # run twsync unit tests (15 tests)
zig build run-tw-gh -- --help           # run with args

# Inspect raw JSON output before importing
GH_TOKEN=xxx zig build run-tw-gh -- --repo owner/repo | jq .
```

---

## Home-manager module

`homeModules.default` installs the adapters and wraps each one so its token is read from a file when it runs. No token goes into the environment or the Nix store.

```nix
# consumer flake
imports = [ inputs.task-aggregator.homeModules.default ];

programs.task-aggregator = {
  enable = true;
  github.tokenFile = config.sops.secrets."github/token".path;
  ninja.tokenFile = config.sops.secrets."ninja/token".path;
  mstodo.clientId = "<azure app registration id>";
  ninja.doneStatusId = "<encoded id of your Done status>"; # writeback
  # Scheduled import on THIS host only (Linux): task sync, tw-writeback,
  # each command | task import, task sync.
  sync = {
    enable = true;
    commands = [ "tw-gh --org myorg" "tw-ninja" ];
    after = [ "sops-nix.service" ]; # unit that writes the token files
  };
  # Optional: taskchampion sync server as a user service (Linux).
  taskchampion = {
    enable = true;
    listen = "127.0.0.1:10222";
    allowClientIds = [ "<client id>" ];
  };
};
```

`tokenFile` options are plain strings, not Nix path literals, so the file is never copied into the store. `--help` and `--version` run without reading any token. `ninja.urlFile` reads `NINJA_URL` from a file when the endpoint is itself a secret. The module also installs `tw-writeback`.

### Secrets with sops-nix

The module does not depend on sops. Declare the secret in the consumer and pass its path:

```nix
sops.secrets = {
  "github/token" = { };
  "ninja/token" = { };
};
```

Any file works (agenix, or a file you manage yourself). The sync server's client file for Taskwarrior itself is separate: keep it in sops as well, as in the consumer's `taskwarrior.nix`.

## Checks

`nix flake check` runs:

| Check | What it covers |
|---|---|
| `tw-gh`, `tw-mstodo`, `tw-outlook-cal`, `tw-ninja` | each adapter builds in Debug |
| `twsync-unit-tests` | `zig build test` and every `test-<adapter>` step |
| `e2e-taskwarrior-import` | the Taskwarrior behaviour the adapters rely on: numeric `ninja_secs`, `source_id` lookup (including completed tasks), annotation replacement, import replacing the whole task, a pending import reopening a completed task, no duplicates on re-sync, and empty array clearing annotations |
| `hm-module` | the module evaluates, wrappers read token files and export `NINJA_DONE_STATUS_ID`, `tw-writeback` is installed, the import timer and sync script are defined, the taskchampion service is defined |

Live API calls (GitHub, Microsoft Graph, Invoice Ninja) are not in the checks. They need real tokens.

---

## Nixpkgs staging

Per-adapter `package.nix` stubs live in `nixpkgs/pkgs/tools/task-management/`.
To generate the Zig dependency manifest for a nixpkgs PR:

```sh
nix run nixpkgs#zon2nix -- build.zig.zon \
  > nixpkgs/pkgs/tools/task-management/tw-gh/build.zig.zon.nix
```

---

## License

MIT
