# supabase-keepalive: keep free-tier Supabase projects from pausing

[![CI](https://github.com/AndiF1208/supabase-keepalive/actions/workflows/ci.yml/badge.svg)](https://github.com/AndiF1208/supabase-keepalive/actions/workflows/ci.yml)

**supabase-keepalive** is a Supabase keepalive script in Bash for developers with projects on the Supabase Free plan, where projects with low activity get paused. It finds your projects through the Supabase Management API, requests a restore for any that are paused, and sends one real database read to each active project. Run it on a schedule with launchd (macOS) or cron (Linux).

```bash
git clone https://github.com/AndiF1208/supabase-keepalive.git && cd supabase-keepalive
```

## Why free Supabase projects get paused

Supabase pauses Free plan projects that show low activity over a 7-day period. It gives no exact threshold, but says that typically a few user requests to the database each day over the previous week are enough (see [Supabase: free project pausing](https://supabase.com/docs/guides/platform/free-project-pausing)).

Listing projects through the Management API (`api.supabase.com`) or calling `/auth/v1/health` does not read your tables. supabase-keepalive therefore reads a real table through the project's own REST endpoint (`https://<ref>.supabase.co/rest/v1/<table>`). Treat this as best effort, not a guarantee.

## What it does

For every project your access token can see (or only the ones you list):

1. **Paused** (`INACTIVE`, `PAUSE_FAILED`): requests a restore and reports it as a problem.
2. **Starting, restoring, upgrading, restarting, resizing**: skips the project for this run.
3. **Active** (`ACTIVE_HEALTHY`):
   - picks one table in the `public` schema, preferring one the `anon` role can read,
   - reads one row with `GET /rest/v1/<table>?select=*&limit=1`, trying the legacy `anon` key, then the publishable key, and only then reveals and uses the secret key.
   A `2xx` answer counts as success, and so does a Postgres access error of SQLSTATE class 42 such as `42501 permission denied`, because the table query ran in the database. PostgREST errors (`PGRST...`), connection errors (such as `57P03`) and rejected keys count as failures.
4. **Any other state** (for example `ACTIVE_UNHEALTHY`, `RESTORE_FAILED`): reported as a problem, no ping.

A project without any table in the `public` schema is reported as a problem: create a small table there (it may stay empty) so the script has something to read.

## Requirements

- `bash`, `curl`, `jq`, `python3`
- macOS for the optional launchd wrapper and notifications; the core script also runs on Linux
- A Supabase [personal access token](https://supabase.com/dashboard/account/tokens)

## Quick start

In the clone directory:

```bash
read -rs SUPABASE_ACCESS_TOKEN && export SUPABASE_ACCESS_TOKEN   # paste the token, press Enter
./keepalive.sh
```

`read -rs` keeps the token out of your shell history and off the screen.

Example output:

```text
Supabase keepalive  2026-01-01T09:00:00Z
  my-app (abcdefghijklmnopqrst) status=ACTIVE_HEALTHY -> OK (read ok via anon, HTTP 200, table=notes)
  side-project (tsrqponmlkjihgfedcba) status=INACTIVE -> PAUSED, restore requested (HTTP 200)
RESULT: 1 PROBLEM(S), 1 pinged, 0 skipped of 2 projects.
```

## Configuration

All settings come from environment variables. Nothing is hard-coded.

| Variable | Required | Default | Purpose |
|---|---|---|---|
| `SUPABASE_ACCESS_TOKEN` | yes | none | Personal access token for the Management API |
| `SUPABASE_PROJECT_REFS` | no | all projects | Comma- or space-separated project refs. Every listed ref must exist, otherwise the run stops before changing anything |
| `SUPABASE_KEEPALIVE_STATE_DIR` | no | `./state` next to the script | Where reports and logs are written |

### Token permissions

The script uses these Management API operations: list projects, run one SQL query that only reads (to pick a table), read project API keys (the secret key only as a last resort), and restore a project. A scoped token needs permission for each of them; restore is only needed if you want paused projects restored automatically.

For the SQL query endpoint, Supabase's [API description](https://api.supabase.com/api/v1-json) lists `database_read` and `database_write` as permissions; the script's query only reads. Whether read permission alone is enough has not been tested.

## Schedule it

Run it at least once a day. More often is safer, because one run normally sends only one table read per project. A paused project is restored by one run and pinged by a later run once it reports `ACTIVE_HEALTHY` again.

### macOS (launchd)

1. Store the token in your keychain. `launchd-run.sh` reads it from there when `SUPABASE_ACCESS_TOKEN` is not set:

   ```bash
   security add-generic-password -s supabase-keepalive -a "$USER" -w
   ```

2. From the clone directory, install the job with the path filled in, check it and start it:

   ```bash
   mkdir -p ~/Library/LaunchAgents
   PLIST=~/Library/LaunchAgents/com.example.supabase-keepalive.plist
   cp com.example.supabase-keepalive.plist "$PLIST"
   plutil -remove ProgramArguments.1 "$PLIST"
   plutil -insert ProgramArguments.1 -string "$PWD/launchd-run.sh" "$PLIST"
   plutil -lint "$PLIST"
   launchctl bootstrap gui/$(id -u) "$PLIST"
   ```

The job runs daily at 09:00 and at login. Output is appended to `state/launchd.log`. When a run fails, the wrapper tries to show a macOS notification (best effort).

### Linux (cron)

Keep the token in a file only you can read, then add a crontab entry:

```bash
mkdir -p ~/.config/supabase-keepalive
( umask 077; read -rs t && printf '%s' "$t" > ~/.config/supabase-keepalive/token )
```

```cron
0 9 * * * out="$(SUPABASE_ACCESS_TOKEN="$(cat ~/.config/supabase-keepalive/token)" /path/to/supabase-keepalive/keepalive.sh 2>&1)" || { status=$?; printf '\%s\n' "$out"; exit "$status"; }
```

A successful run prints nothing. A failed run prints its full output, which cron mails to you if mail is set up. The backslash before `%` is crontab syntax.

## Output and exit codes

- `state/last-run.txt`: report of the latest run, or a single `FATAL` line if the project list failed or a project ref was unknown. Setup errors do not update it.
- `state/history.jsonl`: one line per completed run, for example `{"ts":"...","projects":3,"pinged":3,"skipped":0,"problems":0}`. Runs that stop early (setup error, API unreachable) write no history line.
- `state/launchd.log`: launchd output (wrapper only)

`history.jsonl` and `launchd.log` are renamed to `<file>.1` by `cleanup.py` once they exceed 1 MiB.

| Exit code | Meaning |
|---|---|
| `0` | No problems: every selected project was pinged or skipped while in transition |
| `1` | At least one problem: a paused project, a failed ping, a missing table, a critical state, an API error or an unknown project ref |
| `2` | Setup error: missing token or tool, or an empty `SUPABASE_PROJECT_REFS` |

## Limitations

- Run one instance at a time. Overlapping runs share the report and log files and can interleave or rotate them twice.
- Project names containing line breaks and table names that are only dots or end in a line break are not supported.
- Legacy `anon` keys are matched by `type` `legacy`; on projects whose key list has no type, the script falls back to the publishable or secret key.
- The secret-key fallback requests the revealed key list, which contains all secret keys of the project; only one is used, and the response is deleted after the run.
- If reading the API keys fails, the report shows the last HTTP status of the run, not the key request.
- An empty but successful project list counts as zero projects and exits `0`.

## Security notes

- A personal access token can manage your projects. Keep it in the keychain or a private file, never in the repository or the plist.
- The token and API keys are passed to `curl` through standard input, so they do not appear in its command-line arguments. `curl` ignores `~/.curlrc`, does not follow redirects and only speaks HTTPS.
- The secret API key is revealed only when the `anon` and publishable keys cannot reach the table, and it is used for nothing but one `select ... limit 1`. Responses stay in a private temporary directory that is deleted after each run.
- Requests go only to `api.supabase.com` and your own `*.supabase.co` projects. State files are created with mode `600`.

## FAQ

### How do I prevent a Supabase project from pausing?

Give it regular database activity, for example by running supabase-keepalive on a schedule. That is best effort; projects under a paid plan are not subject to automatic pausing.

### What counts as database activity?

Supabase speaks of user requests to the database and gives no exact threshold. This script sends a REST read of a real table rather than relying on `/auth/v1/health` or a project listing, which do not read your tables.

### How many requests are needed to prevent a pause?

Supabase gives no exact number; typically a few user requests to the database each day over the previous week are enough. One run normally sends one table read per active project, so running it several times a day is safer.

### How do I restore a paused Supabase project?

Run the script: it requests a restore through the Management API, and a later run pings the project once it reports `ACTIVE_HEALTHY`. Supabase allows a restore for up to 1 year after the pause.

### Will I lose my data if my project pauses?

According to Supabase, a project restored within 1 year returns to its previous state, including data and configurations.

### My project has no tables. Does it work?

Not until you create a table in the `public` schema. It can stay empty and does not need to be readable by `anon`.

### Can I keep only some projects awake?

Yes. Set `SUPABASE_PROJECT_REFS`, for example `SUPABASE_PROJECT_REFS=abcdefghijklmnopqrst,tsrqponmlkjihgfedcba`. A ref that the token cannot see stops the run with exit code 1.

### Does it work with the new publishable and secret API keys?

Yes, as fallbacks after the legacy `anon` key. They are sent only in the `apikey` header.

### Does it need a server or GitHub Actions?

No. It runs on any machine that meets the [requirements](#requirements), scheduled with launchd, cron or a systemd timer.

## License

[MIT](LICENSE)
