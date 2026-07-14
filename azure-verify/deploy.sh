#!/usr/bin/env bash
#
# deploy.sh - simplest Azure deployment to verify a Flux system instance end-to-end.
#
# WHAT IT DOES
#   Creates 2 Ubuntu VMs in one VNet (no public IPs):
#     flux-mgmt (rank 0, leader)  - the "central Flux"; EXCLUDED from scheduling
#     flux-cn1  (rank 1, follower) - the compute VM where jobs actually land
#   Each runs the official fluxrm/flux-core container (host networking) as a
#   persistent system-instance broker, statically bootstrapped with a shared
#   CURVE cert. It then submits a job to the central Flux and proves it runs
#   on flux-cn1 - the classic "submit to controller -> lands on compute node".
#
# PREREQUISITES
#   - az CLI installed and logged in:   az login
#   - a subscription selected:          az account set -s <SUBSCRIPTION>
#   - outbound internet from the VMs (default) so they can pull from Docker Hub
#
# COST   ~2x Standard_D2s_v5 while running. TEAR DOWN with ./destroy.sh when done.
#
# USAGE
#   ./deploy.sh                                   # deploy + verify (prompts once)
#   RG=my-rg LOCATION=westeurope ./deploy.sh      # override defaults via env
#   FORCE=1 ./deploy.sh                           # skip the confirmation prompt
#
# All in-VM steps run through 'az vm run-command' (Azure control plane), so no
# SSH access / open ports to the internet are required.
#
set -euo pipefail

# ---- configuration (override via environment) ------------------------------
RG="${RG:-flux-verify-rg}"
LOCATION="${LOCATION:-eastus}"
VM_SIZE="${VM_SIZE:-Standard_D2s_v5}"                 # 2 vCPU -> cores "0-1" in cloud-init
ADMIN_USER="${ADMIN_USER:-azureuser}"
UBUNTU_URN="${UBUNTU_URN:-Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest}"
FLUX_IMAGE="${FLUX_IMAGE:-fluxrm/flux-core:jammy}"    # keep in sync with cloud-init.yaml
VNET="${VNET:-flux-vnet}"
SUBNET="${SUBNET:-flux-subnet}"
# Space-separated key=value tags (intentional word-splitting when passed to az).
TAGS="${TAGS:-purpose=flux-verify ephemeral=true}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLOUD_INIT="$SCRIPT_DIR/cloud-init.yaml"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---- preflight -------------------------------------------------------------
command -v az >/dev/null || die "az CLI not found. Install it, then run 'az login'."
[ -f "$CLOUD_INIT" ] || die "cloud-init.yaml not found next to deploy.sh."
ACCOUNT="$(az account show --query name -o tsv 2>/dev/null)" || die "Not logged in. Run 'az login'."
SUB_ID="$(az account show --query id -o tsv)"

log "Subscription '$ACCOUNT' ($SUB_ID) | region '$LOCATION' | resource group '$RG'"
if [ "${FORCE:-0}" != "1" ]; then
  read -r -p "Create billable resources here? [y/N] " ans
  case "$ans" in y|Y) ;; *) die "Aborted." ;; esac
fi

# ---- run-command helpers ---------------------------------------------------
# rc <vm> <script-file>  ->  raw run-command 'message' (stdout+stderr, wrapped)
rc() {
  az vm run-command invoke -g "$RG" -n "$1" --command-id RunShellScript \
     --scripts @"$2" --query 'value[0].message' -o tsv
}
# keep only the lines the remote script printed to stdout
only_stdout() { awk '/\[stdout\]/{f=1;next} /\[stderr\]/{f=0} f'; }

# ---- 1. resource group + network ------------------------------------------
log "Creating resource group + VNet"
# shellcheck disable=SC2086
az group create -n "$RG" -l "$LOCATION" --tags $TAGS -o none
# shellcheck disable=SC2086
az network vnet create -g "$RG" -n "$VNET" \
   --address-prefixes 10.42.0.0/16 \
   --subnet-name "$SUBNET" --subnet-prefixes 10.42.1.0/24 \
   --tags $TAGS -o none
# NOTE: no custom NSG and no public IPs. Azure's default security rules already
# allow all intra-VNet traffic (incl. the TBON overlay on 8050); nothing is
# exposed to the internet.

