#!/usr/bin/env bash
# Licensed to the .NET Foundation under one or more agreements.
# The .NET Foundation licenses this file to you under the MIT license.

# Prepares a Linux x64 host for BuildXL's eBPF sandbox. It checks the kernel and library prerequisites, mounts bpffs,
# downloads the BuildXL package pinned by buildxl-package.json (or --version/--sha256), verifies its SHA-256 and
# extracts it into a root-owned directory outside the checkout. Only bxl-ebpf-runner receives capabilities, so files
# the build can rewrite are never trusted with them. Pass the directory to buildxl.ps1 as -ToolsDirectory (or set
# ARCADE_BUILDXL_TOOLS_DIRECTORY). Requires non-interactive sudo, setcap, curl and python3.
#
# Usage: initialize-linux-sandbox.sh [--tools-directory <dir>] [--version <version> --sha256 <hash>]
# Exit codes: 0 when the sandbox is ready; 1 when a prerequisite is missing or provisioning failed.

set -euo pipefail

scriptroot="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$scriptroot/../pipeline-logging-functions.sh"
ci=false
if [[ "${TF_BUILD:-}" == 'True' ]]; then
  ci=true
fi

fail() {
  Write-PipelineTelemetryError -category 'Build' "BuildXL Linux sandbox: $1"
  exit 1
}

tools_root='/opt/arcade-buildxl'
version=''
sha256=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tools-directory) tools_root="$2"; shift 2 ;;
    --version) version="$2"; shift 2 ;;
    --sha256) sha256="$2"; shift 2 ;;
    *) fail "unknown argument: $1" ;;
  esac
done

if [[ ( -n "$version" && -z "$sha256" ) || ( -z "$version" && -n "$sha256" ) ]]; then
  fail '--version and --sha256 must be specified together.'
fi

[[ "$(uname -s)" == 'Linux' && "$(uname -m)" == 'x86_64' ]] || fail 'requires Linux x64.'
command -v python3 >/dev/null || fail 'python3 is required.'
command -v curl >/dev/null || fail 'curl is required.'
command -v setcap >/dev/null || fail 'setcap is required (libcap2-bin).'
sudo -n true 2>/dev/null || fail 'non-interactive sudo is required to provision the sandbox runner.'

if [[ -z "$version" ]]; then
  read -r version sha256 feed < <(python3 - "$scriptroot/buildxl-package.json" <<'PY'
import json, sys
pin = json.load(open(sys.argv[1]))
print(pin['version'], pin['sha256']['linux-x64'], pin['feed'])
PY
)
else
  feed=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["feed"])' "$scriptroot/buildxl-package.json")
fi

[[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.-]*$ ]] || fail "invalid BuildXL version '$version'."
[[ "$sha256" =~ ^[0-9A-Fa-f]{64}$ ]] || fail 'invalid SHA-256 hash.'
sha256=$(tr '[:upper:]' '[:lower:]' <<< "$sha256")

kernel=$(uname -r)
echo "Kernel: $kernel"
major=${kernel%%.*}; rest=${kernel#*.}; minor=${rest%%[!0-9]*}
if (( major < 6 || (major == 6 && minor < 6) )); then
  fail "the eBPF sandbox needs kernel 6.6 or later, found $kernel."
fi

linker_cache=$(ldconfig -p 2>/dev/null || /sbin/ldconfig -p) || fail 'could not query the dynamic linker cache.'
for library in libelf.so.1 libz.so.1 libnuma.so.1; do
  awk -v library="$library" '$1 == library { found = 1 } END { exit !found }' <<< "$linker_cache" ||
    fail "missing $library (libelf1, zlib1g and libnuma1 are required)."
done

if ! mountpoint -q /sys/fs/bpf; then
  sudo -n mount -t bpf bpf /sys/fs/bpf || fail 'cannot mount bpffs at /sys/fs/bpf.'
fi

tools="$tools_root/$version"
package="$tools/microsoft.buildxl.linux-x64.$version.nupkg"
runner="$tools/deployment/bxl-ebpf-runner"
if [[ -f "$package" ]] && echo "$sha256  $package" | sha256sum -c --status - && [[ -x "$runner" ]] &&
  getcap "$runner" | grep -q 'cap_sys_admin'; then
  echo "BuildXL $version sandbox is already provisioned in $tools."
  exit 0
fi

download=$(mktemp)
trap 'rm -f "$download"' EXIT
base=$(curl -fsSL "$feed" | python3 -c 'import json,sys; r=[x["@id"] for x in json.load(sys.stdin)["resources"] if x["@type"]=="PackageBaseAddress/3.0.0"]; assert len(r)==1; print(r[0])') ||
  fail 'cannot resolve the BuildXL feed.'
curl -fsSL --retry 3 -o "$download" "${base}microsoft.buildxl.linux-x64/$version/microsoft.buildxl.linux-x64.$version.nupkg" ||
  fail "cannot download BuildXL $version."
echo "$sha256  $download" | sha256sum -c --status - || fail 'downloaded BuildXL package failed SHA-256 verification.'

sudo -n install -d -o root -g root -m 755 "$tools_root"
sudo -n rm -rf "$tools"
sudo -n install -d -o root -g root -m 755 "$tools"
sudo -n install -o root -g root -m 644 "$download" "$package"
echo "$sha256  $package" | sha256sum -c --status - || fail 'installed BuildXL package failed SHA-256 verification.'

# Extract as root from the verified copy. NuGet packages carry no Unix modes, so only BuildXL's own entry points and
# sandbox helpers become executable.
sudo -n python3 - "$package" "$tools/deployment" <<'PY'
import os, sys, zipfile
package, target = sys.argv[1], sys.argv[2]
executables = {'bxl', 'bxl-env', 'bxl-ebpf-runner', 'ptracerunner', 'SandboxedProcessExecutor', 'AdoBuildRunner'}
with zipfile.ZipFile(package) as archive:
    archive.extractall(target)
for root, _, files in os.walk(target):
    for name in files:
        os.chmod(os.path.join(root, name), 0o755 if name in executables else 0o644)
    os.chmod(root, 0o755)
PY

sudo -n setcap cap_sys_admin,cap_bpf,cap_sys_ptrace+ep "$runner" || fail 'cannot grant capabilities to bxl-ebpf-runner.'
getcap "$runner"
echo "BuildXL $version sandbox provisioned in $tools."
