"""Opt-in, target-bound public observations. Never forward kubectl output."""

import os
import base64
import hashlib
import json
import re
import subprocess
import time
from pathlib import Path
from urllib.parse import urlsplit


def _kubectl(config, *args):
    # Keep a single in-memory snapshot for all children. No persisted credentials.
    proc = subprocess.run(
        ["kubectl", "--kubeconfig=/dev/stdin", "--request-timeout=8s", *args],
        input=config,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        timeout=15,
        check=True,
    )
    return proc.stdout.decode()


_READ_ERRORS = (
    OSError,
    ValueError,
    subprocess.SubprocessError,
    TypeError,
    KeyError,
    AttributeError,
)


def _verify(intent, config, context, namespace, emit):
    if not all((context, namespace, intent.get("context"), intent.get("namespace"))):
        emit("B01", "MISSING", "Target unknown. Supply approved context and namespace.")
        return False
    if (context, namespace) != (
        intent["context"],
        intent["namespace"],
    ) or not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", namespace):
        emit("B01", "FAIL", "Wrong target. Check the selected context and namespace.")
        return False
    if not config or not intent.get("server") or not intent.get("caSha256"):
        emit(
            "B01",
            "MISSING",
            "Target unverified. Supply kubeconfig, API URL and CA fingerprint.",
        )
        return False
    # --raw retains public CA bytes. The output projection excludes all users.
    raw = _kubectl(
        config,
        "config",
        "view",
        "--raw",
        "-o",
        r'jsonpath={.contexts}{"\n"}{.clusters}{"\n"}{.current-context}',
    )
    contexts, clusters, current = raw.split("\n")
    selected, endpoints = json.loads(contexts), json.loads(clusters)
    if len(selected) != 1 or len(endpoints) != 1:
        emit("B01", "MISSING", "Ambiguous target. Supply a single-context kubeconfig.")
        return False
    entry, target = selected[0], endpoints[0]
    cluster = target["cluster"]
    ca = base64.b64decode(cluster["certificate-authority-data"], validate=True)
    server = cluster["server"]
    url = urlsplit(server)
    if (
        not ca
        or url.scheme != "https"
        or not url.hostname
        or url.username is not None
        or url.query
        or url.fragment
        or cluster.get("insecure-skip-tls-verify")
        or cluster.get("proxy-url")
        or cluster.get("tls-server-name")
        or cluster.get("certificate-authority")
        or current != context
        or entry["name"] != context
        or entry["context"]["cluster"] != target["name"]
        or entry["context"].get("namespace", namespace) != namespace
        or server.rstrip("/") != intent["server"].rstrip("/")
        or hashlib.sha256(ca).hexdigest() != intent["caSha256"].lower()
    ):
        emit(
            "B01",
            "FAIL",
            "Cluster or trust mismatch. Verify the approved single-context kubeconfig.",
        )
        return False
    return True


def verify_target(intent, kubeconfig, context, namespace, emit):
    """Local kubeconfig validation for the optional infrastructure launcher."""
    try:
        return _verify(
            intent,
            Path(kubeconfig).read_bytes() if kubeconfig else None,
            context,
            namespace,
            emit,
        )
    except _READ_ERRORS:
        emit(
            "B01",
            "MISSING",
            "Target unavailable. Check kubectl and embedded public CA data.",
        )
        return False


def identity(intent, specs, emit):
    if len(specs) != 1:
        emit(
            "B01",
            "MISSING",
            "Cannot identify workspace. Require exactly one NamespaceConfig.",
        )
        return False
    spec = specs[0]
    fields = ["tenant", "workspace", "cluster", "region", "workspaceType", "cloud"]
    fields.extend(
        key for key in ("workspaceID", "tenantID") if spec.get(key) or intent.get(key)
    )
    missing = False
    for key in fields:
        value = spec.get("clusterName" if key == "cluster" else key)
        expected = intent.get(key)
        if not value or not expected:
            missing = True
        elif (value.lower() if key == "cloud" else value) != expected or (
            key == "workspaceType" and value != "cloud_prem"
        ):
            emit(
                "B01",
                "FAIL",
                f"Workspace mismatch. Correct the approved {key} binding.",
            )
            return False
    if missing:
        emit(
            "B01",
            "MISSING",
            "Incomplete identity. Check approved and deployed workspace fields.",
        )
        return False
    emit(
        "B01",
        "PASS",
        "Verified a unique CloudPrem workspace in the approved namespace.",
    )
    return True


