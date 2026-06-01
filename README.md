# task-aggregator

Zig 0.16.0 CLI adapters that pull tasks from external sources into [Taskwarrior](https://taskwarrior.org/) via `task import`. Each adapter writes newline-delimited JSON to stdout; you pipe it to `task import`.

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

### 1. Prerequisites

```sh
cat taskrc-snippet.conf >> ~/.taskrc   # register UDAs
```

### 2. Enter the dev shell (provides zig 0.16.0, task, jq, gh)

```sh
nix develop
```

### 3. Build all adapters

```sh
zig build
# binaries land in ./zig-out/bin/
```

### 4. Run an adapter

```sh
GH_TOKEN=ghp_xxx zig build run-tw-gh -- --org myorg | task import
NINJA_TOKEN=xxx   zig build run-tw-ninja                | task import
```

---

## Installation (Nix)

```sh
nix build .#default          # build all five adapters
nix build .#tw-gh            # build one adapter
nix flake check              # run all checks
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
  --org <name>        Fetch all repos in org (repeatable)
  --repo <owner/name> Fetch a specific repo (repeatable)
  --label <label>     Filter by label, OR logic (repeatable)
  --assignee <login>  Filter by assignee
  --since <ISO-date>  Only issues updated after this date
  --state open|closed|all   (default: open)
  --project <prefix>  Taskwarrior project prefix
```

**Env vars:**
- `GH_TOKEN` (required) — PAT with `repo` + `read:org` scopes
- `GH_API_URL` (optional) — GitHub Enterprise Server base URL

```sh
GH_TOKEN=ghp_xxx tw-gh --org myorg --state open | task import
GH_TOKEN=ghp_xxx tw-gh --repo owner/repo --label bug | task import
```

---

### tw-mstodo — Microsoft To Do

**First-time auth (device flow):**

```sh
MSTODO_CLIENT_ID=<azure-app-id> tw-mstodo --auth
# Opens browser, prints a code — paste it at login.microsoftonline.com/common/oauth2/deviceauth
# Token saved to ~/.config/tw-mstodo/token.json (mode 0600)
```

```
tw-mstodo [flags]
  --all-lists                    Fetch from all lists (default)
  --list <displayName>           Fetch specific list (repeatable)
  --auth                         Run device flow and save token
  --writeback-complete <id>      Mark task complete in MS To Do
```

**Env vars:**
- `MSTODO_CLIENT_ID` (required) — Azure app registration client ID
- `MSTODO_TENANT_ID` (optional, default: `consumers`)
- `MSTODO_TOKEN_FILE` (optional, default: `~/.config/tw-mstodo/token.json`)

```sh
MSTODO_CLIENT_ID=xxx tw-mstodo --all-lists | task import
```

---

### tw-outlook-cal — Outlook Calendar

Reuses the `tw-mstodo` token. Run `tw-mstodo --auth` first.

```
tw-outlook-cal [flags]
  --days <n>          Lookahead window in days (default: 14)
  --calendar <name>   Specific calendar (default: primary)
```

```sh
tw-outlook-cal --days 7 | task import
```

Events get `+calendar` tag; all-day events also get `+allday`. `wait` is set to one hour before the event start.

---

### tw-reminders — Apple Reminders

**macOS only.** On other platforms it exits 0 with a message on stderr.

Requires [`remctl`](https://github.com/jcs/remctl) on PATH, with osascript as a fallback.

```
tw-reminders [flags]
  --lists <name,...>   Comma-separated list names (default: all)
  --complete <id>      Mark reminder complete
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
  --complete <id>           Mark task done (status_id=4)
```

**Env vars:**
- `NINJA_TOKEN` (required) — Settings → API Tokens
- `NINJA_URL` (optional, default: `https://invoicing.co`) — self-hosted base URL

```sh
NINJA_TOKEN=xxx tw-ninja | task import
NINJA_TOKEN=xxx NINJA_URL=https://ninja.example.com tw-ninja | task import
```

---

## Taskwarrior UDAs

All adapters set these custom fields (register them once):

```sh
cat taskrc-snippet.conf >> ~/.taskrc
```

| UDA | Description |
|---|---|
| `source` | Source system: `github`, `mstodo`, `reminders`, `ninja` |
| `source_id` | Unique ID within the source (used for deduplication) |
| `source_url` | Link back to the original item |
| `gh_repo` | GitHub repo (`owner/repo`), set by tw-gh |

---

## Writeback hook

When you mark a task `done` in Taskwarrior, the hook propagates the completion back to the source system.

```sh
# Install
chmod +x hooks/on-modify-writeback
ln -s "$(pwd)/hooks/on-modify-writeback" ~/.task/hooks/on-modify-writeback
```

Writeback support:

| Source | Behaviour |
|---|---|
| `mstodo` | Marks task complete via MS Graph |
| `ninja` | Sets `status_id=4` via Invoice Ninja API |
| `reminders` | Calls `remctl complete <id>` |
| `github` | **No writeback** — close issues manually |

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

### macOS (launchd, every 15 min)

```sh
cp launchd/com.sc2.tw-reminders.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/com.sc2.tw-reminders.plist
```

---

## Development

```sh
nix develop                          # enter shell with zig 0.16.0
zig build                            # build all
zig build -Dtool=tw-gh               # build one adapter
zig build run-tw-gh -- --help        # run with args

# Test JSON output without importing
GH_TOKEN=xxx zig build run-tw-gh -- --repo owner/repo | jq .
```

---

## Nixpkgs staging

Per-adapter `package.nix` stubs live in `nixpkgs/pkgs/tools/task-management/`.
To generate the dependency manifest for a nixpkgs PR:

```sh
nix run nixpkgs#zon2nix -- build.zig.zon \
  > nixpkgs/pkgs/tools/task-management/tw-gh/build.zig.zon.nix
```

---

## License

MIT
