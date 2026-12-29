# Preflight checks (In-VPC, AWS and Azure)

Checks that a customer's EKS / AKS environment is ready for e6data (before deploy),
that a deployed workspace is healthy (after deploy), and that it is ready for the products the
customer turns on (Metriq, Laminar, backend, engine). Everything is in this folder and runs through one
command, `preflight.sh`. The `e6-preflight` image is this same folder with every tool included.

| Command | When | Who needs it |
|---|---|---|
| `permissions` | First, before anything exists: can your login install e6data? | **Everyone** |
| `pre-install` | Before installing e6data (platform and backend checks) | **Everyone** |
| `post-install` | After installing (platform and backend checks) | **Everyone** |
| `metriq` | Before enabling Metriq | Only if you use Metriq |
| `laminar` | Before enabling Laminar | Only if you use Laminar |
| `laminar-health` | After enabling Laminar | Only if you use Laminar |
| `engine` | After a cluster and catalog exist | Query smoke test (needs a personal token) |

Inputs are named flags (`--cloud`, `--cluster`, `--region`, `--resource-group`, `--workspace`, `--namespace`);
`./preflight.sh help` lists them all. The older names (`part1-aws`, `part2-azure`, `laminar-before`,
`check-tools`, `backend before|after`) still work.

Each check prints PASS / WARN / FAIL / INFO lines and a summary. **Fix every FAIL before moving
to the next step.** WARN means e6data works with a limit, or something could not be verified.

## Step by step

### Step 1: Get the checks

Pick the way that fits how you reach your cluster:

| Way | Use it when | Get it |
|---|---|---|
| **Skill** (with a coding agent) | Your machine can reach the cluster (kubectl works) and you use Claude Code, Codex, Cursor, Copilot or another coding agent | `npx skills add e6data/skills --skill e6data-preflight` (needs Node.js) |
| **Scripts** | Your machine can reach the cluster, no coding agent | `git clone https://github.com/e6data/skills` and `cd skills/e6data-preflight` |
| **Image** | You'd rather not install tools (Docker on your machine), or you can only run things inside the cluster (Job) | `public.ecr.aws/e6data/e6-preflight:latest`, public, no login |

All three run the same checks and give the same results. With the skill, ask your agent, for
example "Run the e6data preflight on my EKS cluster `prod-eks` in `us-east-1`", and it follows
the steps below for you.

### Step 2: Check your permissions (no cluster needed)

Sign in to your cloud with the same access you will use to install e6data, then run:

```bash
./preflight.sh permissions --cloud aws --region <region> --cluster <cluster> --workspace <workspace>
```

```bash
./preflight.sh permissions --cloud azure --resource-group <resource-group> --cluster <cluster>
```

It takes under a minute, creates nothing and names every permission you miss. Use the names you will give the new
cluster and workspace: a policy can allow only certain names. Without a name it tests an example one; on Azure,
leave out `--resource-group` and `--cluster` if they don't exist yet. For an existing cluster it checks only what
the workspace needs, and warns about the rest. `pre-install` runs the same check again.

If you have no cluster yet, create it next, then go on with Step 3.

### Step 3: Point kubectl at the cluster

```bash
aws eks update-kubeconfig --name <cluster> --region <region>
```

```bash
az aks get-credentials -g <resource-group> -n <cluster>
```

### Step 4: Check the tools (scripts only; the image has every tool)

```bash
./preflight.sh tools --cloud aws
```

It lists any missing tool and how to install it (for example `brew install coreutils` on a Mac,
which has no `timeout`). Every check runs this test first too, so a missing tool is never
reported as a failed check.

### Step 5: Before installing e6data (everyone)

```bash
./preflight.sh pre-install --cloud aws --cluster <cluster> --region <region>
```

```bash
./preflight.sh pre-install --cloud azure --resource-group <resource-group> --cluster <cluster>
```

It runs the platform checks, then the backend checks, and ends with one line saying which had a FAIL.
`--only platform` or `--only backend` runs one of them.

### Step 6: After installing e6data (everyone)

```bash
./preflight.sh post-install --cloud aws --cluster <cluster> --region <region> --namespace <namespace>
```

```bash
./preflight.sh post-install --cloud azure --resource-group <resource-group> --cluster <cluster> --namespace <namespace>
```

Add `EGRESS=1` in front to also test outbound access from a short-lived pod in the namespace. The backend part
accepts only CloudPrem workspaces; put `E6_PREFLIGHT_ALLOW_SERVERLESS=1` in front to run it on a serverless
workspace (for testing).

### Step 7: Only for the products you use

```bash
./preflight.sh metriq --namespace <namespace>
```

Before enabling Metriq. `PROBE=true` in front adds a test pod for image pull, outbound access and storage.

```bash
./preflight.sh laminar --cloud aws --region <region> --namespace <namespace>
```

```bash
./preflight.sh laminar --cloud azure --namespace <namespace>
```

