#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="${HOME}/workspace/software-scanning/cve-bin-tool-sodiacs"
VENV="${HOME}/workspace/software-scanning/venvs/cve-bin-tool"
SHIM_DIR="${PROJECT_DIR}/cve_bin_tool_mssql_shim"
REPO_URL="https://github.com/jni2000/cve_bin_tool_mssql_shim.git"
SYSTEM_LINK="/usr/local/bin/cve-bin-tool-mssql"
CHECK_DB=0

SERVER_IP=""
SERVER_PORT=1433
SQL_USERNAME=""
TRUST_CERT=no
while (( $# )); do
    case "$1" in
        --check-db) CHECK_DB=1; shift ;;
        --server-ip|--port|--username|--trust-server-certificate)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "Missing option value" >&2; exit 1; }
            case "$1" in
                --server-ip) SERVER_IP="$2" ;;
                --port) SERVER_PORT="$2" ;;
                --username) SQL_USERNAME="$2" ;;
                --trust-server-certificate) TRUST_CERT="$2" ;;
            esac
            shift 2 ;;
        *) echo "Unknown option" >&2; exit 1 ;;
    esac
done
export DEBIAN_FRONTEND=noninteractive

log() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

(( EUID != 0 )) || die "Run as the scanner user, not root."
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

if [[ -z "$SERVER_IP" && "$CHECK_DB" == 1 && -n "${CVE_MSSQL_CONNECTION_STRING:-}" ]]; then
    log "Testing existing environment-variable connection"
else
    log "Configuring protected SQL Server credentials"
    [[ -n "$SERVER_IP" ]] || read -r -p "SQL Server IPv4 address: " SERVER_IP </dev/tty
    [[ -n "$SQL_USERNAME" ]] || read -r -p "SQL Server username: " SQL_USERNAME </dev/tty
    "$VENV/bin/python" - "$SERVER_IP" "$SERVER_PORT" "$SQL_USERNAME" "$TRUST_CERT" <<'PY'
import getpass
import ipaddress
import os
import stat
import sys
import tempfile
import warnings
from pathlib import Path
from cve_mssql_compat.credentials import file_connection_string

ip, port, username, trust = sys.argv[1:]
try:
    ip = str(ipaddress.IPv4Address(ip))
    if not port.isascii() or not port.isdecimal() or not 1 <= int(port) <= 65535:
        raise ValueError()
    if not username.strip() or any(c in username for c in '\r\n\x00') or trust not in ('yes', 'no'):
        raise ValueError()
except ValueError:
    sys.exit('Invalid IP, port, username or certificate setting')
warnings.simplefilter('error', getpass.GetPassWarning)
try:
    password = getpass.getpass('SQL Server password: ')
    if password != getpass.getpass('Confirm SQL Server password: '):
        sys.exit('Passwords do not match')
except (getpass.GetPassWarning, OSError, EOFError):
    sys.exit('A secure interactive terminal is required')
if not password or any(c in password for c in '\r\n\x00') or len(password.encode()) > 65536:
    sys.exit('Invalid password')
os.umask(0o077)
directory = Path.home() / '.config' / 'cve-bin-tool'
directory.mkdir(mode=0o700, parents=True, exist_ok=True)
info = directory.lstat()
if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid():
    sys.exit('Unsafe configuration directory')
directory.chmod(0o700)
config = f'[sqlserver]\nserver = {ip},{int(port)}\nusername = {username}\ndriver = ODBC Driver 18 for SQL Server\nencrypt = yes\ntrust_server_certificate = {trust}\npassword_file = mssql.password\n'
for name in ('mssql.conf', 'mssql.password'):
    path = directory / name
    if path.exists() or path.is_symlink():
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
            sys.exit('Unsafe existing credential file')
for name, content in (('mssql.password', password), ('mssql.conf', config)):
    fd, temporary = tempfile.mkstemp(dir=directory)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            stream.write(content)
        os.replace(temporary, directory / name)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
file_connection_string('cvedb')
print('Protected credential files configured (0700 directory, 0600 files).')
PY
    unset CVE_MSSQL_CONNECTION_STRING
fi
log "Testing SQL Server connectivity to cvedb and version_map"
"$VENV/bin/python" - <<'PY'
from cve_mssql_compat import dbapi
for logical, expected in (("cve.db", "cvedb"), ("version_map.db", "version_map")):
    try:
        connection = dbapi.connect(logical, timeout=10)
        try:
            actual = connection.execute("SELECT DB_NAME()").fetchone()[0]
            if actual != expected:
                raise RuntimeError("Unexpected database")
            print(f"{expected}: connected")
        finally:
            connection.close()
    except Exception:
        raise SystemExit(f"Connection verification failed for {expected}; check credentials, routing, network and TLS.") from None
PY
# Preserve the scanner user's credential UID for sudo-based scans.
log "Configuring credential UID for Bash and sudo"
credential_user="$(id -un)"
[[ "$credential_user" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || die "Unsupported sudoers username."
export CVE_MSSQL_CREDENTIAL_UID="$(id -u "${SUDO_USER:-$(id -un)}")"
credential_export='export CVE_MSSQL_CREDENTIAL_UID="$(id -u "${SUDO_USER:-$(id -un)}")"'
# Stage and validate the dedicated rule as root before replacing it.
sudo /bin/sh -c '
    set -eu
    umask 077
    target=/etc/sudoers.d/emba-mssql
    tmp=$(mktemp /etc/sudoers.d/.emba-mssql.XXXXXX)
    trap '\''rm -f "$tmp"'\'' EXIT
    printf '\''Defaults: %s env_keep += "CVE_MSSQL_CREDENTIAL_UID"\n'\'' "$1" > "$tmp"
    chown root:root "$tmp"
    chmod 0440 "$tmp"
    visudo -c -f "$tmp"
    visudo -c
    mv -fT "$tmp" "$target"
    visudo -c
' sh "$credential_user"
if ! grep -Fxq "$credential_export" "$HOME/.bashrc" 2>/dev/null; then
    printf '\n%s\n' "$credential_export" >> "$HOME/.bashrc"
fi
[[ "$(sudo /usr/bin/printenv CVE_MSSQL_CREDENTIAL_UID)" == "$CVE_MSSQL_CREDENTIAL_UID" ]] ||
    die "sudo did not preserve CVE_MSSQL_CREDENTIAL_UID."
log "Credential UID configured; run source ~/.bashrc in your current shell."

log "Installation complete"

