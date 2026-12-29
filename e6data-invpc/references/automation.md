# Writing install automation (any tool)

Users may ask for the In-VPC install in Terraform, OpenTofu, Pulumi, CloudFormation, AWS CDK, Bicep, ARM, eksctl,
az CLI / bash, Helm values, Kustomize, Argo CD / Flux, Ansible, Crossplane or anything else. Use the same method for
every tool.

## Step 1: list the end state first

Before writing any code, write down what must exist, taken from these pages (URLs in `pages.md`):

| What | Page (per cloud) |
|---|---|
| The exact commands, names, flags, values and expected results | AWS: "Configure registry, VPC, EKS, and networking" then "Deploy workspace and e6data". Azure: "Configure registry, Kubernetes, and networking" then "Deploy workspace and e6data". Start here. |
| The four parts of the install and the end state each must reach | "Install with your own tooling" |
| Checks after install | "Verify the deployment", "Run first query" |
| Network, ports and hostnames | "Network requirements", "Private-only deployment", "Hostnames, ports and IPs" |
| Roles, policies and trust | "Permissions reference", "Run e6data with least privilege", "Kubernetes permissions" |
| Nodes and node pools | "Node provisioning", "Architecture" |
| Versions | "Component versions and operations", plus the release e6data gives at onboarding |
| Removal | "Delete workspace" |

Layers, in order: network (VPC/VNet, subnets, egress, endpoints), cluster (EKS/AKS, node pools, add-ons),
identities (IAM roles / managed identities, Pod Identity / Workload Identity, federated credentials), storage
(metadata bucket / storage account), e6data operator (CRDs, chart), workspace, endpoint (load balancer, DNS, TLS),
verify.

## Step 2: translate into the requested tool

- Use the tool's normal building blocks and well-known official modules where they fit (for example
  terraform-aws-modules/vpc and eks, Azure Verified Modules, eksctl ClusterConfig). Pin provider, SDK and module
  versions to releases you can name. Don't guess an API version; if a feature needs a specific one, say so.
- Put every user-specific value at the top as an input: account or subscription, region, CIDRs, names, tags,
  existing VPC/subnet IDs.
- Put every value e6data gives at onboarding in as a clearly named placeholder: registry, image tags, release,
  control-plane values, tenant. Never invent them. Placeholders must still be valid in form (for example a URL
  placeholder starts with `https://`).
- Kubernetes steps: use the Helm and kubectl commands from the install pages. If the tool can drive Helm (Terraform
  helm provider, Pulumi Kubernetes, Argo CD, Flux), wire them in; otherwise output them as a second stage.
- Check the installer's permissions first, before anything is created: tell the user to run the permission check from
  the "Preflight checks" page (`preflight.sh permissions`, in the `e6data-preflight` skill or image; it needs no
  cluster), with the cluster and workspace names the code uses. In a script, make it the first step, and stop on a FAIL.
- Add a read-only preflight (quotas, free subnet IPs, permissions, outbound access) from the "Preflight checks"
  page, and a verify stage from "Verify the deployment".
- Make it safe to re-run, stop on the first error, and comment why each part exists, citing the docs page title
  (for example "AWS: Deploy workspace and e6data, step 7").
- Don't grant broader permissions than the permissions pages list. If a module's defaults are broader (for example
  an EKS module's default Karpenter policy), say so and narrow them.

Every generated install must also:

1. **Leave the user's defaults alone.** Write kubeconfig to its own file (`--kubeconfig` / `KUBECONFIG`), never to
   `~/.kube/config`. Pass `--region` / `--subscription` explicitly; never run `az account set`. In `az`, put
   `--subscription` after the command (`az account show --subscription X`): `az --subscription X account show` fails.
2. **Include its own teardown,** in reverse order, following "Delete workspace". On AWS include the event rules,
   the queue, the OIDC provider, and deleting every object version in the versioned metadata bucket. On Azure:
   the AKS cluster, then role assignments, then the resource group.
3. **Take a tags input** and apply it to every resource it creates.
4. **Offer each image-registry option the docs allow** (pull access granted by e6data, a pull secret, your own
   mirror).
5. **Use the AccessToken correctly.** It is the password for psql and other PostgreSQL clients (user = your email,
   database = `<cluster>/<catalog>`). It is not an HTTP Bearer token for the console's `/api/v1/...` API.
6. **Fail, don't warn,** when a readiness check still fails after its wait (for example Laminar not Ready after
   5 minutes, which leaves Query History empty). Exit non-zero with the reason.
7. **Keep secrets off disk and out of Git.** Delete rendered files that hold secrets, or write them with mode 600 to
   a temporary folder removed on exit. In GitOps, create secrets outside Git or encrypt them (SOPS, sealed secrets).
8. **Offer to restrict the Kubernetes API endpoint** (private, or limited to the user's CIDRs) rather than leaving it
   open to everyone.
9. **Survive re-applies.** For resources e6data updates after install, use server-side apply with force conflicts
   (`--force-conflicts`, or `force_conflicts = true` in the Terraform kubectl provider) and say why in a comment.
   Don't put values that change every run (for example `timestamp()`) in managed resources.
10. **Wait before checking.** Wait for the load balancer address before testing the endpoint, and check pods by
   their Ready condition with a selector that is verified to match (a selector that matches nothing must fail).
   Give every readiness check a timeout (`kubectl wait` / `kubectl rollout status --timeout`), never a single read:
   a pod can wait minutes for Karpenter to start its node.
11. **Never stop silently.** In bash, add an `ERR` trap (with `set -E`) that prints the step, line and exit code.
   With `pipefail`, don't cut an endless stream with `head` (`tr ... </dev/urandom | head -c 6`): it exits 141 with
   no message. Use `openssl rand -hex 3` for 6 characters.

GitOps: query clusters, metadata services and releases are created by the e6data console at run time; keep them
out of Git. Argo CD sync waves only gate when Application health checks are configured.

## Step 3: check it offline

If the tool's local check is installed, run it. These read local files only: `terraform init -backend=false &&
terraform validate`, `az bicep build --file x.bicep --stdout`, `cfn-lint`, `tsc --noEmit`, `helm template` /
`kubeconform`, `bash -n` and `shellcheck`, `ansible-playbook --syntax-check`. Fix errors. **Never run plan, preview,
apply or deploy** against the user's account. Say which check passed, or that none was available.

## Step 4: label it honestly

- Start every generated file with: "Generated from the e6data In-VPC docs (docs.e6data.com) on <date>. Review
  before use. Run it in a test account first."
- Say which parts follow the documented install steps and which are your translation into a tool that e6data
  hasn't tested. Carry over every "Not tested yet" note from the pages you used.
- List what the user still has to supply and what e6data supplies at onboarding.

## Don't use as a source

- The older public `e6data/terraform` repository: it describes a different model (a cross-account role for
  e6data), not In-VPC.
- Your own default for any version. Add-on versions (Karpenter, load balancer controller, cert-manager) come from
  the "Component versions and operations" page; label them "confirm with e6data".
