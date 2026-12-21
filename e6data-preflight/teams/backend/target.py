"""Pin the trusted current kubeconfig to the cloud target without writing credentials."""

import base64
import hashlib
import json
import re
import subprocess
from urllib.parse import urlsplit


def _read(*args):
    proc = subprocess.run(
        args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=30
    )
    return json.loads(proc.stdout)


def current_context():
    # Local command only. Keep credentials in memory for kubectl --kubeconfig=/dev/stdin.
    return _read(
        "kubectl", "config", "view", "--raw", "--flatten", "--minify", "-o", "json"
    )


def _metadata(cloud, cluster, location):
    if cloud == "aws":
        return _read(
            "aws",
            "eks",
            "describe-cluster",
            "--name",
            cluster,
            "--region",
            location,
            "--output",
            "json",
            "--no-cli-pager",
            "--query",
            "cluster.{arn:arn,endpoint:endpoint,certificateAuthority:certificateAuthority}",
        )
    return _read(
        "az",
        "aks",
        "show",
        "--resource-group",
        location,
        "--name",
        cluster,
        "--output",
        "json",
        "--query",
        "{id:id,location:location,fqdn:fqdn,privateFqdn:privateFqdn,azurePortalFqdn:azurePortalFqdn}",
    )


def bind(cloud, cluster, location, namespace, view, metadata, emit):
    """Bind authoritative AWS or Azure metadata before any remote kubectl operations."""

    def reject():
        emit(
            "B01",
            "FAIL",
            "Cluster, endpoint or trust mismatch. Check cloud target and current context.",
        )

    try:
        if len(view["contexts"]) != 1 or len(view["clusters"]) != 1:
            return reject()
        ctx, entry = view["contexts"][0], view["clusters"][0]
        context = view["current-context"]
        local = entry["cluster"]
        server = local["server"]
        parsed = urlsplit(server)
        if (
            not context
            or context != ctx["name"]
            or ctx["context"]["cluster"] != entry["name"]
            or parsed.scheme != "https"
            or not parsed.hostname
            or parsed.port not in (None, 443)
            or parsed.username is not None
            or parsed.path not in ("", "/")
            or parsed.query
            or parsed.fragment
            or any(
                local.get(k)
                for k in (
                    "proxy-url",
                    "insecure-skip-tls-verify",
                    "tls-server-name",
                    "certificate-authority",
                )
            )
        ):
            return reject()
        ca = base64.b64decode(local["certificate-authority-data"], validate=True)
        if not ca:
            raise ValueError
        intent = dict(
            cloud=cloud,
            cluster=cluster,
            namespace=namespace,
            context=context,
            server=server,
            caSha256=hashlib.sha256(ca).hexdigest(),
        )
        if cloud == "aws":
            arn = metadata["arn"].split(":")
            if (
                len(arn) != 6
                or arn[0] != "arn"
                or arn[2] != "eks"
                or arn[3] != location
                or not arn[4].isdigit()
                or arn[5] != "cluster/" + cluster
                or metadata["endpoint"].rstrip("/") != server.rstrip("/")
                or base64.b64decode(
                    metadata["certificateAuthority"]["data"], validate=True
                )
                != ca
            ):
                return reject()
            intent.update(account=arn[4], region=location)
        else:
            parts = metadata["id"].strip("/").split("/")
            if (
                len(parts) != 8
                or not parts[1]
                or metadata["id"].lower()
                != f"/subscriptions/{parts[1]}/resourcegroups/{location}/providers/microsoft.containerservice/managedclusters/{cluster}".lower()
            ):
                return reject()
            hosts = [
                metadata[key].lower()
                for key in ("fqdn", "privateFqdn", "azurePortalFqdn")
                if metadata.get(key)
            ]
            if not hosts or not metadata.get("location"):
                raise ValueError
            if parsed.hostname not in hosts:
                return reject()
            intent.update(
                account=parts[1], region=metadata["location"], resourceGroup=location
            )
            emit(
                "B01",
                "INFO",
                "AKS endpoint matched. TLS uses the trusted kubeconfig CA, not independently verified by AKS metadata.",
            )
        if namespace is not None:
            ctx["context"]["namespace"] = namespace
        emit(
            "B01",
            "PASS",
            "Current context matches cloud target. Snapshot pinned for this run.",
        )
        return intent, json.dumps(view).encode()
    except (KeyError, TypeError, AttributeError, ValueError):
        emit(
            "B01",
            "MISSING",
            "Cannot establish cloud identity. Verify endpoint metadata and kubeconfig CA.",
        )
        return None


def resolve(cloud, cluster, location, namespace, emit):
    if (
        cloud not in ("aws", "azure")
        or not all(
            isinstance(v, str) and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.()-]*", v)
            for v in (cluster, location)
        )
        or (
            namespace is not None
            and not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", namespace)
        )
    ):
        emit(
            "B01",
            "FAIL",
            "Check provider, cluster, region or resource group, and namespace arguments.",
        )
        return None
    try:
        view = current_context()
        metadata = _metadata(cloud, cluster, location)
    except (OSError, ValueError, subprocess.SubprocessError):
        emit(
            "B01",
            "MISSING",
            "Check current kubectl context, cloud CLI login and cluster read access.",
        )
        return None
    return bind(cloud, cluster, location, namespace, view, metadata, emit)
