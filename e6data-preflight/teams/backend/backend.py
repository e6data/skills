"""CloudPrem backend preflight. Use cloud login and the current kubectl context or compare two local records."""

import argparse
from collections import Counter
from datetime import datetime, timezone
import json
import os
import re
import sys


def invalid(*_):
    raise ValueError("invalid input")


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        invalid()
    return obj


def validate_text(value):
    if isinstance(value, dict):
        for key, item in value.items():
            validate_text(key)
            if key in ("certificate", "nextCertificate"):
                if not isinstance(item, str) or not re.fullmatch(
                    r"-----BEGIN CERTIFICATE-----\r?\n[A-Za-z0-9+/=\r\n]+-----END CERTIFICATE-----\s*",
                    item,
                ):
                    invalid()
            else:
                validate_text(item)
    elif isinstance(value, list):
        for item in value:
            validate_text(item)
    elif not isinstance(value, bool) and (
        not isinstance(value, str)
        or not value.strip()
        or value != value.strip()
        or "|" in value
        or not value.isprintable()
        or "PRIVATE KEY" in value
    ):
        invalid()


def load_config(path):
    with open(path, "rb") as stream:
        data = stream.read(1048577)
    if len(data) > 1048576:
        invalid()
    obj = json.loads(
        data.decode(), object_pairs_hook=unique_object, parse_constant=invalid
    )
    if not isinstance(obj, dict):
        invalid()
    validate_text(obj)
    return obj


class Report:
    def __init__(self, stage):
        self.stage = stage
        self.row = "1.9" if stage == "before" else "2.9"
        self.counts = Counter()

    def emit(self, check, status, message):
        if (
            not re.fullmatch("B0[1-9]", check)
            or not message.isprintable()
            or "|" in message
        ):
            invalid()
        self.counts[status] += 1
        verdict = "WARN" if status == "MISSING" else status
        label = {"MISSING": "MISSING ", "WARN": "ADVISORY "}.get(status, "")
        print(f"{verdict}|{self.row}|{check} {label}{message}")

    def finish(self):
        c = self.counts
        code = 1 if c["FAIL"] else 2 if c["MISSING"] else 0
        status = ("PASS", "FAIL", "INCOMPLETE")[code]
        verdict = ("PASS", "FAIL", "WARN")[code]
        print(
            f"{verdict}|{self.row}|SUMMARY stage={self.stage} status={status} rows={sum(c.values())} "
            f"missing={c['MISSING']} advisory={c['WARN']} deferred={c['INFO']}"
        )
        return code


class Parser(argparse.ArgumentParser):
    error = invalid


def parse_args(argv):
    p = Parser(
        allow_abbrev=False,
        description=__doc__,
        epilog="AWS: before aws CLUSTER REGION, after aws CLUSTER REGION NAMESPACE. Azure: before azure RESOURCE_GROUP CLUSTER, after azure RESOURCE_GROUP CLUSTER NAMESPACE.",
    )
    p.add_argument("stage", choices=["before", "after"])
    p.add_argument("cloud", nargs="?", choices=["aws", "azure"])
    p.add_argument("target", nargs="*", metavar="TARGET")
    for field in (
        "config",
        "rendered",
        "context",
        "namespace",
        "kubeconfig",
        "sso-url",
        "tenant-id",
        "sso-token-file",
        "control-plane-url",
        "jwks-url",
        "workspace-url",
    ):
        p.add_argument("--" + field)
    p.add_argument("--require-sso", action="store_true")
    p.add_argument("--live", action="store_true")
    p.add_argument("--probe", action="store_true")
    p.add_argument("--allow-host", action="append", default=[])
    args = p.parse_args(argv)
    if bool(args.sso_url) != bool(args.tenant_id) or (
        (args.sso_token_file or args.require_sso) and not args.sso_url
    ):
        invalid()
    direct = any(
        [args.control_plane_url, args.jwks_url, args.workspace_url, args.sso_url]
    )
    if args.config or args.rendered:
        if not (args.config and args.rendered) or args.cloud or direct:
            invalid()
        target = (args.context, args.namespace, args.kubeconfig)
        if args.live and (args.stage != "after" or not all(target)):
            invalid()
        if (not args.live and any(target)) or args.probe != bool(args.allow_host):
            invalid()
    else:
        if args.live or args.context or args.namespace or args.kubeconfig or args.probe:
            invalid()
        if args.cloud:
            if len(args.target) != (2 if args.stage == "before" else 3):
                invalid()
            args.cluster, args.location = (
                args.target[:2] if args.cloud == "aws" else args.target[1::-1]
            )
            if args.stage == "after":
                args.namespace = args.target[2]
        elif not direct or args.stage == "after":
            invalid()
        if args.allow_host and args.stage != "after":
            invalid()
    return args


def approved_targets(targets, hosts):
    from probes import approved

    return [(*item, True) for item in targets if approved(item[1], hosts)]


def serving_check(address, checks):
    from urllib.parse import urlsplit

    def authority(value):
        parts = urlsplit(value)
        return parts.hostname, parts.port or 443

    return any(
        code == "B05" and authority(url) == authority(address)
        for code, url, _, _ in checks
    )


