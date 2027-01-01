# Load optional local .env if present (gitignored)
-include .env

# Defaults
PROJECT_ID ?= $(shell gcloud config get-value project 2>/dev/null)
ZONE ?= us-central1-a
REGION ?= $(shell echo $(ZONE) | sed 's/-[a-z]$$//')
INSTANCE_NAME ?= wideboi-sandbox
MACHINE_TYPE_LOW ?= e2-standard-4
MACHINE_TYPE_MED ?= e2-standard-8
MACHINE_TYPE_HIGH ?= e2-standard-16
MACHINE_TYPE ?= $(MACHINE_TYPE_MED)

# Ensure stripped values in case .env contains trailing whitespace or comments
MACHINE_TYPE_LOW := $(strip $(MACHINE_TYPE_LOW))
MACHINE_TYPE_MED := $(strip $(MACHINE_TYPE_MED))
MACHINE_TYPE_HIGH := $(strip $(MACHINE_TYPE_HIGH))
MACHINE_TYPE := $(strip $(MACHINE_TYPE))

BOOT_DISK_SIZE ?= 100GB
BOOT_DISK_TYPE ?= pd-balanced

# Persistent Secondary Data Disk Configuration
PERSISTENT_DATA_DISK ?= false
PERSISTENT_DATA_DISK := $(strip $(PERSISTENT_DATA_DISK))
DATA_DISK_NAME ?= devbox-data
DATA_DISK_NAME := $(strip $(DATA_DISK_NAME))
DATA_DISK_SIZE ?= 150GB
DATA_DISK_SIZE := $(strip $(DATA_DISK_SIZE))
DATA_DISK_TYPE ?= pd-balanced
DATA_DISK_TYPE := $(strip $(DATA_DISK_TYPE))
MIGRATE_DOCKER ?= 0
MIGRATE_DOCKER := $(strip $(MIGRATE_DOCKER))
SNAPSHOT_KEEP ?= 3
SNAPSHOT_KEEP := $(strip $(SNAPSHOT_KEEP))

ifeq ($(PERSISTENT_DATA_DISK),true)
  DATA_DISK_FLAGS = --disk=name=$(DATA_DISK_NAME),device-name=$(DATA_DISK_NAME),mode=rw,auto-delete=no
else
  DATA_DISK_FLAGS =
endif

# Custom Image Configuration & Auto-Detection
# IMAGE_ARCH selects the stock Ubuntu image architecture. ARM64 instances
# (Tau T2A, ~30% cheaper per core) need ubuntu-2404-lts-arm64 and an arm64
# machine type, e.g. MACHINE_TYPE=t2a-standard-8. The boot image and the
# machine type must agree or the instance will not boot.
IMAGE_ARCH ?= amd64
STOCK_IMAGE_FAMILY := ubuntu-2404-lts-$(IMAGE_ARCH)
CUSTOM_IMAGE_FAMILY ?= devbox-base
CUSTOM_IMAGE_EXISTS := $(shell gcloud compute images describe-from-family $(CUSTOM_IMAGE_FAMILY) --project=$(PROJECT_ID) --format="value(name)" 2>/dev/null)

ifeq ($(USE_CUSTOM_IMAGE),false)
  IMAGE_FAMILY = $(STOCK_IMAGE_FAMILY)
  IMAGE_PROJECT = ubuntu-os-cloud
else ifneq ($(CUSTOM_IMAGE_EXISTS),)
  # Automatically select devbox-base if it exists, unless user explicitly set a non-stock family
  ifeq ($(filter-out $(STOCK_IMAGE_FAMILY),$(IMAGE_FAMILY)),)
    IMAGE_FAMILY = $(CUSTOM_IMAGE_FAMILY)
    IMAGE_PROJECT = $(PROJECT_ID)
  endif
else
  IMAGE_FAMILY ?= $(STOCK_IMAGE_FAMILY)
  IMAGE_PROJECT ?= ubuntu-os-cloud
endif

IMAGE_FAMILY ?= $(STOCK_IMAGE_FAMILY)
IMAGE_PROJECT ?= ubuntu-os-cloud

SOURCE_SNAPSHOT ?=
SOURCE_SNAPSHOT := $(strip $(SOURCE_SNAPSHOT))

ifeq ($(SOURCE_SNAPSHOT),)
  IMAGE_OR_SNAPSHOT_FLAGS = --image-family=$(IMAGE_FAMILY) --image-project=$(IMAGE_PROJECT)
else
  IMAGE_OR_SNAPSHOT_FLAGS = --source-snapshot=$(SOURCE_SNAPSHOT)
endif

# Builder VM settings for baking custom images
BUILDER_INSTANCE_NAME ?= devbox-builder
BUILDER_BASE_FAMILY ?= $(STOCK_IMAGE_FAMILY)
BUILDER_BASE_PROJECT ?= ubuntu-os-cloud

# Network Configuration (defaults to dedicated 'devbox-net' VPC)
NETWORK ?= devbox-net
SUBNET ?= devbox-subnet
SUBNET_RANGE ?= 10.10.0.0/24

# Flags for network
NET_FLAGS = --network=$(NETWORK) --subnet=$(SUBNET)

# Idle auto-stop hours (default 2; 0 to disable)
AUTO_STOP_HOURS ?= 2

# Service Account for the devbox instance
SA_NAME ?= devbox-runner
SA_EMAIL = $(SA_NAME)@$(PROJECT_ID).iam.gserviceaccount.com

# Target user inside the VM
DEV_USER ?= lmorchard
DEV_HOME = /home/$(DEV_USER)

# Tailscale Hostname
TAILSCALE_HOSTNAME ?= $(INSTANCE_NAME)

.PHONY: help init-secrets sync-secrets push-memories pull-memories pull-memories-if-reachable sync-memories up do-up down stop start status ssh web code cursor check-clean check-arch logs clean bake-image list-images clean-images resize resize-low resize-med resize-high update update-startup upgrade-wideboi push-secrets ensure-data-disk delete-data-disk migrate-to-data-disk snapshot list-snapshots restore-snapshot clean-snapshots

