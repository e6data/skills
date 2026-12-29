---
name: e6data-preflight
compatibility: Needs bash, kubectl and jq on the user's machine, plus the AWS CLI (for EKS) or the Azure CLI and kubelogin (for AKS), all logged in by the user. The product checks also need python3 3.10+, curl and openssl. Or Docker, to use the public e6-preflight image that has every tool.
description: Run e6data's preflight checks on a customer's own EKS (AWS) or AKS (Azure) cluster and explain the results. Before a cluster exists, it checks that the user's own login has the permissions to install e6data. Before deploy, it checks that the cluster and cloud account can run e6data (Kubernetes version, add-ons, node families, quota, permissions, network). After deploy, it checks that the e6data workspace is healthy, and runs the product checks (Metriq, Laminar, backend, engine query test) for the products the user turns on. Use when someone wants to check whether their cluster is ready for e6data, run e6data preflight, validate an e6data install or workspace, check before enabling Metriq or Laminar, or smoke-test an e6data cluster.
---

# e6data preflight

One folder, one command (`preflight.sh`), every check. The checks only read, with two exceptions listed under
[Safety](#safety): a few optional modes start a short-lived test pod, and `laminar` writes and deletes test
files in the workspace storage. Nothing else in the user's cluster or account is changed.
`<skill-dir>` below is the folder this SKILL.md is in.

## The checks

| Command | When | What it answers |
|---|---|---|
| `permissions` | First, even with no cluster yet | Does the user's login have the permissions to install e6data? |
| `pre-install` | Before installing e6data | Can this cluster and account run e6data? (platform and backend checks) |
| `post-install` | After installing, workspace active | Is the workspace healthy? (platform and backend checks) |
| `metriq` | Before turning on Metriq | Does Metriq have what it needs? |
| `laminar` | Before turning on Laminar | Storage, identity and permissions for Laminar |
| `laminar-health` | After turning on Laminar | Is the Laminar controller healthy? |
| `engine` | Once a cluster and a catalog with a table exist | Can a user log in and run queries? |

`permissions`, `pre-install` and `post-install` are needed by everyone. Run the product checks only for the products the user uses
or plans to turn on. `./preflight.sh help` lists every command and flag.

## Step 0: use the newest checks

e6data updates these checks as the platform changes. Before the first check of a session, update the skill:

```bash
npx skills update e6data-preflight -y
```

If it answers that no installed skill matches, run `npx skills list` (add `-g` for the home folder) and look at
the skill's **source**: a local folder can't be updated (see below); otherwise it is installed in the other
scope, so run the update again with `-g` (home folder, for example `~/.claude/skills/`) or `-p` (the project's
`.claude/skills/`). If the user installed the skill without `npx` (a `git clone`), run `git -C <skill-dir> pull` only when
`git -C <skill-dir> rev-parse --show-toplevel` prints `<skill-dir>` itself: the skill folder may sit inside the
user's own project repo, and a pull there would act on their project. A skill installed from a local folder
(`npx skills list` shows a local path as its source) can't be updated. In any of these cases (no Node.js, no
network, local source), carry on with the installed copy and tell the user the checks may not be the newest. Re-read this SKILL.md after an update, since it may have
changed.

## Step 1: find out where the user is

Ask for anything missing; never guess a cluster, namespace or account.

1. **Cloud:** AWS (EKS) or Azure (AKS).
2. **Stage:** no cluster yet, before e6data is installed, or after.
3. **Cluster:** AWS: cluster name and region. Azure: resource group and cluster name. With no cluster yet: the names
   they plan to use for the cluster and the workspace, if they know them (and the AWS region).
4. **After deploy:** the workspace namespace. Look it up, with its state, rather than asking:

   ```bash
   kubectl get namespaceconfigs.e6data.io -A \
     -o custom-columns=NS:.metadata.namespace,TYPE:.spec.workspaceType,SUSPENDED:.spec.suspended
   ```

   - **Suspended workspace:** a workspace should be active after deployment, so ask the user to resume (enable)
     it in the e6data console and run the after-deploy checks again. `post-install` still runs every check: results
     that only happen because nothing is running end in "(because the workspace is suspended: resume it and run
     again)" and are WARNs; everything else is a real result. Report those two groups separately. The
     backend part of `post-install` and `engine` need an active workspace.
   - **Workspace still starting** (just created or resumed): `post-install` waits for it on its own, up to 15 minutes
     (`WAIT_READY_SECS`), until its pods are created, the metadata services exist, the QueryRouter is Ready and
     the load balancer answers, printing what it waits for. Run `engine` after `post-install`.
   - **TYPE `serverless`** (an e6data-hosted workspace, not In-VPC): put `E6_PREFLIGHT_ALLOW_SERVERLESS=1` in front
     of `post-install`, or its backend part stops with "Wrong CloudPrem target".
