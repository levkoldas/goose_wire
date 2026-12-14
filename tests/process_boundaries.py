#!/usr/bin/env python3
"""Prove library-limit, native-runtime, and application-deadline boundaries.

Usage: python3 tests/process_boundaries.py compiler/build/reproducible/goose
Linux x86_64 only, with Python's resource module and a native C compiler. Other
platforms produce an explicit unsupported report and exit 77, never a passing
claim. Builds use the selected Goose compiler's documented --stack-reserve,
--standalone, --stdlib and --cc options. No runtime injection controls are used.

Only fixture children receive RLIMIT_AS=1 GiB, RLIMIT_CPU=5/6 seconds and
RLIMIT_CORE=0. These are process ceilings, not measured allocation or RSS. The
small executable reserves 1 MiB usable plus the runtime's 1 MiB guard per data
stack; the roomy control uses 4 MiB usable plus that guard. Linux mmap uses
MAP_NORESERVE and may halve refused reservations down to 1 MiB, so RLIMIT_AS is
NOT treated as a physical-memory limit or as the expected failure mechanism.
The expected native failure is real token-array growth through the 1 MiB guard.
The identical 80,001-byte input succeeds with a 4 MiB reservation. Its 40,001
32-byte tokens alone need 1,280,032 payload bytes; source spans and other live
storage are additional. No machine-wide pressure or host configuration changes
are needed. The report captures compiler stack counts and all commands and
complete controlled environments; compiler memory is not limited by this test.

Builds have a 180-second deadline each; ordinary runs have a 5-second deadline.
The application callback sleeps for 30 seconds, but the host kills its child
250 ms after observing flushed callback-entry evidence. A timeout alone NEVER
passes: entry, no published outcome, host action, and SIGKILL status are required.
This handwritten codec exercises the public owned-outcome conversion extension;
it does not claim evidence for generated conversion code or OS-wide OOM.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import selectors
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
ADDRESS_LIMIT = 1024 * 1024 * 1024
CPU_LIMIT = (5, 6)
BUILD_SECONDS = 180
RUN_SECONDS = 5
CALLBACK_SECONDS = 0.250


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def capture_streams(row, stdout, stderr):
    # Base64 is authoritative even when a tool prints non-UTF-8 diagnostics.
    row.update(stdout=stdout.decode("utf-8", errors="replace"),
               stderr=stderr.decode("utf-8", errors="replace"),
               stdout_base64=base64.b64encode(stdout).decode("ascii"),
               stderr_base64=base64.b64encode(stderr).decode("ascii"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--cc", default="cc", help="native C compiler executable, not shell flags")
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/process-boundaries.json")
    args = parser.parse_args()
    report = {"status": "running", "platform": platform.platform(), "commands": [],
              "cases": [], "scope": "native process boundaries, not host-wide OOM or generated conversion coverage",
              "requirements": {"platform": "Linux x86_64", "python_module": "resource",
                               "child_address_space_bytes": ADDRESS_LIMIT,
                               "child_cpu_seconds": list(CPU_LIMIT), "child_core_bytes": 0,
                               "small_stack_reserve_bytes": 1048576, "roomy_stack_reserve_bytes": 4194304,
                               "guard_bytes_per_stack": 1048576,
                               "large_input_bytes": 80001, "large_token_payload_bytes": 1280032,
                               "memory_measurement": "No RSS or physical-commit measurement claimed; compiler unconstrained",
                               "build_deadline_seconds_each": BUILD_SECONDS,
                               "ordinary_deadline_seconds_each": RUN_SECONDS,
                               "callback_host_deadline_seconds_after_entry": CALLBACK_SECONDS}}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    try:
        if sys.platform != "linux" or platform.machine() != "x86_64":
            report.update(status="unsupported", reason="requires Linux x86_64; no equivalent boundary proof asserted")
            raise SystemExit(77)
        try:
            import resource
        except ImportError:
            report.update(status="unsupported", reason="Python resource module unavailable")
            raise SystemExit(77)
        required_limits = [(resource.RLIMIT_AS, ADDRESS_LIMIT), (resource.RLIMIT_CPU, CPU_LIMIT[1])]
        for kind, desired in required_limits:
            soft, hard = resource.getrlimit(kind)
            if hard != resource.RLIM_INFINITY and hard < desired:
                report.update(status="unsupported", reason=f"inherited hard resource limit {kind}={hard} is below required {desired}")
                raise SystemExit(77)
        compiler = args.compiler.resolve(strict=True)
        cc = shutil.which(args.cc)
        require(cc is not None, "native C compiler executable not found: " + args.cc)
        report["compiler"] = {"path": str(compiler), "sha256": hashlib.sha256(compiler.read_bytes()).hexdigest()}
        fixture = ROOT / "tests/process_boundary/main.goose"
        report["fixture_sha256"] = hashlib.sha256(fixture.read_bytes()).hexdigest()

        def child_limits():
            resource.setrlimit(resource.RLIMIT_AS, (ADDRESS_LIMIT, ADDRESS_LIMIT))
            resource.setrlimit(resource.RLIMIT_CPU, CPU_LIMIT)
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

        with tempfile.TemporaryDirectory(prefix="goose_wire-process-boundaries-") as temporary:
            work = Path(temporary)
            environment = {"PATH": os.environ.get("PATH", os.defpath), "HOME": str(work),
                           "GOOSE_HOME": str(work / "goose-home"), "LC_ALL": "C", "NO_COLOR": "1"}

            def run(label, command, *, native=False, callback=False, timeout=RUN_SECONDS):
                command = [str(item) for item in command]
                row = {"label": label, "argv": command, "cwd": str(ROOT),
                       "environment": dict(environment), "timeout_seconds": timeout,
                       "limits": {"RLIMIT_AS": [ADDRESS_LIMIT, ADDRESS_LIMIT],
                                  "RLIMIT_CPU": list(CPU_LIMIT), "RLIMIT_CORE": [0, 0]} if native else {},
                       "host_action": "none", "timeout": False}
                report["commands"].append(row)
                started = time.monotonic()
                process = subprocess.Popen(command, cwd=ROOT, env=environment,
                                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                           start_new_session=True, preexec_fn=child_limits if native else None)
                prefix = b""
                stdout = stderr = None
                try:
                    if callback:
                        # Read only stdout until entry. Fixture stderr is silent and
                        # bounded; communicate drains both pipes after this handshake.
                        with selectors.DefaultSelector() as selector:
                            selector.register(process.stdout, selectors.EVENT_READ)
                            until = time.monotonic() + RUN_SECONDS
                            while not re.search(rb"^CALLBACK entered conversions=1 work=\d+ scratch=\d+ result=0\n", prefix, re.M):
                                remaining = until - time.monotonic()
                                require(remaining > 0, "callback entry not observed before startup deadline")
                                events = selector.select(remaining)
                                require(bool(events), "callback entry not observed before startup deadline")
                                chunk = os.read(process.stdout.fileno(), 4096)
                                require(bool(chunk), "child exited before callback entry")
                                prefix += chunk
                                require(len(prefix) <= 4096, "unexpected output before callback entry")
                        row["callback_entry_observed"] = True
                        row["callback_entry_seconds"] = time.monotonic() - started
                        try:
                            stdout, stderr = process.communicate(timeout=CALLBACK_SECONDS)
                        except subprocess.TimeoutExpired:
                            row["timeout"] = True
                            row["host_action"] = "SIGKILL own child process group after callback deadline"
                            os.killpg(process.pid, signal.SIGKILL)
                            stdout, stderr = process.communicate(timeout=RUN_SECONDS)
                        else:
                            raise AssertionError("blocking callback completed before host deadline")
                    else:
                        stdout, stderr = process.communicate(timeout=timeout)
                except BaseException as error:
                    # Never leave a child behind, including assertion or interrupt.
                    if process.poll() is None:
                        row["host_action"] = "SIGKILL cleanup after failed case"
                        os.killpg(process.pid, signal.SIGKILL)
                    if stdout is None:
                        stdout, stderr = process.communicate(timeout=RUN_SECONDS)
                    capture_streams(row, prefix + stdout, stderr)
                    row.update(returncode=process.returncode, elapsed_seconds=time.monotonic() - started,
                               timeout=row["timeout"] or isinstance(error, subprocess.TimeoutExpired),
                               failure=f"{type(error).__name__}: {error}")
                    raise
                capture_streams(row, prefix + stdout, stderr)
                row.update(returncode=process.returncode, elapsed_seconds=time.monotonic() - started)
                return row

            version = run("compiler-version", [compiler, "version"])
            require(version["returncode"] == 0, "compiler version command failed")
            small = work / "small"
            roomy = work / "roomy"
            for name, executable, reserve in [("small", small, "1M"), ("roomy", roomy, "4M")]:
                built = run("build-" + name,
                            [compiler, "build", fixture, "--offline", "--standalone", "--stdlib", ROOT / "compiler/stdlib",
                             "--cc", cc, "--stack-reserve", reserve, "--stacks", "-o", executable], timeout=BUILD_SECONDS)
                require(built["returncode"] == 0, name + " fixture build failed")
                require(executable.is_file(), "compiler did not produce " + name + " executable")
            inputs = {"small": b"[" + b",".join([b"0"] * 8) + b"]",
                      "large": b"[" + b",".join([b"0"] * 40000) + b"]", "scalar": b"7"}
            paths = {}
            for name, data in inputs.items():
                paths[name] = work / (name + ".json")
                paths[name].write_bytes(data)
            report["inputs"] = {name: {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
                                for name, data in inputs.items()}

            def ordinary(label, executable, mode, input_name, expected):
                row = run(label, [executable, mode, paths[input_name]], native=True)
                require(row["returncode"] == 0 and not row["timeout"], label + " must finish normally")
                require(row["stdout"] == expected and row["stderr"] == "", label + " unexpected outcome/diagnostic")
                report["cases"].append({"id": label, "status": "passed", "boundary": "owned result returned"})

            ordinary("small-control", small, "control", "small", "BEGIN\nOUTCOME Value count=8\nEND\n")
            ordinary("large-control", roomy, "roomy-control", "large", "BEGIN\nOUTCOME Value count=40000\nEND\n")
            ordinary("library-budget", small, "budget", "large",
                     "BEGIN\nOUTCOME Error LimitExceeded owned=1 decode_calls=0 retained=0\nEND\n")
            row = run("runtime-exhaustion", [small, "runtime", paths["large"]], native=True)
            require(row["returncode"] == 1 and not row["timeout"], "runtime exhaustion must exit 1 without host timeout")
            require(row["host_action"] == "none", "runtime failure must not be synthesized by host kill")
            require(row["stdout"] == "BEGIN\n", "runtime failure must publish neither Value nor recoverable Error/END")
            require(row["stderr"].startswith("goose runtime error: data stack overflow: a value on main's data stacks grew past the 1 MB reserved for it"),
                    "expected real data-stack overflow diagnostic at configured reservation")
            require("--stack-reserve" in row["stderr"] and "LimitExceeded" not in row["stderr"],
                    "runtime diagnostic must not impersonate library budget error")
            report["cases"].append({"id": "runtime-exhaustion", "status": "passed", "boundary": "process exited; BEGIN only, no outcome"})
            row = run("callback-control", [small, "callback-control", paths["scalar"]], native=True)
            require(row["returncode"] == 0 and row["stderr"] == "", "normal conversion must finish")
            require(re.fullmatch(r"BEGIN\nCALLBACK entered conversions=1 work=\d+ scratch=\d+ result=0\nCALLBACK returned ledger_unchanged=1\nOUTCOME Value positive=7\nEND\n", row["stdout"]),
                    "normal callback outcome/ledger evidence missing")
            report["cases"].append({"id": "callback-control", "status": "passed", "boundary": "callback returns; typed value published once"})
            row = run("callback-deadline", [small, "callback-deadline", paths["scalar"]], native=True, callback=True)
            require(row["callback_entry_observed"] and row["timeout"], "host deadline must follow observed callback entry")
            require(row["returncode"] == -signal.SIGKILL and row["host_action"].startswith("SIGKILL own child"),
                    "host isolation must produce explicit SIGKILL process status")
            require(re.fullmatch(r"BEGIN\nCALLBACK entered conversions=1 work=\d+ scratch=\d+ result=0\n", row["stdout"]) and row["stderr"] == "",
                    "deadline child must expose callback-entry prefix only, no partial typed result or Error")
            report["cases"].append({"id": "callback-deadline", "status": "passed", "boundary": "host killed entered callback; prefix only, no outcome"})
        report["status"] = "passed"
    except BaseException as error:
        if report["status"] != "unsupported":
            report.update(status="failed", failure=f"{type(error).__name__}: {error}")
        raise
    finally:
        args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(f"{len(report['cases'])} process boundary cases passed; {args.output}")


if __name__ == "__main__":
    main()