Before enabling Laminar: storage, identity, Kubernetes permissions (and catalog / Kafka if set in
`teams/laminar/preflight-<cloud>.env`). With no storage set, it tests the workspace storage Laminar
uses by default. Add `RUN_MODE=remote` in front to test as Laminar's own identity (one short-lived pod).

```bash
./preflight.sh laminar-health --namespace <namespace>
```

After enabling Laminar: controller health.

```bash
./preflight.sh engine --host <host> --cluster <cluster> --catalog <catalog> --database <database> \
  --username <username> --token-file ~/.e6data_pat
```

Engine query smoke test: logs in, runs `SELECT 1`, lists the tables and queries one. It needs a running
cluster, a catalog with a table, and a personal access token saved in a file
(`umask 077 && read -rs T && printf '%s' "$T" > ~/.e6data_pat && unset T`). It resumes a suspended cluster.
It writes `report.md` and `report.json`. Details: `teams/engine/README.md`.

Run `./preflight.sh help` for every command and flag.

## Use it with a coding agent (skill)

This folder is also an [Agent Skills](https://agentskills.io) skill (`SKILL.md`): a coding agent asks for
the cloud, cluster, namespace and products, runs the right checks in order and explains every FAIL and WARN.

Install it once (it detects your agents and asks which to install to; add `-g` for all your projects):

```bash
npx skills add e6data/skills --skill e6data-preflight
```

Then ask, for example: "Run the e6data preflight on my EKS cluster `prod-eks` in `us-east-1`; e6data isn't
installed yet." Before each run the agent updates the skill (`npx skills update e6data-preflight -y`), so it
always uses the newest checks. You still log in to your cloud yourself; the agent never needs your passwords
or tokens.

Without `npx`: `git clone https://github.com/e6data/skills` and copy `skills/e6data-preflight` into your
agent's skills folder (Claude Code: `~/.claude/skills/`), or ask the agent to follow `SKILL.md`.

## Running with the image

The same commands go at the end of a `docker run`. Mount your kubeconfig and your cloud login:

```bash
docker run --rm --pull always -v ~/.kube:/root/.kube -v ~/.aws:/root/.aws public.ecr.aws/e6data/e6-preflight:latest \
  pre-install --cloud aws --cluster <cluster> --region <region>
```

```bash
docker run --rm --pull always -v ~/.kube:/root/.kube -v ~/.azure:/root/.azure public.ecr.aws/e6data/e6-preflight:latest \
  post-install --cloud azure --resource-group <resource-group> --cluster <cluster> --namespace <namespace>
```

It runs on your machine with the access you mount and installs nothing in the cluster.
`versions` prints the tool versions in the image; `shell` opens a shell inside it.

## Saving the results

Put `RESULTS_FILE=results.txt` in front of a script command, or add
`-e RESULTS_FILE=/out/results.txt -v "$PWD":/out` to a `docker run`. Each verdict is written as
`VERDICT|row|message`; send the file to e6data if you need help.

## Running inside the cluster (optional)

Use this when you can't run kubectl or cloud logins from a machine, but can apply manifests to the
cluster. For after-deploy checks, run the image as a one-time Job:
[`k8s/e6-preflight-job.yaml`](k8s/e6-preflight-job.yaml). Set the namespace and the check, and give
its service account a read-only cloud identity:

- **AWS:** an IAM role with [`k8s/aws-preflight-readonly-policy.json`](k8s/aws-preflight-readonly-policy.json),
  linked to the service account `e6-preflight/e6-preflight` with IRSA or an EKS Pod Identity association.
- **Azure:** a user-assigned managed identity with **Reader** on the cluster's resource group, its node
  resource group and the resource groups of the workspace storage and network, with a federated
  credential for `system:serviceaccount:e6-preflight:e6-preflight`.

Then:

```bash
kubectl apply -f k8s/e6-preflight-job.yaml
```

```bash
kubectl logs -f job/e6-preflight -n e6-preflight
```

A pod does not have your login, so the file also creates read-only Kubernetes permissions. Run
the before-deploy check with `docker run` or the script instead: it also checks that the person
running it can install e6data.


## What is in this folder

| File | What |
|---|---|
| `preflight.sh` | The one command: tool check, then the chosen check |
| `permissions-aws.sh`, `permissions-azure.sh` | Can your login install e6data? Also run by part 1 (1.8) |
| `part1-aws.sh`, `part1-azure.sh` | Platform, before deploy |
| `part2-aws.sh`, `part2-azure.sh` | Platform, after deploy |
| `workspace-gate.sh` | Used by part 2: marks results caused by a suspended workspace, waits for a starting one |
| `egress-test.sh` | DNS + HTTPS from one short-lived pod (part 2 with `EGRESS=1`) |
| `dryrun-*.yaml` | Objects part 1 sends as a server-side dry run (nothing is saved) |
| `teams/<team>/` | Product teams' checks, as the teams sent them |
| `k8s/e6-preflight-job.yaml` | Run an after-deploy check as a Job |
| `k8s/aws-preflight-readonly-policy.json` | Read-only IAM policy for the Job's cloud identity (AWS) |
| `SKILL.md` | The coding-agent skill (`e6data-preflight`) |



