#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="${HOME}/workspace/software-scanning/cve-bin-tool-sodiacs"
VENV="$HOME/workspace/software-scanning/venvs/cve-bin-tool"
SHIM_DIR="${PROJECT_DIR}/cve_bin_tool_mssql_shim"
REPO_URL="https://github.com/jni2000/cve_bin_tool_mssql_shim.git"
SYSTEM_LINK="/usr/local/bin/cve-bin-tool-mssql"
CHECK_DB=0

[[ "${1:-}" == "--check-db" ]] && CHECK_DB=1
export DEBIAN_FRONTEND=noninteractive

log() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[[ -r /etc/os-release ]] || die "/etc/os-release not found."
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "Ubuntu is required (detected ${ID:-unknown})."
UBUNTU_VERSION="${VERSION_ID:-}"
dpkg --compare-versions "$UBUNTU_VERSION" ge "22.04" ||
    die "Ubuntu >= 22.04 is required; detected ${UBUNTU_VERSION}."

log "Detected Ubuntu ${UBUNTU_VERSION} (${VERSION_CODENAME:-unknown})"

sudo -v
sudo apt-get update

log "Installing/verifying native ODBC and Git dependencies"
sudo apt-get install -y \
    ca-certificates curl gnupg git \
    unixodbc unixodbc-dev odbcinst

# Use the explicit Python 3.12 interpreter. Do not change /usr/bin/python or
# /usr/bin/python3.
if [[ ! -x /usr/bin/python3.12 ]]; then
    log "/usr/bin/python3.12 is missing; attempting installation"
    apt-cache show python3.12 >/dev/null 2>&1 ||
        die "python3.12 is unavailable from the configured APT repositories."
    sudo apt-get install -y python3.12
else
    log "Using existing $(/usr/bin/python3.12 --version 2>&1)"
fi

/usr/bin/python3.12 -c \
    'import sys; assert sys.version_info[:2] == (3, 12)' ||
    die "/usr/bin/python3.12 is not Python 3.12."

# Add Microsoft's package feed only when ODBC Driver 18 is not registered.
if ! odbcinst -q -d 2>/dev/null | grep -Fqx '[ODBC Driver 18 for SQL Server]'; then
    log "Adding Microsoft package repository for Ubuntu ${UBUNTU_VERSION}"
    tmpdeb="$(mktemp)"
    trap 'rm -f "${tmpdeb:-}"' EXIT
    curl -fsSL \
        "https://packages.microsoft.com/config/ubuntu/${UBUNTU_VERSION}/packages-microsoft-prod.deb" \
        -o "$tmpdeb" ||
        die "Microsoft repository package unavailable for Ubuntu ${UBUNTU_VERSION}."
    sudo dpkg -i "$tmpdeb"
    rm -f "$tmpdeb"
    sudo apt-get update
fi

log "Installing/verifying Microsoft ODBC Driver 18 and mssql-tools18"
sudo env ACCEPT_EULA=Y apt-get install -y msodbcsql18 mssql-tools18

odbcinst -q -d 2>/dev/null | grep -Fqx '[ODBC Driver 18 for SQL Server]' ||
    die "ODBC Driver 18 registration was not found."

mkdir -p "$PROJECT_DIR"

if [[ ! -d "$VENV" ]]; then
    log "Creating project virtual environment $VENV"

    if ! /usr/bin/python3.12 -m venv "$VENV"; then
        log "Python 3.12 venv support is missing; checking for python3.12-venv"
        rm -rf "$VENV"

        if apt-cache show python3.12-venv >/dev/null 2>&1; then
            sudo apt-get install -y python3.12-venv
            /usr/bin/python3.12 -m venv "$VENV" ||
                die "Unable to create $VENV after installing python3.12-venv."
        else
            die "Unable to create a Python 3.12 venv and python3.12-venv is not available from the configured APT repositories."
        fi
    fi
else
    log "Preserving existing virtual environment $VENV"
    mkdir -p "$VENV/bin"
fi

log "Ensuring project Python symlinks"
ln -sfn /usr/bin/python3.12 "$VENV/bin/python3.12"
ln -sfn python3.12 "$VENV/bin/python3"
ln -sfn python3.12 "$VENV/bin/python"

# Compare fully resolved paths. /usr/bin/python3.12 may itself be a symlink
# (for example, to /usr/local/bin/python3.12).
EXPECTED_PYTHON="$(readlink -f /usr/bin/python3.12 || true)"
ACTUAL_PYTHON="$(readlink -f "$VENV/bin/python" || true)"