help:
	@echo "wideboi-sandbox management commands:"
	@echo "  make init-secrets  - Sync local secrets to GCP Secret Manager (skips unchanged; FORCE=1 rechecks all)"
	@echo "  make sync-secrets  - Push updated .env secrets & Claude memories to running VM"
	@echo "  make push-secrets  - Push current Secret Manager secrets to running VM (restarts Wideboi)"
	@echo "  make push-memories - Sync local Claude global context & project memories to VM"
	@echo "  make pull-memories - Pull updated Claude memories & journal from VM to local Mac"
	@echo "  make bake-image    - Pre-bake custom GCE image in '$(CUSTOM_IMAGE_FAMILY)' family"
	@echo "  make list-images   - List images in '$(CUSTOM_IMAGE_FAMILY)' family"
	@echo "  make clean-images  - Delete older images in '$(CUSTOM_IMAGE_FAMILY)', keeping latest"
	@echo "  make up            - Create and bootstrap the ephemeral VM"
	@echo "  make ssh           - SSH into the VM via Tailscale (or fallback to gcloud)"
	@echo "  make web           - Open Wideboi's web UI over Tailscale in your browser"
	@echo "  make code          - Open the devbox workspace in VS Code Remote SSH (REPO=name for one repo)"
	@echo "  make cursor        - Same as 'make code', using Cursor"
	@echo "  make check-clean   - List devbox repos holding uncommitted or unpushed work"
	@echo "  make check-arch    - Verify the arch mapping the bootstrap scripts use (IMAGE_ARCH=$(IMAGE_ARCH))"
	@echo "  make upgrade-wideboi - Hot-upgrade running Wideboi server to latest rolling build"
	@echo "  make update-startup  - Push local startup.sh to instance metadata (applies next boot)"
	@echo "  make update          - Apply all pending updates (startup script, secrets, memories, Wideboi)"
	@echo "  make status        - Check VM and startup progress"
	@echo "  make logs          - Tail the startup script log"
	@echo "  make stop          - Stop VM (pulls Claude memories first; NO_SYNC=1 skips)"
	@echo "  make start         - Start stopped VM"
	@echo "  make resize        - Resize VM: make resize TYPE=<machine-type>"
	@echo "  make resize-low    - Resize VM to $(MACHINE_TYPE_LOW) (low tier)"
	@echo "  make resize-med    - Resize VM to $(MACHINE_TYPE_MED) (med tier)"
	@echo "  make resize-high   - Resize VM to $(MACHINE_TYPE_HIGH) (high tier)"
	@echo "  make down          - Destroy the VM (pulls Claude memories first; warns about unpushed work; FORCE=1 skips the prompt, NO_SYNC=1 skips the pull)"
	@echo "  make migrate-to-data-disk - Hot-attach persistent disk & non-destructively copy /home"
	@echo "  make delete-data-disk - Delete persistent data disk ($(DATA_DISK_NAME)) in $(ZONE)"
	@echo "  make snapshot      - Create point-in-time disk snapshot (DISK=auto|boot|data|all, NAME=...)"
	@echo "  make list-snapshots - List devbox snapshots with size and timestamps (ALL=1 for all)"
	@echo "  make restore-snapshot - Restore boot or data disk from snapshot (SNAPSHOT=<name>)"
	@echo "  make clean-snapshots - Prune older devbox snapshots (KEEP=3, FORCE=1)"
	@echo "  make destroy-infra - Destroy VM, VPC network, subnet, and runner service account"

# Verify GCP Project is set
check-project:
	@if [ -z "$(PROJECT_ID)" ]; then \
		echo "Error: PROJECT_ID not set. Run 'gcloud config set project <PROJECT_ID>'"; \
		exit 1; \
	fi

# 1. Secret Manager Wizard
init-secrets: check-project
	@chmod +x scripts/init-secrets.sh
	@scripts/init-secrets.sh

# Helper to find current Tailscale IP of the active instance
get-ts-ip = $(shell tailscale status --json 2>/dev/null | jq -r '.Peer[] | select(.HostName | startswith("$(TAILSCALE_HOSTNAME)")) | select(.Online == true) | .TailscaleIPs[0]' | head -n1)

# 1b. Sync secrets to Secret Manager and running VM in-place
sync-secrets: init-secrets
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	if tailscale ping --until-direct=false -c 1 "$$TARGET" >/dev/null 2>&1; then \
		echo "==> Syncing updated secrets to active VM ($$TARGET)..."; \
		chmod +x scripts/sync-secrets-to-vm.sh scripts/sync-claude.sh; \
		scripts/sync-secrets-to-vm.sh "$$TARGET" "$(DEV_USER)" "$(PROJECT_ID)"; \
		scripts/sync-claude.sh push "$$TARGET" "$(DEV_USER)"; \
	else \
		echo "==> VM is not currently reachable over Tailscale. Secrets updated in Secret Manager only."; \
	fi

# 1c. Sync Claude Code context & project memories (push/pull)
push-memories: check-project
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	chmod +x scripts/sync-claude.sh; \
	scripts/sync-claude.sh push "$$TARGET" "$(DEV_USER)"

push-secrets: check-project
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	chmod +x scripts/sync-secrets-to-vm.sh; \
	scripts/sync-secrets-to-vm.sh "$$TARGET" "$(DEV_USER)" "$(PROJECT_ID)"

pull-memories: check-project
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	chmod +x scripts/sync-claude.sh; \
	scripts/sync-claude.sh pull "$$TARGET" "$(DEV_USER)"

sync-memories: push-memories

# Pull Claude memories before teardown when the VM is reachable. Never fails the
# teardown: an unreachable VM is reported and skipped. NO_SYNC=1 skips the pull.
pull-memories-if-reachable: check-project
	@if [ "$(NO_SYNC)" = "1" ]; then \
		echo "==> NO_SYNC=1 set; skipping the Claude memory pull."; \
	elif ! gcloud compute instances describe $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) >/dev/null 2>&1; then \
		echo "==> No $(INSTANCE_NAME) instance to pull from; skipping the Claude memory pull."; \
	else \
		TS_IP="$(call get-ts-ip)"; \
		TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
		if tailscale ping --until-direct=false -c 1 "$$TARGET" >/dev/null 2>&1; then \
			echo "==> Pulling Claude memories from $$TARGET before teardown..."; \
			chmod +x scripts/sync-claude.sh; \
			if scripts/sync-claude.sh pull "$$TARGET" "$(DEV_USER)"; then \
				echo "==> Claude memories pulled."; \
			else \
				echo "⚠️  Claude memory pull failed; continuing with teardown."; \
			fi; \
		else \
			echo "==> VM is not reachable over Tailscale; skipping the Claude memory pull."; \
		fi; \
	fi

# 2. Network & Subnet Setup (dedicated VPC with internet gateway access)
ensure-network: check-project
	@if ! gcloud compute networks describe $(NETWORK) --project=$(PROJECT_ID) >/dev/null 2>&1; then \
		echo "==> Creating dedicated VPC network '$(NETWORK)'..."; \
		gcloud compute networks create $(NETWORK) --project=$(PROJECT_ID) --subnet-mode=custom; \
	fi
	@if ! gcloud compute networks subnets describe $(SUBNET) --region=$(REGION) --project=$(PROJECT_ID) >/dev/null 2>&1; then \
		echo "==> Creating subnet '$(SUBNET)' in $(REGION)..."; \
		gcloud compute networks subnets create $(SUBNET) \
			--project=$(PROJECT_ID) \
			--network=$(NETWORK) \
			--region=$(REGION) \
			--range=$(SUBNET_RANGE); \
	fi
	@if ! gcloud compute firewall-rules describe $(NETWORK)-allow-internal --project=$(PROJECT_ID) >/dev/null 2>&1; then \
		echo "==> Creating default internal firewall rule..."; \
		gcloud compute firewall-rules create $(NETWORK)-allow-internal \
			--project=$(PROJECT_ID) \
			--network=$(NETWORK) \
			--allow=tcp,udp,icmp \
			--source-ranges=$(SUBNET_RANGE); \
	fi
	@if ! gcloud compute firewall-rules describe $(NETWORK)-allow-iap-ssh --project=$(PROJECT_ID) >/dev/null 2>&1; then \
		echo "==> Creating firewall rule for GCP IAP SSH tunnel..."; \
		gcloud compute firewall-rules create $(NETWORK)-allow-iap-ssh \
			--project=$(PROJECT_ID) \
			--network=$(NETWORK) \
			--allow=tcp:22 \
			--source-ranges=35.235.240.0/20; \
	fi

