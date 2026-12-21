"""Explicit local orchestration only. Never source credentials or customer shell files."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
STATUS = ("PASS", "FAIL", "INCOMPLETE")


def valid_report(stage, text, code):
    """Accept one complete, internally consistent backend report only."""
    row = "1.9" if stage == "before" else "2.9"
    lines = text.split("\n")
    if len(lines) < 3 or lines[-1] or not all(line.isprintable() for line in lines):
        return False
    observations, summary = lines[:-2], lines[-2]
    kinds = []
    for line in observations:
        fields = line.split("|")
        if (
            len(fields) != 3
            or fields[1] != row
            or not re.fullmatch(r"B0[1-9] .+", fields[2])
        ):
            return False
        kind = fields[0]
        if kind == "WARN":
            kind = fields[2].split(" ")[1]
            if kind not in ("ADVISORY", "MISSING"):
                return False
        elif kind not in ("PASS", "INFO", "FAIL"):
            return False
        kinds.append(kind)
    expected = 1 if "FAIL" in kinds else 2 if "MISSING" in kinds else 0
    verdict = ("PASS", "FAIL", "WARN")[expected]
    return code == expected and summary == (
        f"{verdict}|{row}|SUMMARY stage={stage} status={STATUS[expected]} rows={len(kinds)} "
        f"missing={kinds.count('MISSING')} advisory={kinds.count('ADVISORY')} deferred={kinds.count('INFO')}"
    )


def record(path, stage, text, code):
    if not valid_report(stage, text, code):
        code = 2
        row = "1.9" if stage == "before" else "2.9"
        text = (
            f"WARN|{row}|B01 MISSING invalid or absent backend report, rerun standalone\n"
            f"WARN|{row}|SUMMARY stage={stage} status=INCOMPLETE rows=1 missing=1 advisory=0 deferred=0\n"
        )
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as stream:
        stream.write(text)
    os.replace(stream.name, path)
    return code


def infra_status(path, part, code):
    if code:
        return code
    try:
        report = path.read_bytes().decode()
    except (OSError, UnicodeError):
        return 2
    if not report.endswith("\n"):
        return 2
    for line in report.splitlines():
        if not re.fullmatch(rf"(PASS|FAIL|WARN|INFO)\|{part}\.\d+\|.+", line):
            return 2
        if line.startswith("FAIL|"):
            return 1
    return 0


def infra_args(intent, part):
    cloud = intent["cloud"]
    args = (
        [intent["cluster"], intent["region"]]
        if cloud == "aws"
        else [intent["resourceGroup"], intent["cluster"]]
    )
    return [
        f"part{part}-{cloud}.sh",
        *args,
        *([intent["namespace"]] if part == 2 else []),
    ]


def child_env(source, kube):
    env = source.copy()
    for key in ("KUBE_SERVER_OK", "ROWS", "ACCT", "SUB", "RESULTS_FILE"):
        env.pop(key, None)
    env.update(KUBECONFIG=str(kube), EGRESS="0", AWS_PAGER="")
    return env


def match(expected, observed):
    if not expected or not observed:
        return 2
    return 0 if expected == observed else 1


def target_status(intent, cloud):
    status = match(intent.get("cloud"), cloud)
    if status:
        return status
    keys = ["account", "cluster", "region", "namespace"]
    if cloud == "azure":
        keys.append("resourceGroup")
    for key in keys:
        value = intent.get(key)
        if not value:
            return 2
        if not isinstance(value, str) or not re.fullmatch(
            r"[a-zA-Z0-9][a-zA-Z0-9_.()-]*", value
        ):
            return 1
    return 0


def cloud_binding(intent, env):
    """Resolve the named cluster in the verified account before any Kubernetes calls."""

    def query(*args):
        result = subprocess.run(
            args,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=True,
            timeout=30,
        )
        return result.stdout.decode().strip()

    cluster, region = intent["cluster"], intent["region"]
    if intent["cloud"] == "aws":
        account = query(
            "aws",
            "sts",
            "get-caller-identity",
            "--region",
            region,
            "--query",
            "Account",
            "--output",
            "text",
        )
        status = match(intent["account"], account)
        if status:
            return status
        endpoint = query(
            "aws",
            "eks",
            "describe-cluster",
            "--region",
            region,
            "--name",
            cluster,
            "--query",
            "cluster.endpoint",
            "--output",
            "text",
        )
        return match(intent["server"].rstrip("/"), endpoint.rstrip("/"))

    subscription = query("az", "account", "show", "--query", "id", "-o", "tsv")
    status = match(intent["account"], subscription)
    if status:
        return status
    env["SUB"] = subscription
    metadata = json.loads(
        query(
            "az",
            "aks",
            "show",
            "-g",
            intent["resourceGroup"],
            "-n",
            cluster,
            "--subscription",
            subscription,
            "-o",
            "json",
            "--query",
            "[location,fqdn,privateFqdn,azurePortalFqdn]",
        )
    )
    return azure_status(intent, metadata)


def azure_status(intent, metadata):
    region = intent["region"]
    if not isinstance(metadata, list) or len(metadata) != 4:
        return 2
    status = match(region, metadata[0])
    hosts = [h.lower() for h in metadata[1:] if isinstance(h, str) and h]
    if status or not hosts:
        return status or 2
    url = urlsplit(intent["server"])
    return 0 if url.hostname in hosts and url.port in (443, None) else 1


def steps(stage):
    return (
        ("bind", "backend", "infra")
        if stage == "after"
        else ("backend", "bind", "infra")
    )


def run_backend(args, kube, directory):
    cmd = [
        sys.executable,
        "-E",
        "-s",
        str(HERE / "backend.py"),
        args.stage,
        "--config",
        args.config,
        "--rendered",
        args.rendered,
    ]
    if args.live:
        cmd.extend(
            [
                "--live",
                "--kubeconfig",
                str(kube),
                "--context",
                args.context,
                "--namespace",
                args.namespace,
            ]
        )
    try:
        result = subprocess.run(cmd, capture_output=True, timeout=180)
        code, output = result.returncode, result.stdout.decode()
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        code, output = 2, ""
    try:
        return record(directory / "backend.results", args.stage, output, code)
    except OSError:
        print(
            "Cannot publish backend results. Check the output directory.",
            file=sys.stderr,
        )
        return 1 if code == 1 else 2


def bind(args, intent, kube, env):
    from runtime import verify_target

    status = target_status(intent, args.cloud)
    if status:
        return status
    with open(args.kubeconfig, "rb") as stream:
        data = stream.read(1024 * 1024 + 1)
    if len(data) > 1024 * 1024:
        return 2
    with kube.open("xb") as out:
        os.fchmod(out.fileno(), 0o600)
        out.write(data)
    outcomes = []
    if not verify_target(
        intent,
        str(kube),
        args.context,
        args.namespace,
        lambda _, kind, msg: outcomes.append(kind),
    ):
        return 1 if "FAIL" in outcomes else 2
    return cloud_binding(intent, env)


def dispatch(intent, part, env, directory):
    name, *argv = infra_args(intent, part)
    script = HERE / name
    if not script.is_file():
        print(
            "Infrastructure script unavailable. Check the installation.",
            file=sys.stderr,
        )
        return 2
    path = directory / "infra.results"
    env["RESULTS_FILE"] = str(path)
    # Existing scripts can print sensitive diagnostics. Keep their own results private.
    result = subprocess.run(
        ["bash", str(script), *argv],
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=600,
    )
    return infra_status(path, part, result.returncode)


def execute(args, directory):
    from backend import load_config

    intent = load_config(args.config)
    if not isinstance(intent, dict):
        return 1
    with tempfile.TemporaryDirectory() as tmp:
        kube = Path(tmp).resolve() / "kubeconfig"
        env = child_env(os.environ, kube)
        for step in steps(args.stage):
            if step == "backend":
                code = run_backend(args, kube, directory)
            elif step == "bind":
                code = bind(args, intent, kube, env)
            else:
                code = dispatch(intent, 2 if args.live else 1, env, directory)
            if code:
                print(f"{step}: stopped (exit {code})", file=sys.stderr)
                return code
    return 0


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ValueError("invalid launcher arguments")


def main(argv=None):
    parser = Parser(allow_abbrev=False)
    parser.add_argument("stage", choices=("before", "after"))
    parser.add_argument("--with-infra", action="store_true", required=True)
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--cloud", choices=("aws", "azure"), required=True)
    for key in (
        "config",
        "rendered",
        "kubeconfig",
        "context",
        "namespace",
        "results-dir",
    ):
        parser.add_argument("--" + key, required=True)
    try:
        args = parser.parse_args(argv)
        if args.live != (args.stage == "after"):
            raise ValueError
        directory = Path(args.results_dir).resolve()
        directory.mkdir(mode=0o700)
        return execute(args, directory)
    except ValueError:
        print("Invalid arguments or input. Check backend.sh --help.", file=sys.stderr)
        return 1
    except (OSError, subprocess.SubprocessError, ImportError):
        print(
            "Incomplete run. Check tools, target access and fresh results directory.",
            file=sys.stderr,
        )
        return 2


if __name__ == "__main__":
    sys.exit(main())