def sync_age(metrics):
    def samples(metric):
        labels = r'\{[^}\n]*\bpoller="workspace"[^}\n]*\}\s+([^\s]+)$'
        return re.findall(
            "^e6_workspace_control_plane_" + metric + labels, metrics, re.M
        )

    try:
        (age,) = samples("last_sync_age_seconds")
        (failures,) = samples("consecutive_failures")
        if float(failures) == 0 and 0 <= float(age) <= 300:
            return float(age)
    except ValueError:
        pass
    return None


def refreshed(first, second, elapsed):
    # The Go exporter uses poller registration time until the first success.
    # Require an advance during our observation, allowing for scrape jitter.
    return first is not None and second is not None and second + 1 < first + elapsed


def _compare(code, name, expected, observed, emit):
    if not expected or not observed:
        emit(
            code,
            "MISSING",
            f"Cannot verify {name}. Check the approved and live values.",
        )
    elif expected != observed:
        emit(code, "FAIL", f"Live {name} differs. Check deployment settings.")
    else:
        emit(code, "PASS", f"Verified live {name}.")


def router(intent, records, emit):
    record = records[0] if len(records) == 1 else {}
    _compare(
        "B05", "workspace hostname", intent.get("hostname"), record.get("domain"), emit
    )
    keys = ("issuer", "audience", "jwksUri")
    expected = intent.get("jwt") or {}
    observed = record.get("jwt") or {}
    _compare(
        "B03",
        "router token settings",
        [expected[k] for k in keys] if all(expected.get(k) for k in keys) else None,
        [observed[k] for k in keys] if all(observed.get(k) for k in keys) else None,
        emit,
    )


def destination(env):
    for key in ("WORKSPACE_API_BASE_URL", "AGENT_API_BASE_URL", "API_BASE_URL"):
        if key in env:
            return env[key] or None
    return None


def check_live(intent, kubeconfig, context, namespace, emit):
    try:
        config = Path(kubeconfig).read_bytes() if kubeconfig else None
        if not _verify(intent, config, context, namespace, emit):
            return False
        return _observe(intent, config, context, namespace, emit)
    except _READ_ERRORS:
        emit(
            "B01",
            "MISSING",
            "Live evidence unavailable. Check target, permissions and timeout.",
        )
        return False


def _tag(image):
    return image.split("@")[0].rsplit("/", 1)[-1].partition(":")[2]


def versions(expected, operators, images, emit):
    managers = {
        (image, chart)
        for name, image, chart in operators
        if name == "manager" and chart.startswith("e6-operator-")
    }
    image, chart = next(iter(managers)) if len(managers) == 1 else ("", "")
    _compare("B06", "operator tag", expected.get("operator"), _tag(image), emit)
    _compare("B06", "chart", expected.get("chart"), chart[len("e6-operator-") :], emit)
    for name, wanted in expected.get("images", {}).items():
        tags = {_tag(image) for container, image in images if name == container}
        _compare(
            "B06",
            "container tag",
            wanted,
            next(iter(tags)) if len(tags) == 1 else None,
            emit,
        )


def decode_rows(output, fields):
    rows = []
    for line in output.splitlines():
        values = line.split("\t")
        if len(values) != len(fields) + 1 or values[-1]:
            raise ValueError("invalid public projection")
        rows.append(dict(zip(fields, values)))
    return rows


def machine(wanted, env, emit):
    issuers = [s.strip() for s in (env.get("MACHINE_JWT_ISSUER") or "").split(",")]
    observed = env.get("MACHINE_JWT_AUDIENCE"), env.get("MACHINE_JWT_JWKS_URI")
    if not all(observed) or not any(issuers):
        emit(
            "B08",
            "MISSING",
            "Machine settings unavailable. Verify public xDS provider settings.",
        )
    elif wanted.get("issuer") not in issuers or observed != (
        wanted.get("audience"),
        wanted.get("jwksUri"),
    ):
        emit(
            "B08",
            "FAIL",
            "Machine provider mismatch. Check issuer, audience and signing key endpoint.",
        )
    else:
        emit(
            "B08",
            "PASS",
            "Verified machine provider settings. Exercise scopes and routes in QA.",
        )