# 3. Service Account Setup (ensures SA exists and has Secret Manager Secret Accessor role)
ensure-sa: check-project
	@echo "==> Ensuring service account $(SA_EMAIL) exists..."
	@gcloud iam service-accounts describe $(SA_EMAIL) --project=$(PROJECT_ID) >/dev/null 2>&1 || \
		gcloud iam service-accounts create $(SA_NAME) \
			--display-name="Devbox Instance Runner" \
			--project=$(PROJECT_ID)
	@echo "==> Granting roles/secretmanager.secretAccessor..."
	@gcloud projects add-iam-policy-binding $(PROJECT_ID) \
		--member="serviceAccount:$(SA_EMAIL)" \
		--role="roles/secretmanager.secretAccessor" \
		--condition=None --quiet >/dev/null

# 3b. Persistent Data Disk Setup (creates disk if PERSISTENT_DATA_DISK=true)
ensure-data-disk: check-project
	@if [ "$(PERSISTENT_DATA_DISK)" = "true" ]; then \
		if ! gcloud compute disks describe $(DATA_DISK_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) >/dev/null 2>&1; then \
			echo "==> Creating persistent data disk '$(DATA_DISK_NAME)' ($(DATA_DISK_SIZE), $(DATA_DISK_TYPE)) in $(ZONE)..."; \
			gcloud compute disks create $(DATA_DISK_NAME) \
				--project=$(PROJECT_ID) \
				--zone=$(ZONE) \
				--size=$(DATA_DISK_SIZE) \
				--type=$(DATA_DISK_TYPE) || { \
				echo "❌ Failed to create persistent data disk $(DATA_DISK_NAME)"; \
				exit 1; \
			}; \
		else \
			echo "==> Persistent data disk '$(DATA_DISK_NAME)' already exists in $(ZONE)."; \
		fi; \
	fi

