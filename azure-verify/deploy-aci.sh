#!/usr/bin/env bash
#
# deploy-aci.sh - verify a Flux system instance where the LEADER runs on Azure
#                 Container Instances (ACI) instead of a VM.
#
# TOPOLOGY
#   flux-mgmt (rank 0, leader)  -> ACI container group (no compute; EXCLUDED)
#   flux-cn1  (rank 1, compute) -> VM in Docker (jobs land here)
#
#   Both brokers run the fluxrm/flux-core container as the image's default
#   fluxuser (uid 1002): ACI cannot set securityContext.runAsUser via the CLI
#   (REST 2021-10-01), and keeping BOTH ranks on the same uid avoids any
#   instance-owner mismatch. The CURVE cert is therefore made readable by uid
#   1002 on both sides.
#
# WHY THE EXTRA PLUMBING (vs deploy.sh)
#   - A VNet-injected ACI group needs its OWN delegated subnet (delegated
#     subnets may contain only container groups) + a NAT gateway for outbound
#     (the only supported egress for VNet ACI; needed to pull the image).
#   - ACI's private IP is not guaranteed stable; flux-cn1 reaches the leader by
#     name via --add-host using the IP discovered after creation. For a durable
#     setup, front it with Azure Private DNS instead.
#
# PREREQUISITES:  az login;  az account set -s <SUB>;  cloud-init.yaml alongside.
# COST:           1x VM + 1x ACI group + NAT gateway + Standard public IP.
#                 Tear down with ./destroy.sh (deletes the whole resource group).
#
# USAGE
#   RG=hugo-flux ./deploy-aci.sh            # prompts once
#   FORCE=1 RG=hugo-flux ./deploy-aci.sh    # skip the prompt
#
set -euo pipefail

# ---- configuration (override via environment) ------------------------------
RG="${RG:-flux-verify-rg}"
LOCATION="${LOCATION:-eastus}"
VM_SIZE="${VM_SIZE:-Standard_D2s_v5}"
ADMIN_USER="${ADMIN_USER:-azureuser}"
UBUNTU_URN="${UBUNTU_URN:-Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest}"
FLUX_IMAGE="${FLUX_IMAGE:-fluxrm/flux-core:jammy}"   # keep in sync with cloud-init.yaml
VNET="${VNET:-flux-vnet}"
VM_SUBNET="${VM_SUBNET:-flux-subnet}"                # normal subnet for the VM
ACI_SUBNET="${ACI_SUBNET:-flux-aci-subnet}"          # delegated to ACI
NATGW="${NATGW:-flux-nat}"
NAT_PIP="${NAT_PIP:-flux-nat-pip}"
PORT="${PORT:-8050}"
FLUX_UID="${FLUX_UID:-1002}"                         # fluxuser in fluxrm/flux-core
TAGS="${TAGS:-purpose=flux-verify ephemeral=true}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLOUD_INIT="$SCRIPT_DIR/cloud-init.yaml"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---- preflight -------------------------------------------------------------
command -v az >/dev/null || die "az CLI not found. Install it, then run 'az login'."
[ -f "$CLOUD_INIT" ] || die "cloud-init.yaml not found next to deploy-aci.sh."
ACCOUNT="$(az account show --query name -o tsv 2>/dev/null)" || die "Not logged in. Run 'az login'."
SUB_ID="$(az account show --query id -o tsv)"

log "Subscription '$ACCOUNT' ($SUB_ID) | region '$LOCATION' | resource group '$RG'"
log "Leader flux-mgmt -> ACI | compute flux-cn1 -> VM ($VM_SIZE)"
if [ "${FORCE:-0}" != "1" ]; then
  read -r -p "Create billable resources (VM + ACI + NAT gateway) here? [y/N] " ans
  case "$ans" in y|Y) ;; *) die "Aborted." ;; esac
fi

# rc <vm> <script-file> -> raw run-command 'message' (stdout+stderr, wrapped)
rc() {
  az vm run-command invoke -g "$RG" -n "$1" --command-id RunShellScript \
     --scripts @"$2" --query 'value[0].message' -o tsv
}
only_stdout() { awk '/\[stdout\]/{f=1;next} /\[stderr\]/{f=0} f'; }

