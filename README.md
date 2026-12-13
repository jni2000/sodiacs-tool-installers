# sodiacs-tool-installers
cve-bin-tool and emba etc. SODIACS scanning tool installation scripts.

# cve-bin-tool MSSQL shim online installer — v6

Target project:

`$HOME/workspace/software-scanning/cve-bin-tool-sodiacs`

Key behavior:

- Requires Ubuntu >= 22.04 and detects the installed Ubuntu `VERSION_ID`.
- Uses `/usr/bin/python3.12`; it does not alter `/usr/bin/python` or `/usr/bin/python3`.
- If Python 3.12 already exists, it does not require `python3.12-venv` or `python3.12-dev`.
- `python3.12-venv` is attempted only if a missing `.venv` cannot be created with the installed Python.
- Preserves an existing `.venv`.
- Ensures:
  - `.venv/bin/python -> python3.12`
  - `.venv/bin/python3 -> python3.12`
  - `.venv/bin/python3.12 -> /usr/bin/python3.12`
- Python symlink verification compares fully resolved interpreter paths.
- Installs pyodbc from a binary wheel.
- Clones the shim directly to:
  `$PROJECT_DIR/cve_bin_tool_mssql_shim`
- Fresh clone uses:
  `git clone "$REPO_URL" "$SHIM_DIR"`
  with no `--branch main` and no `--single-branch`.
- Creates:
  `/usr/local/bin/cve-bin-tool-mssql`
  pointing directly to the executable in the project `.venv`.
- All pip operations run through `.venv/bin/python`.

Run as the scanner user (not sudo):

```bash
chmod +x install_cve_mssql_shim.sh
./install_cve_mssql_shim.sh --server-ip 192.168.0.94 --port 1433 --username cve_runtime
```

Requires shim v0.3.7 or compatible credential support in the Git checkout. Password is prompted twice without echo. Without options, IP and username are prompted; port defaults to 1433. Existing credential files are replaced, even if subsequent connectivity verification fails. Both databases are checked before success is reported. Files are stored in `~/.config/cve-bin-tool` (0700), with mode 0600. Passwords are plaintext at rest.

TLS certificate verification is enabled by default. For an existing self-signed SQL Server setup, explicitly add `--trust-server-certificate yes` (disables certificate verification).

Legacy `--check-db` with an exported `CVE_MSSQL_CONNECTION_STRING` and no server IP uses that override instead of writing files. Otherwise file mode is used. Remove any old export from shell startup files and run `unset CVE_MSSQL_CONNECTION_STRING` in the calling shell; a child installer cannot unset its parent's environment.

After successful database verification, v6 adds the credential UID export to the installing user's .bashrc (without duplicating the exact line), and installs a root-owned 0440 /etc/sudoers.d/emba-mssql rule scoped to that user. The dedicated file is replaced if present. Run source ~/.bashrc in the calling shell. The UID is not a secret or a trusted authorization identity; the shim must independently validate credential access.