def discovery(args, emit):
    from urllib.parse import urlsplit
    import runtime
    from probes import approved, run_probes
    from settings import url
    import target

    explicit = []
    hosts = []
    for field, code, kind in (
        (args.control_plane_url, "B02", "https"),
        (args.workspace_url, "B05", "https"),
        (args.jwks_url, "B03", "jwks"),
    ):
        if field:
            url(field)
            parts = urlsplit(field)
            authority = f"{parts.hostname}:{parts.port or 443}"
            if not approved(field, [authority]) or (
                kind == "jwks" and parts.port not in (None, 443)
            ):
                invalid()
            explicit.append((code, field, kind, True))
            hosts.append(authority)
    selected = []
    if args.cloud:
        bound = target.resolve(
            args.cloud, args.cluster, args.location, args.namespace, emit
        )
        if not bound:
            return
        intent, config = bound
        if args.stage == "before":
            import subprocess

            try:
                info = json.loads(
                    runtime._kubectl(
                        config,
                        "--context",
                        intent["context"],
                        "get",
                        "--raw",
                        "/version",
                    )
                )
                if not isinstance(info, dict) or not info.get("gitVersion"):
                    invalid()
                emit("B01", "PASS", "Kubernetes API reachable on the verified target.")
                emit(
                    "B06",
                    "INFO",
                    "Pre-install scope only. Run after to inspect workspace and component versions.",
                )
            except (OSError, ValueError, subprocess.SubprocessError):
                emit(
                    "B01",
                    "MISSING",
                    "Check Kubernetes API connectivity and cloud login.",
                )
                return
        else:
            import certificate

            targets = runtime.discover(intent, config, emit)
            if targets is None:
                return
            selected = approved_targets(targets, args.allow_host)
            for code, address, kind in targets:
                if code == "B05" and not serving_check(address, selected + explicit):
                    certificate.inspect(
                        intent, config, urlsplit(address).hostname, emit
                    )
            for host in set(args.allow_host):
                if not approved_targets(targets, [host]):
                    emit(
                        "B02",
                        "MISSING",
                        "Requested host did not match a discovered HTTPS destination.",
                    )
            emit(
                "B06",
                "INFO",
                "Discovered state only. Use approved records to establish intended versions and ownership.",
            )
    if args.sso_url:
        from sso import check_sso

        check_sso(
            args.sso_url,
            args.tenant_id,
            args.sso_token_file,
            emit,
            required=args.require_sso,
        )
    else:
        emit(
            "B04",
            "INFO",
            "SSO not requested. Supply --sso-url and --tenant-id for a live check.",
        )
    if selected or explicit:
        run_probes(
            list(dict.fromkeys(explicit + selected)), hosts + args.allow_host, emit
        )
    elif args.cloud:
        emit(
            "B02",
            "INFO",
            "Direct HTTPS not requested. Use explicit endpoint URLs or approved hosts after installation.",
        )


def current(intent, observed, emit):
    now = datetime.now(timezone.utc)
    for doc in (intent, observed):
        if not all(
            isinstance(doc.get(k), str) for k in ("source", "revision", "validUntil")
        ):
            emit(
                "B01",
                "MISSING",
                "Supply source revision and expiry for both independent records.",
            )
            return False
        if datetime.fromisoformat(doc["validUntil"].replace("Z", "+00:00")) <= now:
            emit(
                "B01",
                "MISSING",
                "Refresh expired evidence before comparing the deployment.",
            )
            return False
    if (
        intent["source"] == observed["source"]
        or intent["revision"] != observed["revision"]
    ):
        emit("B01", "MISSING", "Use distinct sources for the same deployment revision.")
        return False
    return True


def run(args, report):
    from settings import compare

    emit = report.emit
    if not args.config:
        return discovery(args, emit)
    if os.path.samefile(args.config, args.rendered):
        invalid()
    intent = load_config(args.config)
    observed = load_config(args.rendered)
    if not current(intent, observed, emit):
        return
    targets = compare(intent, observed, emit)
    if targets is None:
        return
    if args.live:
        from runtime import check_live

        if not check_live(intent, args.kubeconfig, args.context, args.namespace, emit):
            return
    elif args.stage == "after":
        emit(
            "B01",
            "MISSING",
            "Current registration is unverified. Use --live with an approved target.",
        )
    required = intent.get("requiredProbes", [])
    if not isinstance(required, list) or any(
        code not in ("B02", "B03", "B05") for code in required
    ):
        invalid()
    for code in sorted(set(required)):
        if not args.probe or code not in {item[0] for item in targets}:
            emit(
                code,
                "MISSING",
                "Required endpoint unavailable. Supply the public target and explicit probe approval.",
            )
    if args.probe:
        from probes import run_probes

        run_probes(
            [(*item, item[0] in required) for item in targets], args.allow_host, emit
        )
    elif targets:
        emit(
            "B02",
            "INFO",
            "External connectivity untested. Use approved probes for runner reachability.",
        )


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    report = Report("after" if argv[:1] == ["after"] else "before")
    try:
        args = parse_args(argv)
        report = Report(args.stage)
        run(args, report)
    except (ValueError, TypeError, RecursionError, OverflowError):
        report.emit(
            "B01",
            "FAIL",
            "Invalid invocation or input. See --help and the README for supported arguments.",
        )
    except (OSError, ImportError, KeyboardInterrupt):
        report.emit(
            "B01",
            "MISSING",
            "Evidence unavailable. Check file access and required tools, then rerun.",
        )
    return report.finish()


if __name__ == "__main__":
    sys.exit(main())
