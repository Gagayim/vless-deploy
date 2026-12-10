# Deployment recovery and verification

## Usage (Ubuntu 22.04 / 24.04, systemd)

```bash
sudo bash deploy.sh                    # fresh install or verify/repair managed node
sudo bash deploy.sh 8.8.8.8 8443 my-node # example only: replace IP with your server's real public IPv4
sudo bash deploy.sh --recover-only      # recover unfinished transaction without deploying
sudo bash deploy.sh --adopt-legacy      # only for a verified interrupted old deployment
sudo ENABLE_BBR=1 bash deploy.sh        # explicit opt-in; affects host-wide networking
```

Existing healthy installations retain their exact server config, UUID, REALITY private/public key, short ID, client profile and running service. Existing IP/port/name arguments must match. A missing generated client profile can be reconstructed from the existing server config and remaining profile. If both profiles are lost, the node label defaults to the original public IP unless supplied; connection credentials are unchanged. Customized configs or profiles, unknown services, conflicting ports, unsafe symlinks/permissions and unknown service accounts are refused, not overwritten. Legacy adoption is not a force-uninstall flag: only an inactive package installation with the verified original config or unmodified dpkg default is eligible; an intact original managed running node is recognized without the flag. If the private key is missing or the original config is truncated, recover the backup manually; do not generate replacement keys silently. A root-owned or otherwise mismatched legacy data directory is not automatically taken over.

Fresh installs fetch the signed official APT package into a temporary repository/cache, extract its binary without executing package maintainer scripts, then manage `/usr/local/lib/eisa-singbox/sing-box` via `sing-box.service`. Already-installed recognized legacy nodes continue to use their package-managed binary. The standalone binary is not upgraded by normal re-runs or system APT upgrades; plan/test explicit future upgrades. Host dependency installations, the verified locked service account/group, and any service-owned data directory are intentionally retained after failures to avoid unrelated package removals or orphaning UID-owned data. No firewall rules, SSH service or unrelated services are altered. BBR is off by default and existing BBR configuration is untouched; opt-in BBR changes made during a failed transaction are restored, but a loaded kernel module is not unloaded.

## Transaction and credential storage

- `/var/lib/eisa-vless-deploy/` (root, 0700): lock, account provenance, managed marker, pending journal and backups. `pending` records write intent before publication; on ordinary errors and INT/TERM/HUP, EXIT attempts rollback. After SIGKILL/reboot, next invocation first recovers; a committed journal is archived, never undone. Recovery rolls back and safely replays, rather than skipping unchecked stages. If rollback itself fails, keep `pending` and rerun `--recover-only` after fixing the reported cause. Do not delete it to bypass recovery.
- `/var/lib/eisa-vless-deploy/backups/*/transaction/files/`: original pre-change server config, client files, unit/drop-in and BBR file where present (not the unchanged binary). Backup root is private; archives contain secrets and must not be uploaded or copied to public logs. Keep a separate encrypted off-host backup and periodically prune obsolete archives manually after verification. Successful no-change reruns need not create a new archive.
- `/etc/sing-box/config.json` (root:dedicated group, 0640), `/root/eisa-node/` (0700), `vless.txt` and `clash-verge.yaml` (0600). Do not paste into GitHub issues or CI logs. Script prints paths, not credentials. Retrieve via a private SSH/SFTP session. Example (only in a private terminal): `sudo cat /root/eisa-node/vless.txt`.
- No parallel manual edits to service/config or systemctl operations during deployment/recovery. The script lock excludes other script instances, not administrators. Unexpected file contents during rollback block restoration rather than overwrite a foreign edit. Local health checks validate config, service state, stable MainPID and ownership of the listening TCP socket; they do not prove end-to-end authenticated connections.

## Automated isolated tests

```bash
bash -n deploy.sh
bash -n tests/test-deploy.sh
# In a disposable root container or VM; no real service commands are called:
sudo bash tests/test-deploy.sh
```

The test script sources functions without running main, overrides all managed file paths with a temporary directory, mocks systemctl/ss/sleep and generates synthetic X25519 credentials. It checks byte/mode restoration, unrelated file retention, interrupted transaction recovery, failed rollback retry, committed transaction handling, active-service preservation, exact stable PID/listener checks, and credential-preserving reconstruction/mismatch refusal. These seven groups passed in the isolated development container. No real package download, boot or external connection was exercised there.

## Integration / failure-injection matrix (not yet executed)

