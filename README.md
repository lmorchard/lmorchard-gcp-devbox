# lmorchard-gcp-devbox

A lightweight, 100% ephemeral yet reproducible development VM in Google Cloud Platform (GCP) for running [wideboi](https://github.com/lmorchard/wideboi), Claude Code, Opencode, and Codex in detached sessions.

Accessed securely via **Tailscale** (no public IP, no firewall ports opened). Disposing the VM drops your GCP billing to literal **$0.00**.

## Architecture & Features

- **Disposable & Recreatable**: Run `make up` to launch and bootstrap in ~2 minutes; run `make down` when finished.
- **Optional Persistent Secondary Data Disk**: Preserve all of `/home/${DEV_USER}` (repos, agent sessions, shell history, dotfiles customizations, build caches) and `/var/lib/docker` (warm container image layers) across VM teardowns and recreations. Compute billing drops to $0.00 when destroyed, while your workspace resumes instantly on next `make up`.
- **Tailscale SSH & Web Access**: Automatically registers on your tailnet with hostname `wideboi-sandbox` and Tailscale SSH enabled.
- **Wideboi Background Server**: Configured as a persistent systemd user service (`loginctl enable-linger` enabled) with websocket web UI exposed on port 8080 over Tailscale.
- **Dotfiles & Shell**: Automatically clones and links [lmorchard/dotfiles](https://github.com/lmorchard/dotfiles) with oh-my-zsh and zsh shell.
- **Secrets Management**: Pulls Tailscale auth keys, GitHub PAT, and agent keys securely on boot from GCP Secret Manager via instance service account.
- **Docker CE**: Configured and enabled on boot, with the non-root developer user added to the `docker` group.
- **Google Cloud & Evaluation Toolchain**: Pre-installed `gcloud` CLI, `kubectl`, `gke-gcloud-auth-plugin`, `kind`, Terraform 1.15.2, Argo CLI 4.1.4, `yq`, Node.js 22.16.0, Python dev tooling (`uv`, pytest), and Playwright Chromium for browser testing.
- **Workspace Auto-Setup**: Automatically runs `script/setup`, `setup.sh`, or `make setup` in cloned workspace repos.
- **Rolling Wideboi**: Automatically pulls the latest Linux rolling release binary directly from GitHub, matched to the instance architecture.
- **x86_64 or ARM64**: Both bootstrap scripts detect `uname -m` and pick the matching build of Go, Node.js, Wideboi, Terraform, Argo, `kind`, and `yq`. Set `IMAGE_ARCH=arm64` (with an ARM machine type such as `t2a-standard-8`) to run on Tau T2A instances, which are roughly 30% cheaper per core. Run `make check-arch` to verify the mapping.

## Prerequisites

1. `gcloud` CLI installed and authenticated (`gcloud auth login`).
2. A GCP project set as active:
   ```bash
   gcloud config set project <YOUR_PROJECT_ID>
   ```
3. A Tailscale account.

## Setup & Usage

### 1. Configuration & Secrets

1. Copy `.env.example` to `.env`:
   ```bash
   cp .env.example .env
   ```
2. Fill in your project ID, Tailscale auth key, GitHub PAT, and any agent keys in `.env`.
3. (Optional) Define repositories to pre-clone:
   Copy `workspace/repos.txt.example` to `workspace/repos.txt` and list the repos you want cloned to `~/devel/`:
   ```text
   lmorchard/wideboi
   my-org/my-project
   ```
   To associate a `.env` file with a repo, put it in `workspace/envs/<repo-name>.env` (e.g. `workspace/envs/wideboi.env`). It will automatically be copied into `~/devel/wideboi/.env` on boot! All `.env` files in this directory are gitignored.

4. Upload the secrets to GCP Secret Manager:
   ```bash
   make init-secrets
   ```
   (Note: `make up` also runs this automatically).

### 2. Launch the VM
```bash
make up
```
This creates the service account with required IAM roles and spins up an `e2-standard-4` Ubuntu 24.04 instance.

Both bootstrap scripts detect the host architecture, so the devbox also runs on ARM64. Set `IMAGE_ARCH=arm64` and an ARM machine type (`t2a-standard-4` / `t2a-standard-8` / `t2a-standard-16`); the boot image and the machine type must agree or the instance will not boot. The default remains `IMAGE_ARCH=amd64`.

### 3. Connect

- **SSH (via Tailscale SSH)**:
  ```bash
  make ssh
  # or directly:
  ssh lmorchard@wideboi-sandbox
  ```
- **Wideboi Web UI**:
  ```bash
  make web
  # or open in browser:
  http://wideboi-sandbox:8080
  ```
- **VS Code / Cursor over Remote SSH**:
  ```bash
  make code                 # opens ~/devel on the devbox
  make code REPO=pilo-evals-judge   # opens one repository
  make cursor               # same, with Cursor
  ```
  Resolves the active Tailscale address, refuses a repository that does not exist on the devbox, and runs `code --remote ssh-remote+<user>@<host> <dir>`. Requires the IDE's "Remote - SSH" extension on your machine; the devbox needs nothing extra.

- **Hot-Upgrade Wideboi**:
  ```bash
  make upgrade-wideboi
  ```
  Pulls the latest rolling build from GitHub and runs `wideboi upgrade-server` in-place without closing panes or interrupting active agent sessions.
- **Live Secret Syncing**:
  ```bash
  make sync-secrets
  ```
  Pushes updated values from `.env` (API keys, GitHub PAT, Tailscale keys, config files) to GCP Secret Manager and applies them directly to the active running VM without requiring a reboot.
- **View Startup Progress**:
  ```bash
  make logs
  ```

- **Automated Idle Auto-Stop**:
  The VM runs a systemd idle watchdog (`devbox-idle-watchdog`) checking:
  - Active interactive SSH logins
  - Connected Wideboi web or terminal clients
  - Active child processes under agents (`claude`, `opencode`, `codex`)
  - Recent file writes in agent session and history directories
  - CPU load thresholds
  If the machine is completely inactive for `AUTO_STOP_HOURS` (default: 2 hours), it calls `systemctl poweroff` to stop compute and IP billing while preserving disk state. Set `AUTO_STOP_HOURS=0` in `.env` to disable.

### 4. Stopping / Teardown

- **Pause VM (Temporary stop, disk remains, compute billing stops)**:
  ```bash
  make stop
  make start
  ```
  Before the VM stops, `make stop` pulls Claude Code memories and journal entries from the VM back to your Mac when it is reachable over Tailscale, reusing `scripts/sync-claude.sh pull`. If the VM is missing or unreachable, a note is logged and the stop continues; `NO_SYNC=1` skips the pull:
  ```bash
  make stop NO_SYNC=1
  ```

- **Resize VM (In-place or Pre-launch)**:
  ```bash
  # Quick presets:
  make resize-low    # e2-standard-4 (4 vCPU, 16 GB RAM)
  make resize-med    # e2-standard-8 (8 vCPU, 32 GB RAM) - default
  make resize-high   # e2-standard-16 (16 vCPU, 64 GB RAM)

  # Custom machine type:
  make resize TYPE=c3d-standard-16
  ```
  *(Updates `.env`. If the VM is currently running, it cleanly stops the instance, sets the new machine type, and restarts it with Tailscale reconnection).*

- **Live Migration to Persistent Data Disk**:
  ```bash
  make migrate-to-data-disk
  # Or with custom size / Docker migration:
  make migrate-to-data-disk DATA_DISK_SIZE=200GB MIGRATE_DOCKER=1
  ```
  *(Hot-attaches the persistent secondary disk to your running VM, creates an automated safety snapshot of the current boot disk, formats the new disk with ext4, and non-destructively rsyncs all of `/home/${DEV_USER}`. Leaves your active workspace 100% untouched and running. Once completed, add `PERSISTENT_DATA_DISK=true` to `.env` so future boots mount the disk automatically).*

- **Destroy VM (Drops compute costs to $0.00)**:
  ```bash
  make down
  ```
  *(If `PERSISTENT_DATA_DISK=true`, the secondary data disk is safely detached and preserved in your zone, while compute billing pauses at $0.00. If `PERSISTENT_DATA_DISK=false`, all disks are removed for literal $0.00 total cost).*

  Before deleting, `make down` pulls Claude Code memories and journal entries the same way `make stop` does, then lists every repository under `~/devel` that holds uncommitted changes, untracked files, or commits that are not on its upstream branch, and asks for confirmation. Those files vanish with the boot disk. Run `make check-clean` to see the same report without touching the VM, use `make down FORCE=1` to skip the prompt, and use `make down NO_SYNC=1` to skip the memory pull. If the VM is unreachable the check cannot run, and teardown proceeds with a warning.

- **Delete Persistent Data Disk**:
  ```bash
  make delete-data-disk
  ```
  *(Prompts for confirmation before permanently deleting the secondary data disk and all stored `/home` and Docker data).*

- **Complete Project Cleanup (Tears down VM, VPC network, subnet, runner SA, and data disk)**:
  ```bash
  make destroy-infra
  ```

### 5. Disk Snapshots & Restore (Safety Checkpoints & Cold Storage)

GCP differential compressed snapshots cost only **~$0.026/GB/month** (less than a third of persistent disk costs), capturing point-in-time state without interrupting running workloads.

- **Create a Snapshot**:
  ```bash
  make snapshot
  # Or target specific disks or custom names:
  make snapshot DISK=data NAME=pre-upgrade
  make snapshot DISK=boot
  make snapshot DISK=all
  ```
  *(Default `DISK=auto` snapshots `devbox-data` if present, otherwise the boot disk. All snapshots are tagged with `managed-by=devbox`).*

- **List Devbox Snapshots**:
  ```bash
  make list-snapshots
  # Or list all GCP project snapshots:
  make list-snapshots ALL=1
  ```

- **Restore From Snapshot**:
  ```bash
  make restore-snapshot SNAPSHOT=<snapshot-name>
  ```
  *(Automatically detects whether the snapshot is a boot disk or secondary data disk. For boot disks, provisions the VM directly from the snapshot via `--source-snapshot`. For data disks, recreates `devbox-data` in your zone from the snapshot).*

- **Prune Older Snapshots**:
  ```bash
  make clean-snapshots
  # Keep a custom number of recent snapshots:
  make clean-snapshots KEEP=5 FORCE=1
  ```

- **Near-$0.00 Cold Storage Workflow**:
  When stepping away for weeks or months:
  1. `make snapshot DISK=data` (freezes `/home` and Docker caches into compressed storage at ~$1/mo)
  2. `make down` (destroys VM, dropping compute costs to $0.00)
  3. `make delete-data-disk` (deletes persistent disk, stopping persistent disk billing)
  4. When returning: `make restore-snapshot SNAPSHOT=<snapshot-name>` followed by `make up`!

## Configuration

Copy `.env.example` to `.env` (which is gitignored) to customize any settings:
```bash
cp .env.example .env
```
Example `.env`:
```bash
PROJECT_ID=my-sandbox-project
ZONE=us-central1-a
MACHINE_TYPE_LOW=e2-standard-4
MACHINE_TYPE_MED=e2-standard-8
MACHINE_TYPE_HIGH=e2-standard-16
MACHINE_TYPE=e2-standard-8
BOOT_DISK_SIZE=50GB
DEV_USER=lmorchard
TAILSCALE_HOSTNAME=wideboi-sandbox

# Persistent secondary data disk (optional)
# PERSISTENT_DATA_DISK=true
# DATA_DISK_NAME=devbox-data
# DATA_DISK_SIZE=150GB
# DATA_DISK_TYPE=pd-balanced
```
