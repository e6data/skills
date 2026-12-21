"""Public cert-manager status only. Never request the TLS Secret."""

from datetime import datetime, timezone
import json
import subprocess

from runtime import _kubectl


def assess(rows, hostname, emit):
    # e6data addition: no cert-manager Certificate is normal when the certificate comes from elsewhere (a copied-in
    # wildcard on serverless, the customer's own certificate, or the cloud load balancer). Not a warning.
    if len(rows) == 0:
        emit(
            "B05",
            "INFO",
            "Workspace certificate isn't managed by cert-manager (copied-in, customer-provided or on the load balancer). The served certificate is checked by connecting: preflight part2 row 2.6, or here with --allow-host.",
        )
        return
    if len(rows) != 1:
        emit(
            "B05",
            "MISSING",
            "No unique certificate status. Approve the workspace HTTPS host for a direct check.",
        )
        return
    row = rows[0]
    try:
        remaining = datetime.fromisoformat(
            row["expires"].replace("Z", "+00:00")
        ) - datetime.now(timezone.utc)
        names = {s.lower() for s in row["dnsNames"]}
        expected = hostname.lower()
        match = expected in names or (
            "." in expected and "*." + expected.split(".", 1)[1] in names
        )
    except (KeyError, TypeError, ValueError, AttributeError):
        emit(
            "B05",
            "MISSING",
            "Certificate expiry or DNS names unavailable. Approve a direct TLS check.",
        )
        return
    if row.get("ready") == "False" or remaining.total_seconds() <= 0 or not match:
        emit(
            "B05",
            "FAIL",
            "Check envoy-tls certificate readiness, DNS coverage and expiry.",
        )
    elif row.get("ready") != "True":
        emit("B05", "MISSING", "Certificate readiness unknown.")
    elif remaining.days < 30:
        emit("B05", "WARN", "Certificate expires within 30 days. Verify renewal.")
    else:
        emit(
            "B05",
            "PASS",
            "cert-manager reports a ready, unexpired certificate covering the workspace name. Serving chain untested.",
        )


def observations(doc):
    rows = []
    for c in doc["items"]:
        if c["spec"].get("secretName") != "envoy-tls":
            continue
        status = c.get("status", {})
        ready = next(
            (s for s in status.get("conditions", []) if s["type"] == "Ready"), {}
        )
        if not ready.get("observedGeneration") or ready.get("observedGeneration") != c[
            "metadata"
        ].get("generation"):
            ready = {}
        rows.append(
            dict(
                dnsNames=c["spec"].get("dnsNames"),
                expires=status.get("notAfter"),
                ready=ready.get("status"),
            )
        )
    return rows


def inspect(intent, config, hostname, emit):
    try:
        raw = _kubectl(
            config,
            "--context",
            intent["context"],
            "--namespace",
            intent["namespace"],
            "get",
            "certificates.cert-manager.io",
            "-o",
            "json",
        )
        rows = observations(json.loads(raw))
        assess(rows, hostname, emit)
    except (
        subprocess.SubprocessError,
        OSError,
        KeyError,
        ValueError,
        TypeError,
        AttributeError,
    ):
        emit(
            "B05",
            "MISSING",
            "No readable cert-manager evidence. Approve workspace HTTPS with --allow-host HOST:443.",
        )