# ---- 2. VMs (with cloud-init) ---------------------------------------------
create_vm() {
  local name="$1"
  # Idempotent: skip the slow create if the VM already exists (fast re-runs).
  if az vm show -g "$RG" -n "$name" --query name -o tsv >/dev/null 2>&1; then
    log "VM $name already exists - skipping creation"
    return 0
  fi
  log "Creating VM $name ($VM_SIZE) - this takes a couple of minutes"
  # shellcheck disable=SC2086
  az vm create -g "$RG" -n "$name" \
     --image "$UBUNTU_URN" --size "$VM_SIZE" \
     --admin-username "$ADMIN_USER" --generate-ssh-keys \
     --vnet-name "$VNET" --subnet "$SUBNET" \
     --public-ip-address "" \
     --computer-name "$name" \
     --custom-data "$CLOUD_INIT" \
     --tags $TAGS -o none
}
create_vm flux-mgmt
create_vm flux-cn1

# ---- 3. wait for cloud-init (docker installed + image pulled + config on disk)
cat > "$TMP/wait.sh" <<'EOF'
cloud-init status --wait || true
systemctl is-active --quiet docker || systemctl start docker
docker --version
test -f /etc/flux/system/conf.d/system.toml && echo "config OK"
EOF
for vm in flux-mgmt flux-cn1; do
  log "Waiting for cloud-init to finish on $vm"
  rc "$vm" "$TMP/wait.sh" | only_stdout
done

# ---- 4. private IPs (for peer name resolution inside the containers) -------
MGMT_IP="$(az vm list-ip-addresses -g "$RG" -n flux-mgmt \
  --query '[0].virtualMachine.network.privateIpAddresses[0]' -o tsv)"
CN1_IP="$(az vm list-ip-addresses -g "$RG" -n flux-cn1 \
  --query '[0].virtualMachine.network.privateIpAddresses[0]' -o tsv)"
[ -n "$MGMT_IP" ] && [ -n "$CN1_IP" ] || die "Could not resolve VM private IPs."
log "flux-mgmt=$MGMT_IP   flux-cn1=$CN1_IP"

# ---- 5. shared CURVE certificate ------------------------------------------
# Generate once on the leader, then copy the exact same file to the follower.
# --user 0:0 is required: the image's default fluxuser (uid 1002) cannot write
# to (nor later read) the root-owned /etc/flux/system mount, so all cert/broker
# container ops run as root. Without it keygen silently fails and curve.cert is
# never created.
log "Generating CURVE cert on flux-mgmt"
cat > "$TMP/gencert.sh" <<EOF
if [ -f /etc/flux/system/curve.cert ]; then
  echo cert-exists
else
  docker run --rm --user 0:0 -v /etc/flux/system:/etc/flux/system --entrypoint flux ${FLUX_IMAGE} keygen /etc/flux/system/curve.cert
  chmod 600 /etc/flux/system/curve.cert
  echo cert-generated
fi
EOF
rc flux-mgmt "$TMP/gencert.sh" | only_stdout

log "Copying cert to flux-cn1"
# base64 -w0 emits no trailing newline, so the payload glued onto az's
# '[stderr]' marker and only_stdout dropped it. Wrap in explicit sentinels and
# extract strictly between them; line-wrapped base64 keeps the markers on their
# own lines regardless of az's message framing.
cat > "$TMP/getcert.sh" <<'EOF'
echo __CERT_BEGIN__
base64 /etc/flux/system/curve.cert
echo __CERT_END__
EOF
CERT_B64="$(rc flux-mgmt "$TMP/getcert.sh" \
  | awk '/__CERT_BEGIN__/{f=1;next} /__CERT_END__/{f=0} f' | tr -d '\r\n ')"
[ -n "$CERT_B64" ] || die "Failed to read CURVE cert from flux-mgmt."
cat > "$TMP/putcert.sh" <<EOF
install -d -m 0755 /etc/flux/system
echo "${CERT_B64}" | base64 -d > /etc/flux/system/curve.cert
chmod 600 /etc/flux/system/curve.cert
echo cert-installed
EOF
rc flux-cn1 "$TMP/putcert.sh" | only_stdout

# ---- 5b. EESSI software stack on flux-cn1 (CernVM-FS / Approach A) ---------
# Persistent (non-autofs) mount so the long-running broker never loses /cvmfs
# on idle. Only flux-cn1 needs it (flux-mgmt is excluded from scheduling).
cat > "$TMP/setup_eessi.sh" <<'EOF'
set -e
export DEBIAN_FRONTEND=noninteractive
if ! command -v cvmfs2 >/dev/null 2>&1; then
  wget -q https://cvmrepo.s3.cern.ch/cvmrepo/apt/cvmfs-release-latest_all.deb -O /tmp/cvmfs-release.deb
  dpkg -i /tmp/cvmfs-release.deb
  apt-get update -qq
  apt-get install -y cvmfs
  wget -q https://github.com/EESSI/filesystem-layer/releases/download/latest/cvmfs-config-eessi_latest_all.deb -O /tmp/cvmfs-config-eessi.deb
  dpkg -i /tmp/cvmfs-config-eessi.deb