# ---- 1. resource group + network ------------------------------------------
log "Creating resource group + VNet + subnets"
# shellcheck disable=SC2086
az group create -n "$RG" -l "$LOCATION" --tags $TAGS -o none
# shellcheck disable=SC2086
az network vnet create -g "$RG" -n "$VNET" \
   --address-prefixes 10.42.0.0/16 \
   --subnet-name "$VM_SUBNET" --subnet-prefixes 10.42.1.0/24 \
   --tags $TAGS -o none
# Dedicated subnet delegated to ACI (a delegated subnet may hold only container groups).
az network vnet subnet create -g "$RG" --vnet-name "$VNET" -n "$ACI_SUBNET" \
   --address-prefixes 10.42.2.0/24 \
   --delegations Microsoft.ContainerInstance/containerGroups -o none

# ---- 2. NAT gateway (mandatory outbound path for VNet-injected ACI) -------
log "Creating NAT gateway for outbound (image pulls)"
az network public-ip create -g "$RG" -n "$NAT_PIP" \
   --sku Standard --allocation-method Static -o none
az network nat gateway create -g "$RG" -n "$NATGW" \
   --public-ip-addresses "$NAT_PIP" --idle-timeout 10 -o none
# Both subnets egress through the NAT gateway (VM image pull + ACI image pull).
for sn in "$VM_SUBNET" "$ACI_SUBNET"; do
  az network vnet subnet update -g "$RG" --vnet-name "$VNET" -n "$sn" \
     --nat-gateway "$NATGW" -o none
done

# ---- 3. compute VM flux-cn1 (with cloud-init) -----------------------------
if az vm show -g "$RG" -n flux-cn1 --query name -o tsv >/dev/null 2>&1; then
  log "VM flux-cn1 already exists - skipping creation"
else
  log "Creating VM flux-cn1 ($VM_SIZE) - this takes a couple of minutes"
  # shellcheck disable=SC2086
  az vm create -g "$RG" -n flux-cn1 \
     --image "$UBUNTU_URN" --size "$VM_SIZE" \
     --admin-username "$ADMIN_USER" --generate-ssh-keys \
     --vnet-name "$VNET" --subnet "$VM_SUBNET" \
     --public-ip-address "" \
     --computer-name flux-cn1 \
     --custom-data "$CLOUD_INIT" \
     --tags $TAGS -o none
fi

cat > "$TMP/wait.sh" <<'EOF'
cloud-init status --wait || true
systemctl is-active --quiet docker || systemctl start docker
docker --version
test -f /etc/flux/system/conf.d/system.toml && echo "config OK"
EOF
log "Waiting for cloud-init to finish on flux-cn1"
rc flux-cn1 "$TMP/wait.sh" | only_stdout

CN1_IP="$(az vm list-ip-addresses -g "$RG" -n flux-cn1 \
  --query '[0].virtualMachine.network.privateIpAddresses[0]' -o tsv)"
[ -n "$CN1_IP" ] || die "Could not resolve flux-cn1 private IP."
log "flux-cn1 = $CN1_IP"

# ---- 4. shared CURVE cert (generated on the VM, owned by uid $FLUX_UID) ----
# keygen must write as root (the /etc/flux/system mount is root-owned), then we
# chown the cert to uid $FLUX_UID so the fluxuser broker can read it on BOTH
# the VM and (via the secret copy) the ACI leader.
log "Generating CURVE cert on flux-cn1"
cat > "$TMP/gencert.sh" <<EOF
set -e
if [ ! -f /etc/flux/system/curve.cert ]; then
  docker run --rm --user 0:0 -v /etc/flux/system:/etc/flux/system --entrypoint flux ${FLUX_IMAGE} keygen /etc/flux/system/curve.cert
fi
chown ${FLUX_UID}:${FLUX_UID} /etc/flux/system/curve.cert
chmod 600 /etc/flux/system/curve.cert
echo cert-ready
EOF
rc flux-cn1 "$TMP/gencert.sh" | only_stdout

