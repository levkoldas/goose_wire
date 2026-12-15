# Development and verification dependencies

For application development, use the [Python-free build](build.md#application-build)
instead. The steps here install the inputs for the locked development build
and verification tools. An existing patched `compiler/` is verified and reused.

Run these commands from the repository root on Linux x86_64. You need Git,
CPython 3.14.10 with `venv` and pip, and network access to GitHub and PyPI.
The [native toolchain lock](../toolchain.lock.json) lists the required version
lines for CMake, Ninja, the C and C++ compilers, Clang, Go, Cargo and Rust.
Install those separately before [building](build.md). The setup script does
not install system tools, compile code or run the downloaded compiler.

## Start from a fresh clone

Check that `python3` is the pinned interpreter, then create a new environment:

```sh
python3 --version
python3 -m venv .venv
.venv/bin/python tools/bootstrap.py
```

The bootstrap script needs only the Python standard library and Git. It reads
[requirements.lock.json](../requirements.lock.json) and installs these local
inputs, which are not part of a goose_wire clone:

| Directory | What setup verifies |
| --- | --- |
| `compiler/` | Upstream Goose at `compiler.base_commit`, with [the compiler patch](../tools/compiler.patch) applied to the working tree. The resulting source digest must match `compiler.patched_tree_sha256`. |
| `fixtures/JSONTestSuite/`, `fixtures/json-schema-suite/`, `fixtures/softfloat/` | Each upstream commit, Git tree, file count and source digest. |
| `goose-v2026.6-linux-x64/` | The [official Goose v2026.6 Linux x64 archive](https://github.com/aardappel/goose/releases/tag/v2026.6) SHA256 before extraction, then the entire extracted inventory, file count, executable permission and `goose` binary SHA256. |

The Git checkouts have detached heads and shallow history. **The compiler is
intentionally dirty.** Do not reset or clean it: the patch includes new files
as well as changes to tracked files. [Provenance](../tools/provenance.py)
hashes the actual tracked and nonignored untracked source files, not just the
commit ID. The release binary bootstraps runtime header generation; it is not
a substitute for the patched compiler.

## Install the locked Python packages

Use the new `.venv` rather than a shared environment. The native build checks
the complete set of installed distributions, including pip. This command reads
the exact versions from the lock and uses the [pinned msgspec wheel](../bench/reference/msgspec.lock.json)
with its SHA256. The other Python pins specify versions, not archive hashes.

```sh
.venv/bin/python - <<'PY'
import json
from pathlib import Path
import subprocess
import sys

versions = json.loads(Path('requirements.lock.json').read_text())['python']['distributions']
wheel = json.loads(Path('bench/reference/msgspec.lock.json').read_text())['distribution']
packages = [f'{name}=={version}' for name, version in versions.items() if name != 'msgspec']
packages.append(wheel['url'] + '#sha256=' + wheel['sha256'])
subprocess.run([sys.executable, '-m', 'pip', 'install', '--no-deps', *packages], check=True)
PY
.venv/bin/python -m pip check
```

Continue with the [development build](build.md#build-and-generate). Bootstrapping does not populate
Cargo, Go or benchmark reference caches.

## Verify or resume

For an offline check of just the five installed inputs, run:

```sh
.venv/bin/python tools/bootstrap.py --check
```

Setup verifies existing directories in place. It never fetches into them,
applies a second patch or discards local changes. Each missing dependency is
prepared in a temporary directory beside its destination and moved into place
only after verification. If setup stops, previously verified inputs can stay
in place. Rerun without `--check` to install any missing inputs.

If an existing checkout differs from the lock, inspect and preserve your work
first. Move the entire mismatched directory aside, including its `.git`
metadata, then rerun setup to reconstruct it. A plain upstream compiler
checkout at the correct commit still lacks the patch. For offline transfer,
copy the complete verified directories, including Git metadata, untracked
compiler files and executable permissions, and run `--check` on the receiving
machine.
