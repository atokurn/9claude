# 9claude

One-line installer to run [Claude Code](https://docs.claude.com/en/docs/claude-code) against [9router](http://localhost:20128)'s OpenAI-compatible API with **auto-discovered models**. When 9router adds a new model, 9claude picks it up automatically — no wrapper update, no restart required.

> **Prerequisites**
> - [Claude Code CLI](https://docs.claude.com/en/docs/claude-code) (`claude` on `PATH`)
> - **Python 3** (`python3` on `PATH`) — needed for the local translation proxy
> - A running 9router at `http://localhost:20128` (override with `M9CLAUDE_UPSTREAM` if needed)

## How it works

9router exposes an **OpenAI-compatible** API; Claude Code speaks the **Anthropic** protocol. `9claude` runs a tiny local proxy (`proxy.py`, stdlib-only Python) that translates between the two, **and** keeps a live model registry by polling `/v1/models` on a background thread:

```
claude CLI  --Anthropic/HTTP-->  proxy.py (127.0.0.1:random)  --OpenAI/HTTP-->  9router (localhost:20128)
                                          │
                                          └──> GET /v1/models  (every 5 min, or ?refresh=1)
```

When you launch `9claude`, the wrapper asks the proxy for the freshly-discovered model list and sets `ANTHROPIC_MODEL` (and friends) to the first entry. If 9router adds a model mid-session, the proxy's next poll — or any `?refresh=1` call — picks it up. The wrapper itself never needs updating.

## Install (one command)

### macOS / Linux

```bash
curl -fsSL https://raw.githubusercontent.com/atokurn/9claude/main/install.sh | bash
```

Installs `9claude` + `proxy.py` into `~/.local/bin`. If that directory isn't on your `PATH`, the installer prints the line to add.

### Windows (PowerShell)

```powershell
irm https://raw.githubusercontent.com/atokurn/9claude/main/install.ps1 | iex
```

Installs `9claude` into `%LOCALAPPDATA%\Programs\9claude` and adds it to your user `PATH`. Open a **new** terminal afterward.

> On Windows you can also use the macOS/Linux command above from **Git Bash** or **WSL**.

## Use

```bash
9claude                       # start claude — model is auto-discovered
9claude "refactor this module" # any args pass straight through to claude
9claude --help                 # claude's own help
```

### List what 9router currently exposes

```bash
9claude models
```

Sample output:

```
qd/qmodel_latest
anthropic/claude-sonnet-4
openai/gpt-4o
```

### Pin specific models per tier

Claude Code exposes five env vars for model selection: `ANTHROPIC_MODEL` (main
thread), `ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL` (used when you switch
tiers inside a session via `/model opus` etc.), and `CLAUDE_CODE_SUBAGENT_MODEL`
(for sub-agents). `9claude pick` lets you pin each of those tiers to a
different 9router model id:

```bash
9claude pick main     qd/qmodel_latest            # ANTHROPIC_MODEL
9claude pick opus     qd/qmodel_latest            # ANTHROPIC_DEFAULT_OPUS_MODEL
9claude pick sonnet   anthropic/claude-sonnet-4   # ANTHROPIC_DEFAULT_SONNET_MODEL
9claude pick haiku    qd/qmodel_latest            # ANTHROPIC_DEFAULT_HAIKU_MODEL
9claude pick subagent openai/gpt-4o-mini          # CLAUDE_CODE_SUBAGENT_MODEL
```

When you launch `9claude`, it prints a model map showing what each tier resolves
to. Any tier you don't pin falls back to 9router's auto-discovered first model.

Other forms:

```bash
9claude pick <MODEL_ID>             # shorthand for `pick main <MODEL_ID>`
9claude pick --show                 # print all current pins
9claude pick --clear                # remove all pins
9claude pick --help                 # full usage
```

Pins are stored in `~/.config/9claude/config` (POSIX) or
`%APPDATA%\9claude\config` (Windows), as one line per tier:
`NINEROUTER_MODEL_<TIER>=<model_id>`. You can also set them via env vars at
launch time without persisting: `NINEROUTER_MODEL_SONNET=... 9claude`.

## Subcommands

| Command | What it does |
| --- | --- |
| `9claude` | Start `claude` with auto-discovered (or pinned) models |
| `9claude models` | Print the current model list from 9router |
| `9claude pick [TIER] <ID>` | Pin `<ID>` to a tier (`main`/`opus`/`sonnet`/`haiku`/`subagent`); defaults to `main` |
| `9claude pick --show` | Print all current tier pins |
| `9claude pick --clear` | Remove all tier pins |
| `9claude config [KEY]` | Save an optional API key (no prompt if omitted) |
| `9claude change-key [KEY]` | Alias of `config` |
| `9claude reset` | Delete the stored config |
| `9claude update` | Re-run the installer to upgrade |

## Auth (optional)

9router runs locally and does not enforce API keys. `9claude` works with **no key set** — the proxy simply omits the `Authorization` header. If your 9router setup does require a key:

```bash
9claude config sk-...      # saved to ~/.config/9claude/config (perms 600)
# or, one-off:
NINEROUTER_API_KEY=sk-... 9claude
```

The key is resolved in this order:
1. `9claude config <KEY>` — saved for next time.
2. The stored config file.
3. `NINEROUTER_API_KEY` environment variable — used and saved for next time.
4. *(no prompt — auth is optional)*

| Platform | Where the config is stored |
| --- | --- |
| macOS / Linux | `~/.config/9claude/config` (perms `600`) |
| Windows | `%APPDATA%\9claude\config` (ACL: you only) |

It's stored in plaintext on your machine — anyone with access to your user account can read it. Treat it like any other local credential.

## What it sets

```bash
ANTHROPIC_BASE_URL="http://127.0.0.1:<random-port>"      # the local proxy
ANTHROPIC_AUTH_TOKEN="<your 9router API key or empty>"
ANTHROPIC_MODEL="<main tier: pinned or auto-discovered>"
ANTHROPIC_DEFAULT_OPUS_MODEL="<opus tier: pinned or auto-discovered>"
ANTHROPIC_DEFAULT_SONNET_MODEL="<sonnet tier: pinned or auto-discovered>"
ANTHROPIC_DEFAULT_HAIKU_MODEL="<haiku tier: pinned or auto-discovered>"
CLAUDE_CODE_SUBAGENT_MODEL="<subagent tier: pinned or auto-discovered>"
CLAUDE_CODE_EFFORT_LEVEL="max"
```

Each tier resolves independently: env var > stored pin > 9router's currently
advertised first model. See `9claude pick --help` for the pinning subcommand.

Then runs: `claude --dangerously-skip-permissions "$@"`

> **Note:** `--dangerously-skip-permissions` lets Claude run tools without per-action approval prompts. Convenient, but it means commands and file edits execute without asking. Use it in a directory you trust.

## How auto-discovery handles new 9router models

The proxy runs a background thread that re-queries `9router/v1/models` every `M9CLAUDE_DISCOVERY_INTERVAL` seconds (default **300s**). When the set of model IDs changes:

- `added` and `removed` IDs are logged to the proxy's stderr.
- The in-memory cache is replaced.
- The next `/v1/messages` request uses the new first-id (unless pinned).
- `GET /v1/models` returns the fresh cache immediately.
- `GET /v1/models?refresh=1` forces an immediate re-fetch, no waiting for the next tick.

To make 9claude react faster, set a shorter interval before launching:

```bash
M9CLAUDE_DISCOVERY_INTERVAL=60 9claude   # re-poll every minute
M9CLAUDE_DISCOVERY_INTERVAL=0  9claude   # disable background polling (manual refresh only)
```

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `python3 not found on PATH` | Python 3 missing | `brew install python3` (macOS), `apt install python3` (Debian/Ubuntu), or python.org installer (Windows) |
| `proxy.py not found` | Stale install — wrapper installed but not the proxy | Re-run the install command |
| `Translation proxy failed to start` | Proxy crashed on boot (9router unreachable, etc.) | The wrapper prints the proxy's log to stderr; check there |
| `9claude models` says `Could not reach 9router` | 9router not running, or wrong URL | Start 9router on `http://localhost:20128`, or set `M9CLAUDE_UPSTREAM` to wherever it is |
| `claude` errors with `401` / `api_error` | 9router requires auth and the key is wrong or missing | `9claude config <your-key>` (omit if 9router is open) |
| `claude` errors with `404` / `not_found_error` | The auto-discovered model id is no longer in 9router | `9claude models` to see what's available, then `9claude pick <ID>` to pin a working one |
| `ANTHROPIC_MODEL` shows `default` | 9router returned an empty model list at startup | Verify 9router is up: `9claude models` |
| Streaming responses hang or look broken | 9router SSE format differs from OpenAI's | Open an issue with the response payload |

## Uninstall

**macOS / Linux**

```bash
rm ~/.local/bin/9claude ~/.local/bin/9claude-proxy.py
rm -rf ~/.config/9claude
```

**Windows (PowerShell)**

```powershell
Remove-Item -Recurse -Force "$env:LOCALAPPDATA\Programs\9claude"
Remove-Item -Recurse -Force "$env:APPDATA\9claude"
```

## Coexistence with other Claude Code wrappers (e.g. `m3claude`)

`9claude` and `m3claude` can run side-by-side on the same machine. They use
distinct wrapper binary names, config directories, and proxy env-var
namespaces, so they don't collide in `~/.local/bin/`, `~/.config/`, or your
shell environment.

The one thing to know: `9claude` installs its translation proxy as
`~/.local/bin/9claude-proxy.py`, not `proxy.py`, so it never overwrites
`m3claude`'s `~/.local/bin/proxy.py`. You can run `m3claude` in one terminal
and `9claude` in another at the same time — each spawns its own proxy on its
own OS-assigned port, and each shell's `ANTHROPIC_BASE_URL` points at the
correct one.

<!-- ## Credits

Structure and behavior adapted from [atokurn/m3claude](https://github.com/atokurn/m3claude). License: MIT. -->