def active(pods, container):
    return [
        p["name"]
        for p in pods
        if p["status"] == "Running" and container in p["names"].split()
    ]


def crd_result(version, served, emit):
    if not served:
        emit(
            "B06",
            "MISSING",
            "No public CRD versions found. Check the release manifest.",
        )
    elif version in served:
        emit("B06", "PASS", "Approved API version is served.")
    else:
        emit("B06", "FAIL", "Required CRD version unavailable. Check installed CRDs.")


def supported_crd(crd):
    return bool(re.fullmatch(r"[a-z][a-z0-9-]*\.e6data\.io", crd))


def env_field(raw):
    values = json.loads(raw)
    if not values or len(values) != 1:
        return None
    return values[0].get("value")


def console_name(pods):
    consoles = [
        name for name in active(pods, "console") if name.startswith("e6-console-")
    ]
    if len(consoles) == 1 and re.fullmatch("[a-z0-9.-]+", consoles[0]):
        return consoles[0]
    return None


def poller_samples(first, second, elapsed):
    """Only the leader exports sync counters. Reject failover or competing publishers."""

    def leader(group):
        publishers = [
            name
            for name, text in group.items()
            if "e6_workspace_control_plane_last_sync_age_seconds{" in text
        ]
        return publishers[0] if len(publishers) == 1 else None

    pod = leader(first)
    if not pod or first.keys() != second.keys() or leader(second) != pod:
        return None, None
    return pod, (sync_age(first[pod]), sync_age(second[pod]), elapsed)


def fetch_transport(intent, records, emit):
    expected = intent.get("jwt", {}).get("fetchUri")
    key = "JWT_JWKS_FETCH_URI"
    if not records:
        emit("B03", "MISSING", "No running xDS pod to verify the signing key route.")
    for record in records:
        value = record.get(key)
        if not value and (expected or key in record):
            emit(
                "B03",
                "MISSING",
                "Verify the signing key override on each xDS instance.",
            )
        elif value != expected:
            emit("B03", "FAIL", "Signing key override differs from the approved route.")
        else:
            emit(
                "B03", "PASS", "xDS signing key environment matches the intended route."
            )