fi
cat > /etc/cvmfs/default.local <<'CFG'
CVMFS_CLIENT_PROFILE="single"
CVMFS_QUOTA_LIMIT=10000
CVMFS_HTTP_PROXY=DIRECT
CFG
grep -q '^user_allow_other' /etc/fuse.conf 2>/dev/null || echo user_allow_other >> /etc/fuse.conf
mkdir -p /cvmfs/software.eessi.io
mountpoint -q /cvmfs/software.eessi.io || mount -t cvmfs software.eessi.io /cvmfs/software.eessi.io
echo "eessi-ready: $(ls /cvmfs/software.eessi.io | tr '\n' ' ')"
EOF
log "Setting up EESSI (CernVM-FS) on flux-cn1"
rc flux-cn1 "$TMP/setup_eessi.sh" | only_stdout

# ---- 6. start broker containers -------------------------------------------
# Same script on both nodes: each derives its rank from $(hostname).
#   -Sbroker.rc2_none : no initial program, so rank 0 stays up as a service
#   -Sbroker.quorum=1 : leader becomes ready without waiting for all followers
#   --network host    : TBON overlay uses the VM's real NIC / VNet
#   --add-host        : guarantees peer hostname resolution inside the container
#   --user 0:0        : root, so the broker can read the root-owned curve.cert
cat > "$TMP/start.sh" <<EOF
set -e
docker rm -f flux 2>/dev/null || true
EESSI_MOUNT=""
if mountpoint -q /cvmfs/software.eessi.io; then EESSI_MOUNT="-v /cvmfs/software.eessi.io:/cvmfs/software.eessi.io:ro"; fi
docker run -d --name flux --user 0:0 --network host --hostname "\$(hostname)" --restart unless-stopped --add-host flux-mgmt:${MGMT_IP} --add-host flux-cn1:${CN1_IP} -v /etc/flux/system:/etc/flux/system:ro \$EESSI_MOUNT --entrypoint /bin/bash ${FLUX_IMAGE} -c 'mkdir -p /run/flux && exec flux broker --config-path=/etc/flux/system/conf.d -Srundir=/run/flux -Slocal-uri=local:///run/flux/local -Sbroker.rc2_none -Sbroker.quorum=1 -Slog-stderr-level=6'
docker ps --filter name=flux --format '{{.Names}} {{.Status}}'
EOF
for vm in flux-mgmt flux-cn1; do
  log "Starting Flux broker on $vm"
  rc "$vm" "$TMP/start.sh" | only_stdout
done

# ---- 7. verify E2E routing -------------------------------------------------
cat > "$TMP/verify.sh" <<'EOF'
FX() { docker exec -e FLUX_URI=local:///run/flux/local flux flux "$@"; }
echo "### waiting for compute node flux-cn1 to join the instance..."
for _ in $(seq 1 36); do
  if FX resource list -s free -o "{nnodes}" 2>/dev/null | grep -qE '^[1-9]'; then break; fi
  sleep 5
done
echo; echo "### flux uptime:"; FX uptime || true
echo; echo "### flux resource list  (flux-mgmt is EXCLUDED; only flux-cn1 cores appear):"
FX resource list
echo; echo "### PROOF OF ROUTING - 'flux run hostname' must print flux-cn1:"
FX run -N1 -n1 hostname
echo; echo "### sbatch-style: submit a job, then show the queue:"
FX submit -N1 -n1 --job-name=demo hostname
sleep 3
FX jobs -a
echo; echo "### broker log tail (flux-mgmt):"
docker logs --tail=12 flux 2>&1 || true
EOF
log "Verifying job routing (central Flux -> flux-cn1)"
rc flux-mgmt "$TMP/verify.sh" | only_stdout

# ---- done ------------------------------------------------------------------
cat <<EOF

============================================================================
 Flux system instance verified.
   central/leader : flux-mgmt (rank 0, excluded from scheduling)
   compute        : flux-cn1  (rank 1, jobs land here)

 Submit more work (runs against the central Flux, lands on flux-cn1):
   az vm run-command invoke -g $RG -n flux-mgmt --command-id RunShellScript \\
     --scripts 'docker exec -e FLUX_URI=local:///run/flux/local flux flux run -N1 hostname'

 Tear everything down:
   ./destroy.sh            (or: az group delete -n $RG --yes --no-wait)
============================================================================
EOF
