# llama-rx580

[![check-examples](https://github.com/bearpixelmedia/llama-rx580/actions/workflows/check-examples.yml/badge.svg)](https://github.com/bearpixelmedia/llama-rx580/actions/workflows/check-examples.yml)

Running Qwen3 8B (Q4_K_M) on an 8 GB AMD RX 580 (Polaris / gfx803) with the
llama.cpp Vulkan build, plus a small client that talks to it and lets the model
call tools.

ROCm dropped gfx803, and Ollama / LM Studio fall back to the CPU on Windows, so
the Vulkan backend is the working path. `scripts/llama-rx580.ps1` installs it.

## Setup

From the repository root, in PowerShell:

```powershell
.\scripts\llama-rx580.ps1
```

The script is safe to re-run. Every step checks before it acts:

- downloads the llama.cpp Vulkan build only when a newer build exists, and
  checks it against the release's SHA-256 when GitHub publishes one;
- verifies the model against Hugging Face's SHA-256, not just its size, and
  resumes a partial download;
- generates the API key once, saves it to `api-key.txt`, has llama-server read it
  from there, and confirms the server accepts it before reporting success;
- does nothing at all while llama-server is already healthy for this model,
  accepts the key, and was started with the same context, GPU layers and bind
  address; when those differ it says what differs, so you can stop it and re-run;
- keeps one previous copy of each server log, so they cannot grow without bound.

It installs to `%LOCALAPPDATA%\llama-rx580` by default and starts
`llama-server` on `127.0.0.1:8080` with an 8192 token context, `--jinja`, and
the generated API key, which the server reads from `api-key.txt` through
`--api-key-file`, so the key does not appear in the process list. Useful
parameters:

```powershell
.\scripts\llama-rx580.ps1 -Port 8081          # different port
.\scripts\llama-rx580.ps1 -Context 16384       # more context; the 8B needs ~8 GiB total, which does not fit 8 GB
.\scripts\llama-rx580.ps1 -BindAddress 0.0.0.0 # also reachable on the LAN
```

To stop the server, use the PID printed by the script (it is also stored in
`server.json` in the install root): `Stop-Process -Id <pid>`.

## Client

`llama_client.py` is standard library only. It reads its configuration from the
environment:

```powershell
$env:LLAMA_BASE_URL = "http://127.0.0.1:8080/v1"   # default
$env:LLAMA_API_KEY  = (Get-Content "$env:LOCALAPPDATA\llama-rx580\api-key.txt" -Raw)
$env:LLAMA_MODEL    = "llama-rx580"               # optional; the server's alias
```

Then:

```powershell
python llama_client.py "explain what a ring buffer is"
python llama_client.py --no-stream "count to five"   # wait for the whole reply
python llama_client.py --models
python llama_client.py --self-check
```

`--self-check` asks the model to call a `get_weather` tool and then answer with
its result. It needs `--jinja` (the setup script passes it) and a model whose
chat template supports tools, as Qwen3 does. Without a tool call it prints a hint
and exits non-zero.

`python check_examples.py` runs every `python llama_client.py ...` example in this
README and in the client's docstring through the client's real parser, so a
documented flag the client rejects fails there instead of in your terminal.

`main` requires `check-examples` to pass before a pull request can merge, so a bad
doc line blocks the merge rather than landing on `main`.

Administrators are exempt from that rule: a direct push to `main` is accepted for
an admin, and `check-examples` still runs on the pushed commit. To make it
airtight, enable "Do not allow bypassing the above settings" on the rule.

## Exposing it

The server requires the API key; keep it that way before opening a tunnel. For a
temporary public URL:

```powershell
cloudflared tunnel --url http://127.0.0.1:8080
```

Then point the client at the printed `https://…` URL:

```powershell
$env:LLAMA_BASE_URL = "https://<the-tunnel-host>"
python llama_client.py --self-check
```

A tunnel that is still starting answers 502 and a server that is still loading
answers 503; the client retries those once after two seconds before reporting an
error.

Pushing a branch without a pull request now runs no check, since the push trigger covers only `main`.

## Checks

Every push to `main` and every pull request runs the `check-examples` workflow:

- every `python llama_client.py ...` example here and in the client's docstring
  goes through the client's real parser;
- `python -m unittest discover -s tests` covers the client's pure helpers,
  the command line's wiring, every `--self-check` message against a fake
  client, and each guard script's exit 1 on a documented flag nothing declares
  (the PowerShell one is skipped where PowerShell is not installed);
- `tests/test-setup-behaviour.ps1` drives the setup script's own header
  parsing, size and SHA-256 checks and keep-or-redownload decision with a fake
  `curl` and a temporary install root, and `tests/test-setup-healthy.ps1` drives
  its healthy-server check (the one that does nothing when the model, context,
  GPU layers and bind address already match, and says what differs when they do
  not) and its decision that a stored server only counts while its pid exists
  and its port answers `/health`, with the GitHub API mocked, so none of it
  needs a download or a server;
- `tests/test-setup-release.ps1` drives which llama.cpp release the run
  installs: the first of the 20 newest that actually ships a Windows Vulkan
  zip, a throw when none of them does, and a `-Version` that throws when that
  tag has no Windows Vulkan build instead of falling back to a newer one;
- `tests/test-setup-install.ps1` drives whether that release is installed at
  all: a `release.json` naming the chosen tag with `llama-server.exe` in place
  downloads nothing and leaves the stamp alone, another tag replaces the
  install and rewrites the stamp, and a matching tag with the binary missing
  reinstalls instead of trusting the stamp, with the download and the archive
  mocked;
- `tests/test-setup-savefile.ps1` drives `Save-File`'s failure paths with a
  fake curl that appends to `-o` the way `-C -` makes curl do: a partial
  download is resumed with `-C -` and leaves only the finished file, a download
  whose SHA-256 does not match is deleted along with its `.part`, and a matching
  hash is moved into place;
- `tests/test-setup-start.ps1` drives the refusals that run before anything
  starts: a live server for this model and port is handed back, one for another
  model or port throws with the `Stop-Process` command, and a port that already
  answers `/health` with nothing stored throws instead of starting a second
  server, then the exact command line it builds (including a model path with a
  space), and the three failures that must leave no `server.json`: a server
  that exits before it is ready, one that never answers `/health` within
  `-StartupTimeout`, and one that answers `/health` but rejects the key file;
  `Start-Process` fails the case if a refusal ever reaches it;
- all six run under `pwsh` 7 and Windows PowerShell 5.1;
- `scripts/llama-rx580.ps1` must parse, with any error annotated at its line,
  under both `pwsh` 7 and the Windows PowerShell 5.1 the script declares;
- every `-Flag` shown in this README or in the script's own `.EXAMPLE` blocks
  must be a parameter of the script.

### Adding a behaviour test

Put the file in `tests/`, then wire it in all four places: the `SCRIPTS` list in
`tests/test_setup_behaviour.py`, `.githooks/pre-push`, the Windows PowerShell
5.1 job's run block in `.github/workflows/check-examples.yml`, and the list
above. `WiringTest` fails, naming the place, while any of them is missing or
still names a file that is gone. Run one file on its own with:

```powershell
pwsh -NoProfile -File tests/test-setup-start.ps1
powershell.exe -NoProfile -File .\tests\test-setup-start.ps1
```

The `.githooks/pre-push` hook runs the same example check and, when PowerShell
is on `PATH` (`pwsh`, else `powershell` or `powershell.exe`), the same
setup-script check and the behaviour tests, so a break in them is caught before
the push reaches CI. With no PowerShell on `PATH` it prints one note and lets
the push through, so there those two are CI-only. It uses the first of
`python`/`python3` that actually runs, so a Microsoft Store `python` stub does
not stand in for a real interpreter. Enable it once per clone with
`git config core.hooksPath .githooks`; `git push --no-verify` skips it for one
push.