def _observe(intent, config, context, namespace, emit, discovery=False):
    def read(*args, ns=namespace):
        return _kubectl(config, "--context", context, "--namespace", ns, "get", *args)

    def rows(resource, fields, ns=namespace):
        projection = (
            "{range .items[*]}"
            + "".join("{" + path + "}" + r'{"\t"}' for path in fields.values())
            + r'{"\n"}{end}'
        )
        return decode_rows(
            read(resource, "-o", "jsonpath=" + projection, ns=ns), fields
        )

    identity_keys = (
        "workspace",
        "tenant",
        "workspaceType",
        "cloud",
        "region",
        "clusterName",
        "tenantID",
        "workspaceID",
    )
    specs = rows("namespaceconfigs.e6data.io", {k: ".spec." + k for k in identity_keys})
    if discovery:
        if not discovered_identity(intent, specs, emit):
            return None
    elif not identity(intent, specs, emit):
        return False

    routers = rows(
        "queryrouters.e6data.io",
        {
            "domain": ".spec.auth.domain",
            "fallback": ".status.httpDomain",
            "jwt": ".spec.auth.jwt",
        },
    )
    fields = {
        "name": ".metadata.name",
        "status": ".status.phase",
        "names": ".spec.containers[*].name",
        "images": ".spec.containers[*].image",
    }
    pods = rows("pods", fields)

    def public_env(pod, container, keys):
        result = {}
        for key in keys:
            selector = (
                f'.spec.containers[?(@.name=="{container}")].env[?(@.name=="{key}")]'
            )
            raw = read("pod", pod, "-o", "jsonpath-as-json={" + selector + "}")
            if raw.strip() and json.loads(raw):
                result[key] = env_field(raw)
        return result

    def scrape():
        return {
            name: read(
                "--raw",
                f"/api/v1/namespaces/{namespace}/pods/{name}:9464/proxy/metrics",
            )
            for entry in pods
            if (name := console_name([entry]))
        }

    console = samples = None
    first = scrape()
    if first:
        start = time.monotonic()
        time.sleep(32)
        elapsed = time.monotonic() - start
        pod, samples = poller_samples(first, scrape(), elapsed)
        if pod:
            keys = ("WORKSPACE_API_BASE_URL", "AGENT_API_BASE_URL", "API_BASE_URL")
            console = public_env(pod, "console", keys)
    ops = rows(
        "pods", dict(fields, chart=r".metadata.labels.helm\.sh/chart"), "e6operator"
    )
    served = {}
    for crd in intent.get("release", {}).get("crds", {}):
        if supported_crd(crd):
            served[crd] = read(
                "customresourcedefinitions.apiextensions.k8s.io",
                crd,
                "-o",
                "jsonpath={.spec.versions[?(@.served==true)].name}",
            ).split()
    machine_keys = (
        "MACHINE_JWT_ISSUER",
        "MACHINE_JWT_AUDIENCE",
        "MACHINE_JWT_JWKS_URI",
    )
    keys = ("JWT_JWKS_FETCH_URI",)
    if discovery:
        keys += ("JWT_ISSUER", "JWT_JWKS_URI", "JWT_AUDIENCE")
    if intent.get("features", {}).get("machine"):
        keys += machine_keys
    machines = [
        public_env(name, "xds-control-plane", keys)
        for name in active(pods, "xds-control-plane")
    ]
    if discovery:
        history = []
        for name in active(pods, "envoy"):
            # e6data fix: Envoy pods are named <workspace>-qr-envoy-<hash>, so match qr-envoy anywhere in the name
            if re.fullmatch(r"([a-z0-9-]+-)?qr-envoy[a-z0-9.-]*", name):
                try:
                    history.append(
                        read(
                            "--raw",
                            f"/api/v1/namespaces/{namespace}/pods/{name}:9901/proxy/stats?filter=jwt_authn.jwks_fetch",
                        )
                    )
                except _READ_ERRORS:
                    history.append("")
        fetch_history(history, emit)
        return discovered_settings(routers, pods, console, samples, ops, machines, emit)
    fetch_transport(intent, machines, emit)
    assess(intent, routers, pods, console, samples, ops, served, machines, emit)
    return True


def assess(intent, routers, pods, console, samples, ops, served, machines, emit):
    """Evaluate only current-run public observations after target verification."""
    normalized = []
    for item in routers:
        record = item.copy()
        record["domain"] = record["domain"] or record["fallback"]
        record["jwt"] = json.loads(record["jwt"] or "{}")
        normalized.append(record)
    router(intent, normalized, emit)

    if console is None:
        emit(
            "B02",
            "MISSING",
            "Identify a single stable console leader to verify registration.",
        )
    else:
        _compare(
            "B02",
            "workspace polling URL",
            intent.get("controlPlaneUrl"),
            destination(console),
            emit,
        )
        if samples and refreshed(*samples):
            emit(
                "B02",
                "PASS",
                "Fresh workspace poll observed without consecutive failures.",
            )
        else:
            emit(
                "B02",
                "MISSING",
                "Sync did not advance. Check poll interval and connectivity.",
            )

    release = intent.get("release") or {}
    operators = [
        (name, image, p["chart"])
        for p in ops
        if p["status"] == "Running"
        for name, image in zip(p["names"].split(), p["images"].split())
    ]
    images = [
        (name, image)
        for p in pods
        if p["status"] == "Running"
        for name, image in zip(p["names"].split(), p["images"].split())
    ]
    versions(release, operators, images, emit)
    for crd, version in release.get("crds", {}).items():
        crd_result(version, served.get(crd), emit)
    for key, settings in intent.get("features", {}).items():
        if settings is False:
            continue
        if key == "machine":
            for values in machines or [{}]:
                machine(settings, values, emit)
        elif key == "telemetry" and active(ops, "otelcol"):
            emit(
                "B09",
                "PASS",
                "Telemetry collector running. Verify delivery separately in QA.",
            )
        else:
            code = {"sso": "B04", "catalog": "B07"}.get(key, "B09")
            emit(
                code,
                "MISSING",
                "Enabled feature status needs independent live evidence.",
            )