5. **Products** they use or plan to turn on: Metriq, Laminar, both, none.
6. **Engine test only:** the host, cluster name, catalog, database, username, and the path to a token file (see
   [Engine test](#engine-test)).

## Step 2: check the user's access and tools

The user logs in to their cloud themselves, in their own terminal. Never ask for passwords, keys or tokens in chat.
If the user already has a kubeconfig for the cluster, use it (`export KUBECONFIG=<file>` in each command) instead
of writing a new one.

```bash
aws sts get-caller-identity                                   # AWS: who am I
aws eks update-kubeconfig --name <cluster> --region <region>  # AWS: point kubectl at the cluster
az account show                                               # Azure: who am I
az aks get-credentials -g <resource-group> -n <cluster>       # Azure: point kubectl at the cluster
kubectl config current-context                                # must be the cluster being checked
```

With no cluster yet, skip the kubeconfig commands: `permissions` doesn't need them.

Then check the tools:

```bash
bash <skill-dir>/preflight.sh tools --cloud aws     # or: --cloud azure
```

If it lists missing tools, show the user the install hints it prints. Don't install anything yourself without
asking. If the user has Docker but not the tools, use the image instead (see [Using the image](#using-the-image)).

If kubectl can't reach the cluster from this machine at all (private API, no VPN or jump host), these checks
can't run from here. Point the user to the in-cluster Job in `README.md` ("Running inside the cluster"): it
runs the after-deploy checks as a pod, with the read-only permissions listed there.

## Step 3: run the checks for their stage

Run each check in the background, wait for it to exit, then read its output. A check takes 1 to 15 minutes
(`pre-install` usually 5 to 8); don't stop it for taking long. Run the checks **one at a time, in this order**, not
in parallel; parallel runs on the same cluster slow each other down. Put `RESULTS_FILE=<name>.txt` in front of a
command to also save its result lines.

**1. First, the user's permissions** (no cluster needed, under a minute). Run it before anything is created, signed in
as the identity that will do the install, also when the install will be a script or infrastructure as code:

```bash
bash <skill-dir>/preflight.sh permissions --cloud aws --region <region> --cluster <cluster> --workspace <workspace>
bash <skill-dir>/preflight.sh permissions --cloud azure --resource-group <resource-group> --cluster <cluster>
```

`--cluster`, `--workspace` and `--resource-group` are optional: leave out what the user doesn't know yet. Give every
missing permission from the FAIL lines as a list the user can send to their cloud admin. "Not checked" is not a
pass: say so. With no cluster yet, stop here and run `pre-install` once the cluster is reachable.

**2. Before installing e6data:**

```bash
bash <skill-dir>/preflight.sh pre-install --cloud aws --cluster <cluster> --region <region>
bash <skill-dir>/preflight.sh pre-install --cloud azure --resource-group <resource-group> --cluster <cluster>
```

**3. After installing e6data:**

```bash
bash <skill-dir>/preflight.sh post-install --cloud aws --cluster <cluster> --region <region> --namespace <namespace>
bash <skill-dir>/preflight.sh post-install --cloud azure --resource-group <rg> --cluster <cluster> --namespace <namespace>
```

Each runs the platform checks, then the backend checks, and ends with one line saying which had a FAIL.
`--only platform` or `--only backend` runs one of the two.

**4. Product checks, only for the products they use:**

```bash
bash <skill-dir>/preflight.sh metriq --namespace <namespace>                                  # before enabling Metriq
bash <skill-dir>/preflight.sh laminar --cloud aws --region <region> --namespace <namespace>   # before enabling Laminar (AWS)
bash <skill-dir>/preflight.sh laminar --cloud azure --namespace <namespace>                   # before enabling Laminar (Azure)
bash <skill-dir>/preflight.sh laminar-health --namespace <namespace>                          # after enabling Laminar
```

Run `laminar-health` only once Laminar is turned on: before that it fails with "laminar-controller not found". If
the user only plans to turn it on, run `laminar` now and tell them to run `laminar-health` afterwards. Likewise run
`engine` once a cluster and a catalog with a table exist.

`laminar` finds the workspace storage on its own; the user can override it in
`teams/laminar/preflight-<cloud>.env` (copy it from the `.env.template` next to it). It writes and deletes small
test files under the Laminar folders of that storage; tell the user before running it. By default (local mode) it
tests storage with **the user's own login**, not Laminar's: a storage "DENIED" FAIL then means the user's identity
has no data access, not that Laminar's does. Say so, and offer `RUN_MODE=remote` (tests as Laminar's identity,
starts one test pod, needs a running workspace) to verify Laminar itself.

### Engine test

Needs an e6data cluster and a catalog with at least one table, and a personal access token that the user creates in
the e6data console.

**Ask before running it.** Its login resumes the cluster if it is suspended (auto-resume), even one someone
suspended by hand, and the cluster then stays up, and costs money, until it is suspended again. Ask the user whether
the cluster is running, and if it is or may be suspended, whether it may be resumed. Run the test only after a clear
yes; if they say no, skip it and say they can resume the cluster in the console and ask again.

The user saves the token to a file in their own terminal:

```bash
umask 077 && read -rs T && printf '%s' "$T" > ~/.e6data_pat && unset T    # paste the token, press Enter
```

Then:

```bash
bash <skill-dir>/preflight.sh engine --host <host> --cluster <cluster> --catalog <catalog> \
  --database <database> --username <username> --token-file ~/.e6data_pat
```

It writes `report.md` and `report.json` and prints their paths. Remind the user to delete the token file afterwards
(`rm ~/.e6data_pat`), and, if the test resumed the cluster, that it stays up until they suspend it. Details:
`teams/engine/README.md`.

## Step 4: report the results

Most checks print lines like `PASS|1.3|...`, `WARN|...`, `FAIL|...`, `INFO|...`, then a summary. Give the user:

1. **Per check:** how many PASS, WARN, FAIL.
2. **Every FAIL**, in plain words: what is wrong and the fix the line gives. A FAIL must be fixed before installing
   (before deploy) or before the workspace is used (after deploy).
3. **Every WARN**: what it means for e6data and whether it needs action. Some WARNs only mean "not checked" (for
   example Metriq 3.6 to 3.10 without `PROBE=true`); say so.
4. **INFO lines** only when they matter to the user's question.
5. Where the result files are.

Report what the checks found. Don't change the user's cluster or account to fix a FAIL unless the user asks for
that specific change.

## Safety

- Every check reads only, except these optional modes, which start one short-lived test pod in the workspace
  namespace and delete it afterwards. **Ask the user before using any of them:**
  - `EGRESS=1` in front of `post-install` (outbound access from inside the cluster)
  - `PROBE=true` in front of `metriq` (image pull, outbound access, storage from a pod; may start a node)
  - `RUN_MODE=remote` in front of `laminar` (tests as Laminar's own identity)
- `laminar` writes and deletes small test files in the workspace storage (under its Laminar folders), with
  the user's identity (local mode) or Laminar's (remote mode). Tell the user before running it.
- `pre-install` asks AWS for **dry runs** of instance launches and Kubernetes for **server-side dry runs**: nothing is
  created.
- Never print or repeat a token, key or password. The engine test reads its token from a file only.
- Work only on the cluster and account the user named. Check `kubectl config current-context` before each check.

## Using the image

Everything above also runs from the public image `public.ecr.aws/e6data/e6-preflight:latest`, with every tool
included. The command after the image name is the same as after `preflight.sh`:

```bash
docker run --rm --pull always -v ~/.kube:/root/.kube -v ~/.aws:/root/.aws public.ecr.aws/e6data/e6-preflight:latest \
  pre-install --cloud aws --cluster <cluster> --region <region>
docker run --rm --pull always -v ~/.kube:/root/.kube -v ~/.azure:/root/.azure public.ecr.aws/e6data/e6-preflight:latest \
  pre-install --cloud azure --resource-group <resource-group> --cluster <cluster>
```

## Exit codes

`preflight.sh` exits `2` for wrong arguments and `3` when a needed tool is missing. After that, each check sets its
own exit code (the platform checks exit `1` when there is a FAIL; the backend check exits `2` when its result is
INCOMPLETE, and `pre-install` / `post-install` return the worse of the two; some product checks always exit `0`), so judge the result by the FAIL lines and the summary, not by
the exit code alone.