log "Reading cert + config off flux-cn1"
cat > "$TMP/getcert.sh" <<'EOF'
echo __CERT_BEGIN__
base64 /etc/flux/system/curve.cert
echo __CERT_END__
EOF
CERT_B64="$(rc flux-cn1 "$TMP/getcert.sh" \
  | awk '/__CERT_BEGIN__/{f=1;next} /__CERT_END__/{f=0} f' | tr -d '\r\n ')"
[ -n "$CERT_B64" ] || die "Failed to read CURVE cert from flux-cn1."

# ACI config = the shared system.toml with curve_cert repointed to a
# fluxuser-writable path (the ACI broker runs as fluxuser and copies the cert
# there with mode 600 at startup; Flux rejects a group/other-readable cert).
cat > "$TMP/getconf.sh" <<'EOF'
echo __TOML_BEGIN__
base64 /etc/flux/system/conf.d/system.toml
echo __TOML_END__
EOF
rc flux-cn1 "$TMP/getconf.sh" \
  | awk '/__TOML_BEGIN__/{f=1;next} /__TOML_END__/{f=0} f' | tr -d '\r\n ' \
  | base64 -d > "$TMP/system.toml"
[ -s "$TMP/system.toml" ] || die "Failed to read system.toml from flux-cn1."
sed 's#^curve_cert = .*#curve_cert = "/tmp/flux/curve.cert"#' \
  "$TMP/system.toml" > "$TMP/system.aci.toml"
TOML_B64="$(base64 -w0 "$TMP/system.aci.toml")"

# ---- 5. leader flux-mgmt on ACI -------------------------------------------
# Secret volume delivers {system.toml, curve.cert}; the entrypoint copies them
# into fluxuser-writable paths (cert -> 0600) and starts the broker as rank 0.
# -S hostname=flux-mgmt makes bootstrap match the [bootstrap] hosts entry even
# though the ACI container's real hostname differs.
log "Creating ACI container group flux-mgmt (leader)"
ACI_SUBNET_ID="$(az network vnet subnet show -g "$RG" --vnet-name "$VNET" -n "$ACI_SUBNET" --query id -o tsv)"
BROKER_CMD="mkdir -p /tmp/flux/conf.d /tmp/flux/run && cp /mnt/flux/system.toml /tmp/flux/conf.d/system.toml && cp /mnt/flux/curve.cert /tmp/flux/curve.cert && chmod 600 /tmp/flux/curve.cert && exec flux broker -S hostname=flux-mgmt --config-path=/tmp/flux/conf.d -Srundir=/tmp/flux/run -Slocal-uri=local:///tmp/flux/run/local -Sbroker.rc2_none -Sbroker.quorum=1 -Slog-stderr-level=6"
cat > "$TMP/aci.yaml" <<EOF
name: flux-mgmt
apiVersion: '2021-10-01'
location: $LOCATION
properties:
  osType: Linux
  restartPolicy: Always
  subnetIds:
    - id: $ACI_SUBNET_ID
      name: $ACI_SUBNET
  ipAddress:
    type: Private
    ports:
      - protocol: TCP
        port: $PORT
  volumes:
    - name: fluxsecret
      secret:
        system.toml: $TOML_B64
        curve.cert: $CERT_B64
  containers:
    - name: flux-mgmt
      properties:
        image: $FLUX_IMAGE
        command: ["/bin/bash", "-c", "$BROKER_CMD"]
        ports:
          - protocol: TCP
            port: $PORT
        volumeMounts:
          - name: fluxsecret
            mountPath: /mnt/flux
            readOnly: true
        resources:
          requests:
            cpu: 1
            memoryInGB: 1.0
EOF
az container create -g "$RG" --file "$TMP/aci.yaml" -o none

log "Waiting for flux-mgmt to reach Running + resolving its private IP"
for _ in $(seq 1 30); do
  state="$(az container show -g "$RG" -n flux-mgmt --query 'instanceView.state' -o tsv 2>/dev/null || true)"
  [ "$state" = "Running" ] && break
  sleep 6
done
MGMT_IP="$(az container show -g "$RG" -n flux-mgmt --query 'ipAddress.ip' -o tsv)"
[ -n "$MGMT_IP" ] || die "Could not resolve flux-mgmt ACI private IP."
log "flux-mgmt (ACI) = $MGMT_IP   (state: ${state:-unknown})"