def discover(intent, config_bytes, emit):
    """Inspect a cloud-verified, pinned snapshot. Never infer desired values from it."""
    required = ("cloud", "region", "cluster", "context", "namespace")
    if not all(intent.get(k) for k in required) or not config_bytes:
        emit("B01", "MISSING", "Supply a verified cluster and workspace namespace.")
        return None
    if not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", intent["namespace"]):
        emit("B01", "FAIL", "Invalid namespace. Check the selected target.")
        return None
    try:
        return _observe(
            intent,
            config_bytes,
            intent["context"],
            intent["namespace"],
            emit,
            discovery=True,
        )
    except _READ_ERRORS:
        emit(
            "B01",
            "MISSING",
            "Cluster evidence unavailable. Check read access to workspace, operator pods and pod proxy.",
        )
        return None


def discovered_identity(intent, records, emit):
    if len(records) != 1:
        emit(
            "B01",
            "MISSING",
            "Require exactly one NamespaceConfig before inspecting the workspace.",
        )
        return False
    spec = records[0]
    # e6data addition (same opt-in): Azure serverless NamespaceConfigs carry no clusterName; the cluster was
    # already matched against the kubeconfig target above, so use it.
    if os.environ.get("E6_PREFLIGHT_ALLOW_SERVERLESS") == "1" and not (spec.get("clusterName") or "").strip():
        spec = {**spec, "clusterName": intent["cluster"]}
        emit("B01", "INFO", "NamespaceConfig has no clusterName; using the verified cluster target.")
    expected = {
        "cloud": intent["cloud"],
        "clusterName": intent["cluster"],
        "region": intent["region"],
        "workspaceType": "cloud_prem",
    }
    # e6data addition: E6_PREFLIGHT_ALLOW_SERVERLESS=1 also accepts a serverless workspace, so the same
    # after-deploy checks can be tried on any workspace. Default unchanged: CloudPrem only.
    allow_serverless = os.environ.get("E6_PREFLIGHT_ALLOW_SERVERLESS") == "1"
    for field, value in expected.items():
        observed = spec.get(field)
        if field == "workspaceType" and allow_serverless and observed == "serverless":
            emit("B01", "INFO", "Serverless workspace accepted (E6_PREFLIGHT_ALLOW_SERVERLESS=1).")
            continue
        if observed and (observed.lower() if field == "cloud" else observed) != value:
            emit(
                "B01", "FAIL", f"Wrong CloudPrem target. Check NamespaceConfig {field}."
            )
            return False
    if not all((spec.get(k) or "").strip() for k in (*expected, "tenant", "workspace")):
        emit(
            "B01",
            "MISSING",
            "Incomplete workspace identity. Check tenant, workspace and cloud fields.",
        )
        return False
    emit(
        "B01",
        "PASS",
        "One CloudPrem workspace matches the cluster. Tenant and workspace slugs are present, ownership unverified.",
    )
    return True


def fetch_history(history, emit):
    """Cumulative counters are supplementary, not a test of the current key or issuer."""

    def count(text, result):
        return sum(
            int(n)
            for n in re.findall(
                r"\bjwt_authn\.jwks_fetch_" + result + r":\s*(\d+)$", text, re.M
            )
        )

    if any(count(text, "failed") for text in history):
        emit(
            "B03",
            "WARN",
            "Envoy recorded signing key fetch failures. Check recent logs for current impact.",
        )
    # e6data addition: no fetches at all (0 succeeded, 0 failed on every replica) means nothing was tested yet,
    # e.g. a new workspace nobody has logged in to. That is not a warning.
    elif history and all(re.search(r"\bjwt_authn\.jwks_fetch_(success|failed):", t) for t in history) and not any(
        count(text, "success") for text in history
    ):
        emit(
            "B03",
            "INFO",
            "Envoy has not fetched signing keys yet (0 succeeded, 0 failed): normal before the first login or query. Run again after one to confirm.",
        )
    elif history and all(count(text, "success") for text in history):
        emit(
            "B03",
            "PASS",
            "Envoy counters show previous key fetches. Current key validity remains unverified.",
        )
    else:
        emit(
            "B03",
            "WARN",
            "No positive Envoy fetch evidence on every replica. Check stats access and authentication traffic.",
        )