Run on fresh disposable **systemd VMs** for both Ubuntu 22.04 and 24.04, using VM snapshots and a non-production node. Never inject faults into a live server. Take baseline `systemctl is-active sing-box`, `systemctl is-enabled sing-box`, port ownership, relevant file hashes/modes, UID/GID and sysctl values; compare after each scenario. For stage-specific faults, use a temporary test-only copy of `deploy.sh` and insert `false`, `kill -TERM $$`, or `kill -KILL $$` at the indicated boundary. Do not commit fault hooks to the deploy script. For crash tests verify no descendant deployment process remains before retrying. Restore the VM snapshot between scenarios.

| ID | Scenario / injection | Expected outcome |
|---|---|---|
| 01 | Fresh normal deployment; both OS versions; explicit real public IP and auto-detection | Candidate passes sing-box check; service active, enabled, stable MainPID owns requested port; mode 0640/0600; actual Shadowrocket and Clash Verge authenticated traffic works. |
| 02 | Run again with same or omitted arguments, including custom port | Hashes, PID, start timestamp and client credentials unchanged; no new binary download. |
| 03 | Re-run with different port/IP/name | Nonzero exit; old service, config and profiles unchanged. |
| 04 | Block network/DNS during APT metadata/key/package download; corrupt or unsigned package | No service or managed credentials published; restore connectivity and rerun. |
| 05 | Inject `false` immediately after `ensure_account` or between groupadd/useradd | Owned locked account/group can be safely reused; no unwanted user deletion; retry succeeds. |
| 06 | Inject failure after publishing binary/unit/config, before start | New managed files removed or backed-up files restored; no unexpected unit active. |
| 07 | Port occupied by unrelated process before run or immediately before start | Existing listener survives; no kill/port takeover; rollback removes only changed managed resources. |
| 08 | Make service fail `start`, crash repeatedly, or bind the wrong socket | No successful commit; local health check fails; rollback restores original state. |
| 09 | Inject failure after `systemctl enable`, or during client output publication | Newly started service stopped and new enable link removed; pre-existing running service unaffected; partial generated files removed. |
| 10 | Inject TERM/HUP and SIGKILL at `mark starting`, after each `put`, after `mark committed`; reboot before commit | Ordinary errors attempt immediate rollback; next invocation recovers persistent pending journal; committed state not rolled back. |
| 11 | Force rollback failure (read-only filesystem, unavailable systemd); restore access and run `--recover-only` | Pending journal retained; retries restore files and baseline service state without blind deletion. |
| 12 | Healthy legacy package-managed node, full original config/profile/override | Adoption preserves exact config, profiles and running PID; old client still connects. |
| 13 | Interrupted old installation: package default unchanged and inactive, group-only/account-only, original valid config without override | Explicit `--adopt-legacy` where needed; refuse ambiguous or unsafe remnants; existing valid credentials preserved; test initial package-created data dir ownership separately. |
| 14 | Unrelated active sing-box, unknown account, modified config/profile, extra systemd drop-in or symlink | Refuse; original file hashes, permissions, service and process untouched. |
| 15 | Delete one generated profile after successful deploy (VM only); rerun | Missing file recreated from original UUID/REALITY key/short ID; remaining profile unchanged; existing PID retained. |
| 16 | Concurrent invocation while one is paused after locking | Second run fails with lock message, no duplicate installation. |
| 17 | BBR opt-in then inject failure after `sysctl -p` | Previous qdisc and congestion-control values restored; new BBR file removed; existing BBR files never overwritten. |
| 18 | Reboot after successful deployment | Service auto-starts and external authorized client reconnects; credentials unchanged. |
| 19 | Edit a transaction-owned file externally after publication, then force rollback | Unexpected hash is detected; pending journal preserved for manual resolution; no silent overwrite. |

Useful local checks (do not print private key or client credentials):

```bash
sudo systemctl is-active sing-box
sudo systemctl is-enabled sing-box
sudo systemctl show sing-box -p MainPID -p ActiveEnterTimestamp
sudo ss -ltnp
sudo stat -c '%a %U:%G %n' /etc/sing-box/config.json /root/eisa-node /root/eisa-node/*
sudo sha256sum /etc/sing-box/config.json /root/eisa-node/vless.txt /root/eisa-node/clash-verge.yaml
sudo journalctl -u sing-box -n 50 --no-pager  # inspect privately; redact before sharing
sudo bash deploy.sh --recover-only
```

The VM acceptance gate is successful real package staging, both OS versions, healthy authenticated external traffic, and all rollback/legacy scenarios relevant to your host. Do not deploy to a production node until this gate passes.
