# e6data REST smoke test

Checks that you can reach an e6data cluster over HTTPS, authenticate, run SQL, list tables and query one table, using
only `curl` and `jq` against the e6data REST API. No Java needed. Writes `report.md` and `report.json`.

It is an [Agent Skills](https://agentskills.io) skill: `SKILL.md` tells a coding agent how to run it, and
`scripts/run_smoke_test.sh` does the work, so it also runs without an agent.

## Prerequisites

**On your machine**

- **bash, curl 7.55+ and jq 1.6+.** macOS, Linux, or WSL on Windows. The bash that ships with macOS (3.2) works. jq
  ships with macOS 15 and later; elsewhere install it with `brew install jq`, `apt install jq` or `dnf install jq`
  (some older Linux releases ship jq 1.5, which is too old).

**Network**

- HTTPS (port 443) to the e6data host. A VPN or firewall must allow it. curl uses `HTTPS_PROXY` if it is set.

**On the e6data side**

- The workspace, cluster and catalog already exist. If the workspace is suspended, resume it in the console first.
  A suspended cluster with auto-resume on is resumed by the first request; the script waits for it (up to 10
  minutes by default). With auto-resume off, resume it in the console first. Running the test therefore wakes a
  suspended cluster, even one suspended by hand, and it stays up until it is suspended again.
- The database you test exists and has at least one table that is not a view (or name one with `--table`).
- A personal access token for your user, with access to that cluster and catalog.

**Inputs to have ready**

- The host (for example `e6data.example.com`), cluster name, catalog and database.
- The username the token belongs to.
- The token, saved in a file only you can read (see step 1 under [Use](#use)). Never paste it into a chat.

**Time.** A run usually takes under a minute, plus the time a suspended cluster needs to resume.

Nothing else is needed: no Java, e6data source code, internal credentials or kubectl.

## Install for a coding agent

Copy this whole folder, `e6data-rest-smoke-test/`, into the skills folder your agent reads:

| Agent | Folder |
|---|---|
| Claude Code | `~/.claude/skills/` or `<project>/.claude/skills/` |
| GitHub Copilot / VS Code | `<project>/.github/skills/` or `<project>/.agents/skills/` |
| OpenAI Codex CLI | `~/.codex/skills/` |
| Gemini CLI | `~/.gemini/skills/` |
| Other agents | `<project>/.agents/skills/`, or see the agent's docs |

An agent without skills support can still use it: ask it to follow `e6data-rest-smoke-test/SKILL.md`.

## Use

1. Save your personal access token to a file only you can read (paste the token, press Enter):

   ```bash
   umask 077 && read -rs T && printf '%s' "$T" > ~/.e6data_pat && unset T
   ```

2. Ask your agent, giving the connection details and the token file, never the token itself:

   > Smoke test this e6data cluster over REST. Host `e6data.example.com`, cluster `prod1`, catalog `sales`,
   > database `orders`, username `jane@company.com`, token in `~/.e6data_pat`.

   Or run the script yourself:

   ```bash
   bash scripts/run_smoke_test.sh \
     --host e6data.example.com --cluster prod1 --catalog sales --database orders \
     --username jane@company.com --password-file ~/.e6data_pat
   ```

   Add `--table <name>` to query a specific table.

3. Read the report path it prints. Delete the token file when you're done: `rm ~/.e6data_pat`.

## What it calls

| Step | Request |
|---|---|
| Authenticate | `POST /api/v1/authenticate` with `{"user": …, "password": <token>}`; returns `sessionId` |
| Run SQL | `POST /api/v2/sql/statements/?wait_timeout=<N>s` with `{"statement", "catalog", "schema"}` and `Authorization: Bearer <sessionId>` |
| Poll | `GET /api/v2/sql/statements/<statement_id>` until the state is `SUCCEEDED`, `FAILED` or `CANCELED` |
| Clean up | `POST /api/v2/sql/statements/<statement_id>/clearOrCancel` after each statement, and to cancel one that timed out |

Every request carries the `cluster-name` header. The statements run are `SELECT 1`, `SHOW TABLES`,
`DESCRIBE TABLE` (to skip views), `select * … limit 1` on one table, and `SHOW DATABASES` for hints when the database
is wrong. All are reads. The session is not logged out (there is no logout endpoint); it expires on its own.