def user_keys(router, machines, emit):
    from settings import url

    jwt = json.loads(router.get("jwt") or "{}")
    mapping = {
        "issuer": "JWT_ISSUER",
        "audience": "JWT_AUDIENCE",
        "jwksUri": "JWT_JWKS_URI",
    }
    if (
        not isinstance(jwt, dict)
        or not all(jwt.get(k) for k in mapping)
        or not machines
    ):
        emit(
            "B03",
            "MISSING",
            "Need one QueryRouter with user JWT settings and running xDS pods.",
        )
        return None
    fetch_key = "JWT_JWKS_FETCH_URI"
    for env in machines:
        if any(not env.get(k) for k in mapping.values()) or (
            fetch_key in env and not env[fetch_key]
        ):
            emit(
                "B03",
                "MISSING",
                "Cannot verify xDS issuer, audience or key route. Check public environment values.",
            )
            return None
        if any(jwt[key] != env[var] for key, var in mapping.items()) or env.get(
            fetch_key
        ) != machines[0].get(fetch_key):
            emit(
                "B03",
                "FAIL",
                "User token settings differ across QueryRouter and xDS. Check the rollout.",
            )
            return None
    override = machines[0].get(fetch_key)
    try:
        url(jwt["issuer"])
        url(jwt["jwksUri"])
        if override:
            url(override, internal=True)
        elif urlsplit(jwt["jwksUri"]).port not in (None, 443):
            raise ValueError
    except ValueError:
        emit(
            "B03",
            "FAIL",
            "Check HTTPS issuer and key URL, direct key port 443, and any internal override.",
        )
        return None
    emit(
        "B03",
        "PASS",
        "User issuer, audience and key URL agree across QueryRouter and running xDS pods.",
    )
    if override:
        emit(
            "B03",
            "INFO",
            "Custom key fetch route present. Check reachability from inside the workspace.",
        )
        return None
    return jwt["jwksUri"]


def inventory(pods, ops, emit):
    def report(label, values):
        if len(values) != 1 or not re.fullmatch(
            r"[a-zA-Z0-9_][a-zA-Z0-9_.+-]{0,127}", next(iter(values))
        ):
            emit(
                "B06",
                "MISSING",
                f"Missing or mixed {label} version. Check rollout status.",
            )
        else:
            emit(
                "B06",
                "INFO",
                f"Observed {label} {next(iter(values))}. Compare with the approved release.",
            )

    def tags(group, name):
        return {
            _tag(image)
            for pod in group
            if pod["status"] == "Running"
            for container, image in zip(pod["names"].split(), pod["images"].split())
            if name == container
        }

    managers = [
        p
        for p in ops
        if p["chart"].startswith("e6-operator-")
        and "manager" in p["names"].split()
        and p["status"] == "Running"
    ]
    report("chart", {p["chart"].removeprefix("e6-operator-") for p in managers})
    report("operator", tags(managers, "manager"))
    report("console", tags(pods, "console"))
    for name in ("xds-control-plane", "envoy"):
        if active(pods, name):
            report(name, tags(pods, name))


def discovered_settings(routers, pods, console, samples, ops, machines, emit):
    from settings import hostname, url

    targets = []
    record = routers[0] if len(routers) == 1 else {}
    domain = record.get("domain") or record.get("fallback")
    if not domain:
        emit("B05", "MISSING", "Check for a single router with a workspace hostname.")
    elif not hostname(domain):
        emit("B05", "FAIL", "Invalid workspace hostname. Check the QueryRouter.")
    else:
        emit(
            "B05",
            "PASS",
            "Workspace hostname is configured. Verify the served certificate separately.",
        )
        targets.append(("B05", "https://" + domain, "https"))
    keys = user_keys(record, machines, emit)
    if keys:
        targets.append(("B03", keys, "jwks"))
    address = destination(console or {})
    if not address:
        emit(
            "B02",
            "MISSING",
            "Identify one stable polling leader and its effective control-plane URL.",
        )
    else:
        try:
            url(address)
        except ValueError:
            emit("B02", "FAIL", "Check the workspace polling HTTPS address.")
        else:
            targets.append(("B02", address, "https"))
    if samples and refreshed(*samples):
        emit("B02", "PASS", "Workspace polling advanced without consecutive failures.")
    else:
        emit(
            "B02",
            "MISSING",
            "Confirm a fresh workspace sync. Check the leader, metrics access and poll interval.",
        )
    inventory(pods, ops, emit)
    return targets