# 3b. Pre-bake custom GCE image
bake-image: check-project ensure-network
	@if gcloud compute instances describe $(BUILDER_INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) >/dev/null 2>&1; then \
		echo "Error: $(BUILDER_INSTANCE_NAME) already exists. Delete it first with 'gcloud compute instances delete $(BUILDER_INSTANCE_NAME) --zone=$(ZONE)'"; \
		exit 1; \
	fi
	@echo "==> Pre-baking image in family '$(CUSTOM_IMAGE_FAMILY)'..."
	@IMAGE_NAME="$(CUSTOM_IMAGE_FAMILY)-$$(date +%Y%m%d%H%M)"; \
	echo "==> Target image name: $$IMAGE_NAME"; \
	echo "==> Launching builder instance '$(BUILDER_INSTANCE_NAME)' in $(ZONE)..."; \
	gcloud compute instances create $(BUILDER_INSTANCE_NAME) \
		--project=$(PROJECT_ID) \
		--zone=$(ZONE) \
		--machine-type=$(MACHINE_TYPE) \
		--image-family=$(BUILDER_BASE_FAMILY) \
		--image-project=$(BUILDER_BASE_PROJECT) \
		--boot-disk-size=$(BOOT_DISK_SIZE) \
		--boot-disk-type=$(BOOT_DISK_TYPE) \
		--boot-disk-auto-delete \
		$(NET_FLAGS) \
		--metadata-from-file=startup-script=scripts/bake.sh \
		--metadata=enable-guest-attributes=TRUE,dev-user=$(DEV_USER) || exit 1; \
	echo "==> Tracking image bake stages:"; \
	last_stage=""; \
	bake_ok=0; \
	for i in $$(seq 1 180); do \
		stage=$$(gcloud compute instances get-guest-attributes $(BUILDER_INSTANCE_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) \
			--query-path="devbox/bake-stage" \
			--format="value(value)" 2>/dev/null || true); \
		status=$$(gcloud compute instances get-guest-attributes $(BUILDER_INSTANCE_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) \
			--query-path="devbox/bake-status" \
			--format="value(value)" 2>/dev/null || true); \
		if [ -n "$$stage" ] && [ "$$stage" != "$$last_stage" ]; then \
			echo "    [stage] $$stage"; \
			last_stage="$$stage"; \
		fi; \
		if [ "$$status" = "complete" ] || [ "$$stage" = "complete" ]; then \
			echo "    [stage] image bake complete!"; \
			bake_ok=1; \
			break; \
		elif [ "$$status" = "failed" ]; then \
			echo "❌ Image bake script failed. Streaming serial port log:"; \
			gcloud compute instances get-serial-port-output $(BUILDER_INSTANCE_NAME) \
				--project=$(PROJECT_ID) \
				--zone=$(ZONE) || true; \
			break; \
		fi; \
		sleep 3; \
	done; \
	if [ "$$bake_ok" -ne 1 ]; then \
		echo "❌ Bake failed or timed out. Fetching serial logs before cleanup:"; \
		gcloud compute instances get-serial-port-output $(BUILDER_INSTANCE_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) || true; \
		echo "==> Cleaning up builder instance..."; \
		gcloud compute instances delete $(BUILDER_INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --quiet || true; \
		exit 1; \
	fi; \
	echo "==> Stopping builder instance before creating image..."; \
	gcloud compute instances stop $(BUILDER_INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --quiet || { \
		echo "❌ Failed to stop builder instance. Retaining instance for inspection."; \
		exit 1; \
	}; \
	echo "==> Creating custom image '$$IMAGE_NAME'..."; \
	gcloud compute images create "$$IMAGE_NAME" \
		--project=$(PROJECT_ID) \
		--source-disk=$(BUILDER_INSTANCE_NAME) \
		--source-disk-zone=$(ZONE) \
		--family=$(CUSTOM_IMAGE_FAMILY) \
		--quiet || { \
		echo "❌ Failed to create image '$$IMAGE_NAME'. Retaining builder instance for inspection."; \
		exit 1; \
	}; \
	echo "==> Deleting builder instance '$(BUILDER_INSTANCE_NAME)'..."; \
	gcloud compute instances delete $(BUILDER_INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --quiet; \
	echo "==> Successfully baked image '$$IMAGE_NAME' in family '$(CUSTOM_IMAGE_FAMILY)'!"

# List images in custom image family
list-images: check-project
	@echo "==> Images in family '$(CUSTOM_IMAGE_FAMILY)':"
	@gcloud compute images list \
		--project=$(PROJECT_ID) \
		--filter="family=$(CUSTOM_IMAGE_FAMILY)" \
		--format="table(name,family,creationTimestamp,status)"

# Clean older images in custom image family (keeps latest)
clean-images: check-project
	@echo "==> Checking for older images in family '$(CUSTOM_IMAGE_FAMILY)' to prune..."
	@IMAGES=$$(gcloud compute images list \
		--project=$(PROJECT_ID) \
		--filter="family=$(CUSTOM_IMAGE_FAMILY)" \
		--sort-by="~creationTimestamp" \
		--format="value(name)") || { \
		echo "Error: Failed to list images in project $(PROJECT_ID)"; \
		exit 1; \
	}; \
	TOTAL=$$(echo "$$IMAGES" | grep -v '^$$' | wc -l | tr -d ' '); \
	if [ "$$TOTAL" -le 1 ]; then \
		echo "==> No older images to clean up (total images: $$TOTAL)."; \
	else \
		LATEST=$$(echo "$$IMAGES" | head -n 1); \
		OLDER=$$(echo "$$IMAGES" | tail -n +2); \
		echo "==> Keeping latest image: $$LATEST"; \
		echo "==> Deleting older image(s):"; \
		for img in $$OLDER; do \
			echo "    - Deleting $$img..."; \
			gcloud compute images delete "$$img" --project=$(PROJECT_ID) --quiet || exit 1; \
		done; \
		echo "==> Cleanup complete."; \
	fi

# 4. Spin up ephemeral VM
up: check-project
	@STATUS=$$(gcloud compute instances describe $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --format="value(status)" 2>/dev/null || true); \
	if [ -n "$$STATUS" ]; then \
		if [ "$$STATUS" = "RUNNING" ]; then \
			stage=$$(gcloud compute instances get-guest-attributes $(INSTANCE_NAME) \
				--project=$(PROJECT_ID) --zone=$(ZONE) \
				--query-path="devbox/stage" \
				--format="value(value)" 2>/dev/null || true); \
			if [ "$$stage" != "ready" ]; then \
				echo "==> Instance '$(INSTANCE_NAME)' is already running (bootstrap stage: $${stage:-starting}). Resuming progress tracking..."; \
				$(MAKE) wait-ready; \
				exit 0; \
			else \
				echo "==> Instance '$(INSTANCE_NAME)' is already running and ready!"; \
				echo "    SSH:     make ssh (or: ssh $(DEV_USER)@$(TAILSCALE_HOSTNAME))"; \
				echo "    Web UI:  make web (or: http://$(TAILSCALE_HOSTNAME):8080)"; \
				echo "    Status:  make status"; \
				echo "    Down:    make down (to destroy and recreate)"; \
				exit 0; \
			fi; \
		elif [ "$$STATUS" = "TERMINATED" ] || [ "$$STATUS" = "STOPPED" ]; then \
			echo "==> Instance '$(INSTANCE_NAME)' already exists but is stopped (status: $$STATUS)."; \
			echo "    Start:   make start (to resume)"; \
			echo "    Down:    make down (to destroy and recreate)"; \
			exit 1; \
		else \
			echo "==> Instance '$(INSTANCE_NAME)' already exists with status: $$STATUS."; \
			echo "    Wait a moment or run 'make down' to recreate."; \
			exit 1; \
		fi; \
	fi; \
	$(MAKE) do-up

do-up: init-secrets ensure-network ensure-sa ensure-data-disk
	@echo "==> Launching $(INSTANCE_NAME) in $(ZONE)..."
	@if [ -n "$(SOURCE_SNAPSHOT)" ]; then \
		echo "    Using boot snapshot: $(SOURCE_SNAPSHOT)"; \
	else \
		echo "    Using image: $(IMAGE_FAMILY) (project: $(IMAGE_PROJECT))"; \
	fi
	gcloud compute instances create $(INSTANCE_NAME) \
		--project=$(PROJECT_ID) \
		--zone=$(ZONE) \
		--machine-type=$(MACHINE_TYPE) \
		$(IMAGE_OR_SNAPSHOT_FLAGS) \
		--boot-disk-size=$(BOOT_DISK_SIZE) \
		--boot-disk-type=$(BOOT_DISK_TYPE) \
		--boot-disk-auto-delete \
		$(DATA_DISK_FLAGS) \
		$(NET_FLAGS) \
		--service-account=$(SA_EMAIL) \
		--scopes=cloud-platform \
		--metadata-from-file=startup-script=startup.sh \
		--metadata=enable-oslogin=TRUE,enable-guest-attributes=TRUE,VmDnsSetting=ZonalOnly,auto-stop-hours=$(AUTO_STOP_HOURS),dev-user=$(DEV_USER),tailscale-hostname=$(TAILSCALE_HOSTNAME),persistent-data-disk=$(PERSISTENT_DATA_DISK),data-disk-name=$(DATA_DISK_NAME)
	@echo ""
	@echo "Instance created. Waiting for bootstrap to complete and Tailscale to connect..."
	@$(MAKE) wait-ready
	@echo ""
	@echo "==> Devbox is READY!"
	@echo "    SSH:     make ssh (or: ssh $(DEV_USER)@$(TAILSCALE_HOSTNAME))"
	@echo "    Web UI:  make web (or: http://$(TAILSCALE_HOSTNAME):8080)"

# Wait for instance to become responsive and show stage progress
wait-ready:
	@echo "==> Tracking bootstrap stages:"
	@last_stage=""; \
	started_at=$$(gcloud compute instances describe $(INSTANCE_NAME) \
		--project=$(PROJECT_ID) \
		--zone=$(ZONE) \
		--format="value(lastStartTimestamp.date(format='%s'))" 2>/dev/null | cut -d. -f1); \
	started_at=$${started_at:-0}; \
	for i in $$(seq 1 120); do \
		attrs=$$(gcloud compute instances get-guest-attributes $(INSTANCE_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) \
			--query-path="devbox/" \
			--format="csv[no-heading](key,value)" 2>/dev/null || true); \
		stage=$$(echo "$$attrs" | awk -F, '$$1 == "stage" { print $$2 }'); \
		boot_epoch=$$(echo "$$attrs" | awk -F, '$$1 == "boot-epoch" { print $$2 }'); \
		if [ -z "$$boot_epoch" ] || [ "$$boot_epoch" -lt "$$started_at" ]; then \
			stage=""; \
		fi; \
		if [ -n "$$stage" ] && [ "$$stage" != "$$last_stage" ]; then \
			echo "    [stage] $$stage"; \
			last_stage="$$stage"; \
		fi; \
		if [ "$$stage" = "ready" ]; then \
			echo "    [stage] bootstrap complete!"; \
			warnings=$$(gcloud compute instances get-guest-attributes $(INSTANCE_NAME) \
				--project=$(PROJECT_ID) \
				--zone=$(ZONE) \
				--query-path="devbox/warnings" \
				--format="value(value)" 2>/dev/null || true); \
			if [ -n "$$warnings" ]; then \
				echo ""; \
				echo "⚠️  WARNINGS during bootstrap:"; \
				echo "    $$warnings"; \
			fi; \
			exit 0; \
		elif [ "$$stage" = "ready-tailscale-failed" ]; then \
			echo ""; \
			echo "❌ [ERROR] Tailscale failed to connect during bootstrap. Run 'make logs' to inspect."; \
			exit 1; \
		elif [ "$$stage" = "ready-no-tailscale" ]; then \
			echo "    [stage] bootstrap complete, but no Tailscale auth key is configured."; \
			exit 0; \
		elif [ "$${stage#failed-}" != "$$stage" ]; then \
			echo ""; \
			echo "❌ [ERROR] Bootstrap failed during stage '$${stage#failed-}'. Run 'make logs' to inspect."; \
			exit 1; \
		fi; \
		sleep 3; \
	done; \
	echo "Timed out waiting for readiness. Run 'make logs' to inspect."; \
	exit 1

# Helper to find current Tailscale IP of the active instance
get-ts-ip = $(shell tailscale status --json 2>/dev/null | jq -r '.Peer[] | select(.HostName | startswith("$(TAILSCALE_HOSTNAME)")) | select(.Online == true) | .TailscaleIPs[0]' | head -n1)

# 5. SSH Access (auto-resolves active Tailscale IP)
ssh:
	@TS_IP="$(call get-ts-ip)"; \
	if [ -n "$$TS_IP" ]; then \
		echo "==> Connecting to $$TS_IP..."; \
		ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null $(DEV_USER)@$$TS_IP; \
	elif tailscale ping -c 1 $(TAILSCALE_HOSTNAME) >/dev/null 2>&1; then \
		echo "==> Connecting via $(TAILSCALE_HOSTNAME)..."; \
		ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null $(DEV_USER)@$(TAILSCALE_HOSTNAME); \
	else \
		echo "==> Tailscale not reachable yet; falling back to gcloud IAP tunnel..."; \
		gcloud compute ssh $(DEV_USER)@$(INSTANCE_NAME) --zone=$(ZONE) --tunnel-through-iap; \
	fi

# 5. Open Web UI (with token hash if WIDEBOI_TOKEN is configured)
web:
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	TOKEN_FRAGMENT=""; \
	if [ -n "$(WIDEBOI_TOKEN)" ]; then \
		TOKEN_FRAGMENT="#token=$(WIDEBOI_TOKEN)"; \
	fi; \
	URL="http://$$TARGET:8080/$$TOKEN_FRAGMENT"; \
	echo "==> Opening Wideboi web UI at $$URL ..."; \
	open "$$URL" 2>/dev/null || xdg-open "$$URL" 2>/dev/null || echo "Open $$URL in your browser."
# 5b. Open the workspace in a local IDE over Remote SSH
# $(1) is the product name for messages; $(2) is the CLI binary to run.
define open_ide
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	REPO_NAME="$(strip $(REPO))"; \
	DIR="$(DEV_HOME)/devel$${REPO_NAME:+/$$REPO_NAME}"; \
	if [ -n "$$REPO_NAME" ] && ! ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=10 $(DEV_USER)@$$TARGET "test -d $$DIR" 2>/dev/null; then \
		echo "❌ [ERROR] $$DIR does not exist on $$TARGET."; \
		exit 1; \
	fi; \
	if ! command -v $(2) >/dev/null 2>&1; then \
		echo "❌ [ERROR] $(2) not found locally. Install $(1) with its Remote - SSH extension, or use 'make ssh'."; \
		exit 1; \
	fi; \
	echo "==> Opening $$DIR on $$TARGET in $(1)..."; \
	$(2) --remote "ssh-remote+$(DEV_USER)@$$TARGET" "$$DIR"
endef

code:
	$(call open_ide,VS Code,code)

cursor:
	$(call open_ide,Cursor,cursor)

# Verify the architecture mapping that startup.sh and scripts/bake.sh apply to
# their download URLs. Runs each script's detection block directly, so a bad
# mapping fails here instead of on a booting instance.
check-arch:
	@set -e; \
	for script in startup.sh scripts/bake.sh; do \
	  echo "==> $$script"; \
	  for pair in "x86_64:amd64:x64:amd64" "amd64:amd64:x64:amd64" "aarch64:arm64:arm64:arm64" "arm64:arm64:arm64:arm64"; do \
	    want_raw=$${pair%%:*}; rest=$${pair#*:}; \
	    want_go=$${rest%%:*}; rest=$${rest#*:}; \
	    want_node=$${rest%%:*}; want_gen=$${rest#*:}; \
	    want="raw=$$want_raw GO_ARCH=$$want_go NODE_ARCH=$$want_node GENERIC_ARCH=$$want_gen"; \
	    got=$$(DEVBOX_ARCH=$$want_raw DEVBOX_PRINT_ARCH=1 bash "$$script"); \
	    if [ "$$got" = "$$want" ]; then \
	      echo "  ok   $$want_raw -> go=$$want_go node=$$want_node generic=$$want_gen"; \
	    else \
	      echo "  FAIL $$want_raw: want [$$want] got [$$got]" >&2; exit 1; \
	    fi; \
	  done; \
	  if DEVBOX_ARCH=riscv64 DEVBOX_PRINT_ARCH=1 bash "$$script" >/dev/null 2>&1; then \
	    echo "  FAIL riscv64 was accepted" >&2; exit 1; \
	  else \
	    echo "  ok   riscv64 rejected"; \
	  fi; \
	done; \
	echo "==> Architecture mapping OK"

# 5c. Report devbox repositories that still hold local work
check-clean:
	@chmod +x scripts/check-unpushed.sh
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	scripts/check-unpushed.sh "$$TARGET" "$(DEV_USER)" "$(DEV_HOME)/devel"


# Upgrade wideboi in-place without dropping sessions or processes
upgrade-wideboi:
	@TS_IP="$(call get-ts-ip)"; \
	TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
	echo "==> Upgrading Wideboi on $$TARGET to latest rolling release..."; \
	ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null $(DEV_USER)@$$TARGET \
		"bash -c 'set -e; \
		TMP_DIR=\$$(mktemp -d); \
		case \$$(uname -m) in \
		  x86_64|amd64) WB_ARCH=amd64 ;; \
		  aarch64|arm64) WB_ARCH=arm64 ;; \
		  *) WB_ARCH=unsupported ;; \
		esac; \
		if [ \$$WB_ARCH = unsupported ]; then echo Unsupported architecture \$$(uname -m) >&2; exit 1; fi; \
		curl -fsSL https://github.com/lmorchard/wideboi/releases/download/rolling/wideboi_rolling_linux_\$$WB_ARCH.tar.gz -o \$$TMP_DIR/wideboi.tar.gz; \
		tar -C \$$TMP_DIR -xzf \$$TMP_DIR/wideboi.tar.gz; \
		sudo install -m 0755 \$$TMP_DIR/wideboi /usr/local/bin/wideboi; \
		wideboi upgrade-server /usr/local/bin/wideboi || systemctl --user restart wideboi.service; \
		rm -rf \$$TMP_DIR; \
		echo \"Wideboi upgraded to:\"; \
		wideboi version'"

# Push local startup.sh to instance metadata (takes effect on next boot)
update-startup: check-project
	gcloud compute instances add-metadata $(INSTANCE_NAME) \
		--project=$(PROJECT_ID) \
		--zone=$(ZONE) \
		--metadata-from-file=startup-script=startup.sh

# Apply all pending updates: startup script, secrets, memories, Wideboi
update: check-project
	@MAKE="$(MAKE)" scripts/update-devbox.sh "$(TAILSCALE_HOSTNAME)" "$(INSTANCE_NAME)" "$(PROJECT_ID)" "$(ZONE)" "$(DEV_USER)"

# 6. Monitor startup logs (stream live serial port output, non-interactive)
logs: check-project
	@echo "==> Streaming live startup logs from $(INSTANCE_NAME) (Ctrl+C to exit)..."
	gcloud compute instances tail-serial-port-output $(INSTANCE_NAME) \
		--project=$(PROJECT_ID) \
		--zone=$(ZONE)

# 7. Check instance status
status: check-project
	gcloud compute instances describe $(INSTANCE_NAME) \
		--project=$(PROJECT_ID) \
		--zone=$(ZONE) \
		--format="table(name,status,machineType.basename(),zone.basename())"

# 8. Temporary stop (compute stops, billing paused)
stop: check-project pull-memories-if-reachable
	gcloud compute instances stop $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --quiet

# 9. Resume stopped instance
start: check-project
	@echo "==> Resuming $(INSTANCE_NAME) in $(ZONE)..."
	gcloud compute instances start $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --quiet
	@echo ""
	@echo "Instance resumed. Waiting for bootstrap to complete and Tailscale to connect..."
	@sleep 5
	@$(MAKE) wait-ready
	@echo ""
	@echo "==> Devbox is READY!"
	@echo "    SSH:     make ssh (or: ssh $(DEV_USER)@$(TAILSCALE_HOSTNAME))"
	@echo "    Web UI:  make web (or: http://$(TAILSCALE_HOSTNAME):8080)"

# 10. Machine sizing & resize controls
resize-low:
	@$(MAKE) resize TYPE=$(MACHINE_TYPE_LOW)

resize-med:
	@$(MAKE) resize TYPE=$(MACHINE_TYPE_MED)

resize-high:
	@$(MAKE) resize TYPE=$(MACHINE_TYPE_HIGH)

resize: check-project
	@TARGET_TYPE="$(TYPE)"; \
	if [ -z "$$TARGET_TYPE" ]; then \
		echo "Error: Machine type not specified."; \
		echo "Usage:   make resize TYPE=<machine-type> (e.g. make resize TYPE=c3d-standard-16)"; \
		echo "Presets: make resize-low  ($(MACHINE_TYPE_LOW))"; \
		echo "         make resize-med  ($(MACHINE_TYPE_MED))"; \
		echo "         make resize-high ($(MACHINE_TYPE_HIGH))"; \
		exit 1; \
	fi; \
	TARGET_TYPE=$$(echo "$$TARGET_TYPE" | tr -d '[:space:]'); \
	echo "==> Target machine type: $$TARGET_TYPE"; \
	if [ -f .env ]; then \
		if grep -q '^MACHINE_TYPE=' .env; then \
			sed -i.bak -E 's/^MACHINE_TYPE=.*/MACHINE_TYPE='$$TARGET_TYPE'/' .env && rm -f .env.bak; \
		else \
			echo "MACHINE_TYPE=$$TARGET_TYPE" >> .env; \
		fi; \
		echo "==> Updated MACHINE_TYPE=$$TARGET_TYPE in .env"; \
	fi; \
	STATUS=$$(gcloud compute instances describe $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --format="value(status)" 2>/dev/null || true); \
	if [ -z "$$STATUS" ]; then \
		echo "==> Instance '$(INSTANCE_NAME)' does not exist. Next 'make up' will launch as $$TARGET_TYPE."; \
		exit 0; \
	fi; \
	CURRENT_TYPE=$$(gcloud compute instances describe $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --format="value(machineType.basename())" 2>/dev/null || true); \
	if [ "$$CURRENT_TYPE" = "$$TARGET_TYPE" ]; then \
		echo "==> Instance '$(INSTANCE_NAME)' is already $$TARGET_TYPE."; \
		exit 0; \
	fi; \
	WAS_RUNNING=0; \
	if [ "$$STATUS" = "RUNNING" ]; then \
		WAS_RUNNING=1; \
		echo "==> Instance '$(INSTANCE_NAME)' is currently RUNNING ($$CURRENT_TYPE)."; \
		echo "==> Stopping instance to resize..."; \
		gcloud compute instances stop $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) --quiet || { \
			echo "❌ Failed to stop $(INSTANCE_NAME)"; exit 1; \
		}; \
	elif [ "$$STATUS" != "TERMINATED" ] && [ "$$STATUS" != "STOPPED" ]; then \
		echo "❌ Instance '$(INSTANCE_NAME)' is in state '$$STATUS'. Wait until it is RUNNING or TERMINATED before resizing."; \
		exit 1; \
	fi; \
	echo "==> Resizing instance from $$CURRENT_TYPE to $$TARGET_TYPE..."; \
	gcloud compute instances set-machine-type $(INSTANCE_NAME) \
		--project=$(PROJECT_ID) \
		--zone=$(ZONE) \
		--machine-type=$$TARGET_TYPE || { \
		echo "❌ Failed to set machine type to $$TARGET_TYPE."; \
		if [ "$$WAS_RUNNING" -eq 1 ]; then \
			echo "==> Attempting to restart instance with original machine type $$CURRENT_TYPE..."; \
			$(MAKE) start; \
		fi; \
		exit 1; \
	}; \
	echo "==> Successfully resized $(INSTANCE_NAME) to $$TARGET_TYPE."; \
	if [ "$$WAS_RUNNING" -eq 1 ]; then \
		echo "==> Restarting instance..."; \
		$(MAKE) start; \
	else \
		echo "==> Instance is stopped. Run 'make start' when ready to resume."; \
	fi

# 11. Delete VM instance (stopping all compute/disk costs)
# Refuses to discard uncommitted or unpushed work without confirmation.
down: check-project pull-memories-if-reachable
	@if gcloud compute instances describe $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) >/dev/null 2>&1; then \
		chmod +x scripts/check-unpushed.sh; \
		TS_IP="$(call get-ts-ip)"; \
		TARGET="$${TS_IP:-$(TAILSCALE_HOSTNAME)}"; \
		echo "==> Checking $$TARGET for local work before teardown..."; \
		scripts/check-unpushed.sh "$$TARGET" "$(DEV_USER)" "$(DEV_HOME)/devel"; \
		status=$$?; \
		if [ "$$status" -eq 1 ]; then \
			if [ "$(FORCE)" = "1" ]; then \
				echo "⚠️  FORCE=1 set; destroying the instance anyway."; \
			else \
				printf "⚠️  Local work above will be lost. Destroy the instance anyway? [y/N]: "; \
				read -r answer; \
				if [ "$$answer" != "y" ] && [ "$$answer" != "Y" ]; then \
					echo "Aborted. Nothing was deleted. Push or copy the work, then run 'make down' again."; \
					exit 1; \
				fi; \
			fi; \
		elif [ "$$status" -eq 2 ]; then \
			echo "⚠️  Could not verify local work; continuing with teardown."; \
		fi; \
	fi
	@echo "==> Terminating $(INSTANCE_NAME)..."
	@gcloud compute instances describe $(INSTANCE_NAME) --project=$(PROJECT_ID) --zone=$(ZONE) >/dev/null 2>&1 && \
		gcloud compute instances delete $(INSTANCE_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) \
			--quiet || echo "Instance '$(INSTANCE_NAME)' does not exist."
	@if [ "$(PERSISTENT_DATA_DISK)" = "true" ]; then \
		echo ""; \
		echo "ℹ️  Persistent data disk '$(DATA_DISK_NAME)' was detached and retained in $(ZONE)."; \
		echo "    Compute billing is paused (\$0.00). Disk storage remains active."; \
		echo "    To delete the disk, run: make delete-data-disk"; \
	fi

# 11b. Migrate existing devbox to persistent data disk without destroying running instance
migrate-to-data-disk: check-project
	@chmod +x scripts/migrate-to-data-disk.sh
	@scripts/migrate-to-data-disk.sh \
		"$(TAILSCALE_HOSTNAME)" \
		"$(INSTANCE_NAME)" \
		"$(PROJECT_ID)" \
		"$(ZONE)" \
		"$(DEV_USER)" \
		"$(DATA_DISK_NAME)" \
		"$(DATA_DISK_SIZE)" \
		"$(DATA_DISK_TYPE)" \
		"$(MIGRATE_DOCKER)"

# 11c. Delete persistent secondary data disk
delete-data-disk: check-project
	@if gcloud compute disks describe $(DATA_DISK_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) >/dev/null 2>&1; then \
		if [ "$(FORCE)" != "1" ]; then \
			printf "⚠️  WARNING: This will permanently delete persistent data disk '$(DATA_DISK_NAME)' in $(ZONE).\n"; \
			printf "All workspace repos, Docker caches, and data will be destroyed.\n"; \
			printf "Are you sure? [y/N]: "; \
			read -r answer; \
			if [ "$$answer" != "y" ] && [ "$$answer" != "Y" ]; then \
				echo "Aborted."; \
				exit 1; \
			fi; \
		fi; \
		echo "==> Deleting persistent data disk '$(DATA_DISK_NAME)' in $(ZONE)..."; \
		gcloud compute disks delete $(DATA_DISK_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) --quiet || exit 1; \
		echo "==> Persistent data disk '$(DATA_DISK_NAME)' deleted."; \
	else \
		echo "==> Persistent data disk '$(DATA_DISK_NAME)' does not exist in $(ZONE)."; \
	fi

# 13. Create point-in-time snapshot of devbox disk(s)
snapshot: check-project
	@DISK_TARGET="$(or $(strip $(DISK)),auto)"; \
	TIMESTAMP=$$(date +%Y%m%d%H%M%S); \
	BASE_NAME="$(or $(strip $(NAME)),$(INSTANCE_NAME))"; \
	BASE_NAME=$$(echo "$$BASE_NAME" | tr '[:upper:]' '[:lower:]' | tr '_' '-' | sed -E 's/[^a-z0-9-]+//g'); \
	BOOT_EXISTS=$$(gcloud compute instances describe $(INSTANCE_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) --format="value(name)" 2>/dev/null || true); \
	DATA_EXISTS=$$(gcloud compute disks describe $(DATA_DISK_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) --format="value(name)" 2>/dev/null || true); \
	if [ -z "$$BOOT_EXISTS" ] && [ -z "$$DATA_EXISTS" ]; then \
		echo "Error: Neither instance '$(INSTANCE_NAME)' nor data disk '$(DATA_DISK_NAME)' exists in $(ZONE)."; \
		exit 1; \
	fi; \
	DO_BOOT=0; \
	DO_DATA=0; \
	if [ "$$DISK_TARGET" = "boot" ]; then \
		DO_BOOT=1; \
	elif [ "$$DISK_TARGET" = "data" ]; then \
		DO_DATA=1; \
	elif [ "$$DISK_TARGET" = "all" ]; then \
		[ -n "$$BOOT_EXISTS" ] && DO_BOOT=1; \
		[ -n "$$DATA_EXISTS" ] && DO_DATA=1; \
	else \
		if [ -n "$$DATA_EXISTS" ]; then \
			DO_DATA=1; \
		elif [ -n "$$BOOT_EXISTS" ]; then \
			DO_BOOT=1; \
		fi; \
	fi; \
	if [ "$$DO_BOOT" -eq 1 ]; then \
		if [ -z "$$BOOT_EXISTS" ]; then \
			echo "Error: Cannot snapshot boot disk; instance '$(INSTANCE_NAME)' does not exist."; \
			exit 1; \
		fi; \
		SNAP_NAME="$$BASE_NAME-boot-$$TIMESTAMP"; \
		echo "==> Snapshotting boot disk '$(INSTANCE_NAME)' -> '$$SNAP_NAME'..."; \
		gcloud compute disks snapshot $(INSTANCE_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) \
			--snapshot-names="$$SNAP_NAME" \
			--labels="managed-by=devbox,instance=$(INSTANCE_NAME),disk-type=boot" || exit 1; \
		echo "    Created boot snapshot: $$SNAP_NAME"; \
	fi; \
	if [ "$$DO_DATA" -eq 1 ]; then \
		if [ -z "$$DATA_EXISTS" ]; then \
			echo "Error: Cannot snapshot data disk; disk '$(DATA_DISK_NAME)' does not exist."; \
			exit 1; \
		fi; \
		SNAP_NAME="$$BASE_NAME-data-$$TIMESTAMP"; \
		echo "==> Snapshotting persistent data disk '$(DATA_DISK_NAME)' -> '$$SNAP_NAME'..."; \
		gcloud compute disks snapshot $(DATA_DISK_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) \
			--snapshot-names="$$SNAP_NAME" \
			--labels="managed-by=devbox,instance=$(INSTANCE_NAME),disk-type=data" || exit 1; \
		echo "    Created data snapshot: $$SNAP_NAME"; \
	fi; \
	echo "==> Snapshot operation complete."

# 14. List devbox snapshots
list-snapshots: check-project
	@if [ "$(ALL)" = "1" ]; then \
		echo "==> All snapshots in project $(PROJECT_ID):"; \
		FILTER_FLAG=""; \
	else \
		echo "==> Devbox-managed snapshots in $(PROJECT_ID):"; \
		FILTER_FLAG="--filter=labels.managed-by=devbox"; \
	fi; \
	gcloud compute snapshots list \
		--project=$(PROJECT_ID) \
		$$FILTER_FLAG \
		--sort-by="~creationTimestamp" \
		--format="table(name,sourceDisk.basename():label=SOURCE_DISK,labels.disk-type:label=TYPE,diskSizeGb:label=DISK_GB,storageBytes.size(unit=B):label=STORAGE,creationTimestamp.date(format='%Y-%m-%d %H:%M'):label=CREATED,status)"

# 15. Restore devbox boot disk or persistent data disk from a snapshot
restore-snapshot: check-project
	@TARGET_SNAP="$(strip $(SNAPSHOT))"; \
	if [ -z "$$TARGET_SNAP" ]; then \
		echo "Error: Snapshot name not specified."; \
		echo "Usage: make restore-snapshot SNAPSHOT=<snapshot-name>"; \
		exit 1; \
	fi; \
	SNAP_INFO=$$(gcloud compute snapshots describe "$$TARGET_SNAP" --project=$(PROJECT_ID) --format="csv[no-heading](name,labels.disk-type,sourceDisk.basename())" 2>/dev/null || true); \
	if [ -z "$$SNAP_INFO" ]; then \
		echo "Error: Snapshot '$$TARGET_SNAP' not found in project $(PROJECT_ID)."; \
		exit 1; \
	fi; \
	DISK_TYPE=$$(echo "$$SNAP_INFO" | cut -d, -f2); \
	SOURCE_DISK=$$(echo "$$SNAP_INFO" | cut -d, -f3); \
	if [ -z "$$DISK_TYPE" ]; then \
		if [ "$$SOURCE_DISK" = "$(DATA_DISK_NAME)" ] || echo "$$SOURCE_DISK" | grep -q 'data$$'; then \
			DISK_TYPE="data"; \
		else \
			DISK_TYPE="boot"; \
		fi; \
	fi; \
	echo "==> Snapshot: $$TARGET_SNAP (detected type: $$DISK_TYPE, source: $${SOURCE_DISK:-unknown})"; \
	if [ "$$DISK_TYPE" = "data" ]; then \
		if gcloud compute disks describe $(DATA_DISK_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) >/dev/null 2>&1; then \
			if [ "$(FORCE)" != "1" ]; then \
				printf "⚠️  WARNING: Persistent data disk '$(DATA_DISK_NAME)' already exists in $(ZONE).\n"; \
				printf "Replacing it with snapshot '$$TARGET_SNAP' will destroy existing data on '$(DATA_DISK_NAME)'.\n"; \
				printf "Are you sure? [y/N]: "; \
				read -r answer; \
				if [ "$$answer" != "y" ] && [ "$$answer" != "Y" ]; then \
					echo "Aborted."; \
					exit 1; \
				fi; \
			fi; \
			echo "==> Deleting existing disk '$(DATA_DISK_NAME)' in $(ZONE)..."; \
			gcloud compute disks delete $(DATA_DISK_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) --quiet || exit 1; \
		fi; \
		echo "==> Restoring persistent data disk '$(DATA_DISK_NAME)' from snapshot '$$TARGET_SNAP' in $(ZONE)..."; \
		gcloud compute disks create $(DATA_DISK_NAME) \
			--project=$(PROJECT_ID) \
			--zone=$(ZONE) \
			--source-snapshot="$$TARGET_SNAP" \
			--type=$(DATA_DISK_TYPE) || exit 1; \
		echo "==> Successfully restored persistent data disk '$(DATA_DISK_NAME)'."; \
		echo "    Run 'make up' to launch the devbox with the restored data disk."; \
	else \
		VM_STATUS=$$(gcloud compute instances describe $(INSTANCE_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) --format="value(status)" 2>/dev/null || true); \
		if [ -n "$$VM_STATUS" ]; then \
			echo "Error: Instance '$(INSTANCE_NAME)' currently exists in $(ZONE) (status: $$VM_STATUS)."; \
			echo "To restore a boot disk snapshot, terminate the existing instance first with 'make down'."; \
			exit 1; \
		fi; \
		echo "==> Restoring instance '$(INSTANCE_NAME)' booting from snapshot '$$TARGET_SNAP'..."; \
		$(MAKE) do-up SOURCE_SNAPSHOT="$$TARGET_SNAP"; \
	fi

# 16. Prune older devbox snapshots (keeps KEEP most recent)
clean-snapshots: check-project
	@KEEP_COUNT="$(or $(strip $(KEEP)),$(SNAPSHOT_KEEP))"; \
	echo "==> Checking for older devbox snapshots to prune (keeping latest $$KEEP_COUNT)..."; \
	SNAPSHOTS=$$(gcloud compute snapshots list \
		--project=$(PROJECT_ID) \
		--filter="labels.managed-by=devbox" \
		--sort-by="~creationTimestamp" \
		--format="value(name)") || { \
		echo "Error: Failed to list snapshots in project $(PROJECT_ID)"; \
		exit 1; \
	}; \
	TOTAL=$$(echo "$$SNAPSHOTS" | grep -v '^$$' | wc -l | tr -d ' '); \
	if [ "$$TOTAL" -le "$$KEEP_COUNT" ]; then \
		echo "==> No older snapshots to clean up (total devbox snapshots: $$TOTAL, keep: $$KEEP_COUNT)."; \
	else \
		KEEP_LIST=$$(echo "$$SNAPSHOTS" | head -n "$$KEEP_COUNT"); \
		PRUNE_LIST=$$(echo "$$SNAPSHOTS" | tail -n +$$(($$KEEP_COUNT + 1))); \
		echo "==> Keeping latest $$KEEP_COUNT snapshot(s):"; \
		for s in $$KEEP_LIST; do echo "    [keep]  $$s"; done; \
		echo "==> Snapshot(s) to delete:"; \
		for s in $$PRUNE_LIST; do echo "    [prune] $$s"; done; \
		if [ "$(FORCE)" != "1" ]; then \
			printf "Delete these older snapshots? [y/N]: "; \
			read -r answer; \
			if [ "$$answer" != "y" ] && [ "$$answer" != "Y" ]; then \
				echo "Aborted."; \
				exit 1; \
			fi; \
		fi; \
		for s in $$PRUNE_LIST; do \
			echo "    - Deleting $$s..."; \
			gcloud compute snapshots delete "$$s" --project=$(PROJECT_ID) --quiet || exit 1; \
		done; \
		echo "==> Snapshot cleanup complete."; \
	fi

# 17. Complete teardown of all devbox infrastructure (VPC, subnet, firewall, SA, data disk)
destroy-infra: down
	@if gcloud compute disks describe $(DATA_DISK_NAME) --zone=$(ZONE) --project=$(PROJECT_ID) >/dev/null 2>&1; then \
		$(MAKE) delete-data-disk FORCE=1; \
	fi
	@echo "==> Deleting firewall rules for $(NETWORK)..."
	@gcloud compute firewall-rules describe $(NETWORK)-allow-internal --project=$(PROJECT_ID) >/dev/null 2>&1 && \
		gcloud compute firewall-rules delete $(NETWORK)-allow-internal --project=$(PROJECT_ID) --quiet || true
	@echo "==> Deleting subnet $(SUBNET)..."
	@gcloud compute networks subnets describe $(SUBNET) --region=$(REGION) --project=$(PROJECT_ID) >/dev/null 2>&1 && \
		gcloud compute networks subnets delete $(SUBNET) --region=$(REGION) --project=$(PROJECT_ID) --quiet || true
	@echo "==> Deleting VPC network $(NETWORK)..."
	@gcloud compute networks describe $(NETWORK) --project=$(PROJECT_ID) >/dev/null 2>&1 && \
		gcloud compute networks delete $(NETWORK) --project=$(PROJECT_ID) --quiet || true
	@echo "==> Deleting service account $(SA_EMAIL)..."
	@gcloud iam service-accounts describe $(SA_EMAIL) --project=$(PROJECT_ID) >/dev/null 2>&1 && \
		gcloud iam service-accounts delete $(SA_EMAIL) --project=$(PROJECT_ID) --quiet || true
	@echo "==> All devbox infrastructure removed."
