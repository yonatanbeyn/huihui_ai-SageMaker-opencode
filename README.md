# Huihui Qwen3.8 27B on SageMaker, with a sandboxed coding agent

Runs [huihui-ai/Huihui-Qwen3.8-27B-abliterated](https://huggingface.co/huihui-ai/Huihui-Qwen3.8-27B-abliterated)
on your own AWS GPU endpoint, and lets [OpenCode](https://opencode.ai) use it from inside a locked-down
Docker sandbox.

> **The endpoint costs about $2.80/hour for as long as it exists, even when idle.**
> Run `./huihui.sh destroy` when you're done.

> **This model has its safety refusals removed.** It won't push back on harmful instructions, including
> ones hidden in a file it reads. That's why the sandbox exists.

## Quick start

Needs the `aws` CLI (signed in as an IAM user), `jq`, `python3` and Docker.

```bash
./huihui.sh up                      # copy the model to S3 if needed, then launch the endpoint
./huihui.sh status                  # wait for InService
./huihui.sh chat "hello"            # quick test
./sandbox.sh --check ~/code/myapp   # test the guardrails
./sandbox.sh ~/code/myapp           # start the coding agent on a project
./huihui.sh destroy                 # stop GPU billing, keep the S3 copy
```

## How it fits together

### Using the agent

```text
 YOUR MAC
┌──────────────────────────────────────────────────────────────────────┐
│  sandbox.sh ── gets a token limited to this one endpoint             │
│      │                                                               │
│      │ starts both containers, removes them on exit                  │
│      ▼                                                               │
│  ┌─ "inside" network: no internet, no route to the Mac ───────────┐  │
│  │                                                                │  │
│  │  ┌─ agent container ───────┐        ┌─ gateway container ───┐  │  │
│  │  │ OpenCode, non-root      │  chat  │ holds the token       │  │  │
│  │  │ sees only /work         │ ─────► │ allows one route only │  │  │
│  │  │ no token, no AWS keys   │ ◄───── │ limits and logs calls │  │  │
│  │  └───────────┬─────────────┘ reply  └───────────┬───────────┘  │  │
│  │              │                                  │              │  │
│  └──────────────┼──────────────────────────────────┼──────────────┘  │
│                 │ shared folder                    │ "outside"       │
│                 ▼                                  │ network         │
│          your project                              │                 │
│          (secrets blanked, .git read-only)         │                 │
└────────────────────────────────────────────────────┼─────────────────┘
                                                     │ HTTPS + token
                                                     ▼
 AWS                                  ┌─ SageMaker endpoint ───────────┐
                                      │ vLLM + the 27B model, 8-bit    │
                                      │ ml.g6e.2xlarge or xlarge, 48 GB│
                                      └────────────────────────────────┘
```

One step of the agent's loop:

```text
1. You type a request in OpenCode.
2. agent   → gateway    the conversation and the list of tools
3. gateway → LLM        the same request, with the token added
4. LLM     → gateway → agent    an answer, or "call this tool"
5. If it's a tool call, OpenCode asks you first (for commands and edits), then runs it
   inside the agent container.
6. The result goes back to step 2, until the LLM gives a final answer.
```

The LLM never runs anything itself. It only asks, and tools run in the agent container.

### Launching the model

```text
./huihui.sh up
   │
   ├─ model already in S3? ── yes ──────────────────────────┐
   │        │ no                                            │
   │        ▼                                               │
   │   Hugging Face ──► temporary AWS machine ──► S3        │
   │                    (checks every checksum)             │
   │                                                        ▼
   └──────────────────────► register the model ──► create the endpoint ──► InService
```

The copy (55.6 GB) runs inside AWS, not through your Mac, and happens once. If it's interrupted, the next
`up` resumes it.

## Guardrails

### Network
- The agent's network has no internet, no outside DNS, and no route to your Mac or the cloud metadata service.
- The gateway is the only way out. It accepts one route (`POST /openai/v1/chat/completions`) and forwards it to
  one fixed address, the `baseURL` in `opencode.json`. Everything else gets a 403.
- Every session gets its own networks, so sessions can't see each other.
- Requests are limited to 20 MB each, 4 at a time and 500 per session, which stops runaway loops.

### Credentials
- The agent container has no AWS keys and no token. Only the gateway holds the token.
- The token can call this one endpoint and nothing else in AWS, even though your own user may be an admin.
- It expires after 8 hours. The sandbox keeps it in a private temporary folder that is deleted on exit.

### User and privileges
- Both containers run as your user ID, never root. If you start the script as root, it switches to `nobody`.
- All Linux capabilities are dropped, privilege escalation is off, and setuid programs are disabled.
- Docker's system call filter is on, and the Docker socket is not shared.

### Files
- Only the project folder is shared. The rest of the container is read-only, apart from temporary space that
  disappears on exit.
- The script refuses to share your home folder or anything containing it, hidden folders in your home,
  `~/Library`, system settings folders, and projects containing `.aws`, `.ssh`, `.gnupg` or `.kube`.
- Common secret files appear empty: `.env`, `.env.*`, `*.pem`, `*.key`, `*.p12`, `id_rsa*`, `id_ed25519*`,
  `.npmrc`, `.netrc`, `.pypirc`, `credentials.json`, `*.tfstate`, `*.tfvars`.
- Folders and files your own tools run code from are read-only: `.git`, `.githooks`, `.husky`, `.vscode`, `.idea`,
  `.envrc`, `.claude`. If the agent creates one that didn't exist, you get a warning.
- `--read-only` makes the whole project read-only.

### Limits
- The agent gets 4 GB of memory, 2 CPUs and 512 processes. The gateway gets 256 MB, 1 CPU and 64 processes.

### Agent permissions
- OpenCode asks before running a command or editing a file. Web access and other folders are denied.
- Config files inside the project are ignored, so a project can't loosen these rules.
- OpenCode's version is pinned. Auto-update, sharing, default plugins and external skills are off.

### Checking them
`./sandbox.sh --check PROJECT` attacks the sandbox from the inside and reports each result. It doesn't need the
endpoint. Run it after changing anything in `sandbox/` or `sandbox.sh`, or after updating Docker.

### What they don't cover
- The agent can still damage files in the project if you approve a bad edit. Commit first.
- Code it writes is not safe just because it was written in a sandbox. Review it before running it on your Mac.
- Secrets inside ordinary source files, or in files not listed above, are visible to the agent and sent to
  the model.
- Containers share a kernel, so a kernel or Docker bug could still allow an escape. For hostile code, use a
  separate virtual machine.

### Side effects to expect
- `npm install` and `pip install` don't work inside. Install packages first, though ones built for macOS may not
  run in the Linux container.
- The agent can't commit. You make the commits.
- Chat history is lost when the session ends.

## Commands

| Command | What it does |
|---|---|
| `./huihui.sh up` | Copy the model if needed and launch the endpoint. Safe to rerun |
| `./huihui.sh status` | Show the endpoint and S3 state |
| `./huihui.sh chat [--think] "..."` | Send one prompt. Replies must finish within 60 seconds |
| `./huihui.sh token` | Print a token for other OpenAI-compatible tools |
| `./huihui.sh logs [--follow]` | Show the model server's log |
| `./huihui.sh destroy` | Delete the endpoint and stop GPU billing. Keeps the S3 copy |
| `./sandbox.sh PROJECT` | Interactive agent session |
| `./sandbox.sh PROJECT run "..."` | One prompt, then exit. Anything needing approval is rejected |
| `./sandbox.sh --log PROJECT` | Also print the gateway's request log at the end |
| `./sandbox.sh --rebuild PROJECT` | Rebuild the images with current security updates |

## Settings

Set these as environment variables, for example `MAX_MODEL_LEN=32768 ./huihui.sh up`.

| Variable | Default | Used by |
|---|---|---|
| `INSTANCE` | `"ml.g6e.2xlarge ml.g6e.xlarge"`, tried in order | `huihui.sh` |
| `MAX_MODEL_LEN` | `65536` tokens, prompt and reply together | `huihui.sh` |
| `MAX_REQUESTS_AT_ONCE` | `8` | `huihui.sh` |
| `QUANTIZATION` | `fp8_per_tensor` | `huihui.sh` |
| `TOKEN_HOURS` | `8` (1 to 12) | both |
| `MAX_REQUESTS` | `500` model calls per session | `sandbox.sh` |
| `MEMORY`, `CPUS` | `4g`, `2` | `sandbox.sh` |

To change an endpoint setting, run `destroy` and then `up` with the new value. If you change the region, endpoint
name or context length, update `opencode.json` to match.

## Costs (us-east-1)

| Item | Price |
|---|---|
| Endpoint | about $2.80/hour, or $67/day |
| Model in S3 | about $1.30/month, less when unused for 30 days or more |
| First copy | about $0.25/hour while it runs |

To remove everything, run `destroy`, then delete the S3 bucket `huihui-models-<account>-<region>` and the IAM role
`huihui-qwen38-27b-sagemaker` in the AWS console.

## Troubleshooting

| Problem | What to do |
|---|---|
| `up` says the model server is crashing | Read the printed error, run `destroy`, fix the setting, run `up` |
| `max_num_seqs exceeds available Mamba cache blocks` | Lower `MAX_REQUESTS_AT_ONCE` |
| `InsufficientInstanceCapacity` | AWS has no free machine. Run `up` again later, or add a type to `INSTANCE`, such as `ml.g6e.4xlarge` ($3.76/hour) |
| `Cannot update in-progress endpoint` | AWS can't delete an endpoint that is still starting. `destroy` waits for it |
| 401 or 403 from the endpoint | The token expired. Restart the sandbox |
| `session limit of 500 requests reached` | Start a new session, or raise `MAX_REQUESTS` |

## Files

| File | Purpose |
|---|---|
| `huihui.sh` | Manages the model and endpoint in AWS |
| `copy_to_s3.py` | Runs in AWS to copy the model from Hugging Face to S3 |
| `sagemaker_token.py` | Builds the endpoint token |
| `opencode.json` | OpenCode's model settings. `sandbox.sh` tightens them further |
| `sandbox.sh` | Starts the sandbox |
| `sandbox/` | Container images, the gateway, and the guardrail checks |