[[ -n "$EXPECTED_PYTHON" ]] ||
    die "Unable to resolve /usr/bin/python3.12."
[[ -n "$ACTUAL_PYTHON" ]] ||
    die "Unable to resolve $VENV/bin/python."
[[ "$ACTUAL_PYTHON" == "$EXPECTED_PYTHON" ]] ||
    die "Python symlink verification failed: expected ${EXPECTED_PYTHON}, got ${ACTUAL_PYTHON}."

"$VENV/bin/python" -c '
import sys
assert sys.version_info[:2] == (3, 12)
print("Project Python:", sys.executable, sys.version.split()[0])
'

log "Installing/upgrading Python packaging dependencies inside the project venv only"
"$VENV/bin/python" -m ensurepip --upgrade
"$VENV/bin/python" -m pip install --upgrade 'pip>=22.2' 'setuptools>=68' wheel
"$VENV/bin/python" -m pip install --upgrade --only-binary=:all: 'pyodbc>=5.0'

log "Cloning/updating cve-bin-tool MSSQL compatibility shim"
if [[ -d "$SHIM_DIR/.git" ]]; then
    git -C "$SHIM_DIR" fetch --prune origin
    CURRENT_BRANCH="$(git -C "$SHIM_DIR" symbolic-ref --quiet --short HEAD || true)"
    if [[ -n "$CURRENT_BRANCH" ]]; then
        git -C "$SHIM_DIR" pull --ff-only
    else
        log "Existing shim checkout has detached HEAD; fetched origin but did not change checkout."
    fi
elif [[ -e "$SHIM_DIR" ]]; then
    die "$SHIM_DIR exists but is not a Git checkout. Move/remove it and rerun."
else
    git clone "$REPO_URL" "$SHIM_DIR"
fi

log "Installing shim from repository root into the project venv"
"$VENV/bin/python" -m pip install --no-deps --editable "$SHIM_DIR"

SHIM_EXECUTABLE="$VENV/bin/cve-bin-tool-mssql"
[[ -x "$SHIM_EXECUTABLE" ]] ||
    die "Shim executable was not created: $SHIM_EXECUTABLE"

log "Creating system-wide cve-bin-tool-mssql command"
sudo ln -sfn "$SHIM_EXECUTABLE" "$SYSTEM_LINK"

# Here we intentionally verify the direct symlink target, not the fully
# resolved executable path.
SYSTEM_LINK_TARGET="$(readlink "$SYSTEM_LINK" || true)"
[[ "$SYSTEM_LINK_TARGET" == "$SHIM_EXECUTABLE" ]] ||
    die "System-wide symlink verification failed: expected ${SHIM_EXECUTABLE}, got ${SYSTEM_LINK_TARGET:-<unresolved>}."

log "Verification"
"$VENV/bin/python" -m pip show cve-mssql-compat
"$SHIM_EXECUTABLE" --shim-version

printf 'python -> %s\n' "$(readlink "$VENV/bin/python")"
printf 'python3 -> %s\n' "$(readlink "$VENV/bin/python3")"
printf 'python3.12 -> %s\n' "$(readlink "$VENV/bin/python3.12")"
printf '%s -> %s\n' "$SYSTEM_LINK" "$(readlink "$SYSTEM_LINK")"

odbcinst -q -d

if (( CHECK_DB )); then
    [[ -n "${CVE_MSSQL_CONNECTION_STRING:-}" ]] ||
        die "--check-db requires CVE_MSSQL_CONNECTION_STRING to be exported."

    log "Testing SQL Server connectivity to cvedb and version_map"
    "$VENV/bin/python" - <<'PY'
import os
import pyodbc

base = os.environ["CVE_MSSQL_CONNECTION_STRING"]

def with_database(connection_string, database):
    parts = [
        p for p in connection_string.split(";")
        if p.strip()
        and p.split("=", 1)[0].strip().lower()
        not in {"database", "initial catalog"}
    ]
    return ";".join(parts) + f";DATABASE={database};"

for database in ("cvedb", "version_map"):
    with pyodbc.connect(with_database(base, database), timeout=10) as connection:
        cursor = connection.cursor()
        cursor.execute("SELECT DB_NAME()")
        print(f"{database}: connected as {cursor.fetchone()[0]}")
PY
fi

log "Installation complete"