# ---- 5b. EESSI software stack on flux-cn1 (CernVM-FS / Approach A) ---------
# Persistent (non-autofs) mount on purpose: the broker is long-running and
# autofs unmounts /cvmfs on idle -> jobs would intermittently lose EESSI.
# Only flux-cn1 needs it; flux-mgmt (ACI leader) is excluded, sidestepping
# ACI's lack of FUSE support.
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
# single-client profile, 10 GB cache, DIRECT (no proxy -> no WPAD) per EESSI docs.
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
log "Setting up EESSI (CernVM-FS) on flux-cn1 - first run installs packages + mounts software.eessi.io"
rc flux-cn1 "$TMP/setup_eessi.sh" | only_stdout

# ---- 6. start the compute broker on flux-cn1 ------------------------------
# fluxuser (uid $FLUX_UID); rundir in /tmp (fluxuser-writable); resolve the
# leader by name via --add-host to the ACI private IP discovered above.
cat > "$TMP/start.sh" <<EOF
set -e
docker rm -f flux 2>/dev/null || true
EESSI_MOUNT=""
if mountpoint -q /cvmfs/software.eessi.io; then EESSI_MOUNT="-v /cvmfs/software.eessi.io:/cvmfs/software.eessi.io:ro"; fi
docker run -d --name flux --user ${FLUX_UID}:${FLUX_UID} --network host --hostname flux-cn1 --restart unless-stopped --add-host flux-mgmt:${MGMT_IP} -v /etc/flux/system:/etc/flux/system:ro \$EESSI_MOUNT --entrypoint /bin/bash ${FLUX_IMAGE} -c 'mkdir -p /tmp/flux/run && exec flux broker --config-path=/etc/flux/system/conf.d -Srundir=/tmp/flux/run -Slocal-uri=local:///tmp/flux/run/local -Sbroker.rc2_none -Sbroker.quorum=1 -Slog-stderr-level=6'
docker ps --filter name=flux --format '{{.Names}} {{.Status}}'
EOF
log "Starting Flux broker on flux-cn1"
rc flux-cn1 "$TMP/start.sh" | only_stdout

# ---- 7. verify E2E routing (leader on ACI -> job lands on flux-cn1) --------
cat > "$TMP/verify.sh" <<'EOF'
FX() { docker exec -e FLUX_URI=local:///tmp/flux/run/local flux flux "$@"; }
echo "### waiting for compute node flux-cn1 to join the instance..."
for _ in $(seq 1 36); do
  if FX resource list -s free -o "{nnodes}" 2>/dev/null | grep -qE '^[1-9]'; then break; fi
  sleep 5
done
echo; echo "### flux uptime:"; FX uptime || true
echo; echo "### flux resource list  (flux-mgmt EXCLUDED; only flux-cn1 appears):"
FX resource list
echo; echo "### PROOF OF ROUTING - 'flux run hostname' must print flux-cn1:"
FX run -N1 -n1 hostname
echo; echo "### submit a job, then show the queue:"
FX submit -N1 -n1 --job-name=demo hostname
sleep 3
FX jobs -a
EOF
log "Verifying job routing (central Flux on ACI -> flux-cn1)"
rc flux-cn1 "$TMP/verify.sh" | only_stdout

log "Leader (ACI) broker log tail:"
az container logs -g "$RG" -n flux-mgmt 2>&1 | tail -n 15 || true

# ---- done ------------------------------------------------------------------
cat <<EOF

============================================================================
 Flux system instance verified (leader on ACI).
   central/leader : flux-mgmt  ACI container group @ $MGMT_IP (rank 0, excluded)
   compute        : flux-cn1   VM @ $CN1_IP (rank 1, jobs land here)

 Submit more work (runs against the central Flux, lands on flux-cn1):
   az vm run-command invoke -g $RG -n flux-cn1 --command-id RunShellScript \\
     --scripts 'docker exec -e FLUX_URI=local:///tmp/flux/run/local flux flux run -N1 hostname'

 Tear everything down:
   ./destroy.sh            (or: az group delete -n $RG --yes --no-wait)
============================================================================
EOF
