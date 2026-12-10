# vless-deploy

VLESS REALITY deployment for Ubuntu 22.04 / 24.04 with sing-box, transaction rollback, crash recovery, credential-preserving re-runs and local service health checks.

```bash
sudo bash deploy.sh [public-ipv4] [port] [node-name]
sudo bash deploy.sh --recover-only
sudo bash deploy.sh --adopt-legacy  # only for verified interrupted legacy deployments
```

Existing healthy managed nodes retain credentials and are not restarted. Unknown services/configurations are refused. Generated client profiles are stored in `/root/eisa-node/`; credentials are never printed automatically. BBR is disabled by default; use `sudo ENABLE_BBR=1 bash deploy.sh` to opt in. Fresh installs use an independently managed binary extracted from the signed official APT package; existing legacy package installations are not upgraded or replaced.

Read [TESTING.md](TESTING.md) for recovery, backup locations, compatibility limitations and the test matrix before deploying to a production node. Run the isolated tests with `sudo bash tests/test-deploy.sh` in a disposable root container or VM. Full real-VM and external connection testing remains required.
