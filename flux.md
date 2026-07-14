# Flux-on-Azure verify — engineering notes

Running log for the 2-VM Flux system-instance end-to-end verification under `azure-verify/`.

## Goal

Prove the classic "submit to the central controller, job lands on a compute node" flow with a real Flux system instance on Azure:

- **flux-mgmt** — rank 0 leader, the "central Flux", *excluded* from scheduling
- **flux-cn1** — rank 1 follower, the compute node where jobs actually land

Each VM runs the official `fluxrm/flux-core:jammy` container (host networking) as a persistent broker, statically bootstrapped with a shared CURVE cert. All in-VM steps go through `az vm run-command` — no SSH, no public IPs, nothing exposed to the internet.

## Artifacts (`azure-verify/`)

| File | Role |
|------|------|
| `cloud-init.yaml` | installs Docker, pre-pulls the image, writes `/etc/flux/system/conf.d/system.toml` (bootstrap + resource) |
| `deploy.sh` | az orchestration: RG/VNet/2 VMs -> CURVE cert exchange -> start brokers -> self-verify routing |
| `deploy-aci.sh` | same E2E, but the leader (flux-mgmt) runs on **ACI** instead of a VM; adds a delegated ACI subnet + NAT gateway |
| `destroy.sh` | `az group delete` teardown |

The top-level **`azflux`** CLI (repo root) is the single entrypoint that wraps these
scripts and drives the running cluster.

## Driving the cluster with `azflux`

`azflux` (repo root; Python 3 stdlib, no dependencies) provisions the cluster by wrapping
the `azure-verify/*.sh` scripts, and forwards every other command to `flux` on the compute
node via `az vm run-command` (no SSH, no public IPs) - so it behaves as if you were logged
into the cluster:

```
./azflux deploy [--topology aci|vm] [-y]   # provision (wraps deploy-aci.sh / deploy.sh)
./azflux run -N1 -n1 hostname              # -> flux-cn1   (ANY flux subcommand works)
./azflux submit --job-name=j hostname
./azflux jobs -a   ;   ./azflux uptime   ;   ./azflux resource list
./azflux status                            # target + ACI leader state + uptime + resources
./azflux destroy [-y]                      # tear down the whole resource group
```

- **Passthrough**: anything that isn't `deploy`/`destroy`/`status`/`help` runs as `flux ...`
  on flux-cn1; `flux` stdout/stderr and exit codes propagate, and `azflux <cmd> --help` shows
  flux's own options. Verified live: `run hostname` -> `flux-cn1`, plus `submit` / `jobs -a`.
- **Config** resolves flag > env > default: `--rg`/`AZFLUX_RG` (`hugo-flux`),
  `--vm`/`AZFLUX_VM` (`flux-cn1`), `--container`/`AZFLUX_CONTAINER` (`flux`),
  `--flux-uri`/`AZFLUX_FLUX_URI` (`local:///tmp/flux/run/local`; the all-VM topology uses
  `local:///run/flux/local`), `--subscription`/`AZFLUX_SUBSCRIPTION`.
- **Latency**: each proxied command is one `az vm run-command` round-trip (a few seconds).

## Live environment (as of 2026-07-14)

- Account: `<your-azure-account>`
- Subscription: `<your-subscription>`
- Resource group: **`hugo-flux`** (region `eastus`)
- Topology: **leader on ACI** — the env was rebuilt from the 2-VM phase by `deploy-aci.sh`
  - `flux-cn1`  — `Standard_D2s_v5` VM (rank 1, compute; jobs land here), subnet `10.42.1.0/24`
  - `flux-mgmt` — ACI container group (rank 0, leader; **excluded**), delegated subnet `10.42.2.0/24`
  - `flux-nat` NAT gateway (+ `flux-nat-pip`) — outbound path for VNet-injected ACI + VM image pulls
- Image: `fluxrm/flux-core:jammy` on both the VM (Docker) and the ACI container
- EESSI: `software.eessi.io` (CernVM-FS) mounted on flux-cn1 + bind-mounted into the broker; usable from Flux jobs (see "EESSI on the compute node")
- State: **VERIFIED** — both brokers up (`size 2`), job routing proven (see "Status: VERIFIED (ACI leader)").

> COST: 1 VM + 1 ACI group + NAT gateway (Standard public IP) are live. Tear down with `azure-verify/destroy.sh`.
> The earlier all-VM proof (below) ran first; the group was then rebuilt for the ACI topology.

## Bugs found & fixed

The deploy died twice at the cert-copy step. My predecessor blamed `base64 -w0`; that
was a real robustness bug but **not** the actual cause. Empirical diagnosis on the live
VMs found **three** real root causes, all downstream of one fact: the `fluxrm/flux-core`
container runs as **`fluxuser` (uid 1002)**, not root, while `/etc/flux/system` is `root:root`.

1. **Non-ASCII em-dash crashed `az`** (latin-1 locale) while reading `--custom-data`, before
   any VM was created. Fix: stripped all files to pure ASCII; guarded by a
   `grep -P '[^\x00-\x7F]'` check that must stay empty.

2. **keygen never created the cert — REAL cause of the cert-copy failure.** `flux keygen`
   ran as fluxuser and got `Permission denied` on the root-owned mount. `gencert.sh` had no
   `set -e`, so it still printed `cert-generated` while `only_stdout` hid the stderr — the
   step "succeeded" but the cert never existed -> `getcert` empty -> `die`.
   **Fix: `docker run --user 0:0` for keygen.**

3. **broker couldn't read the cert.** curve.cert is `root:root 0600`; the broker also ran as
   fluxuser (read-only mount) -> unreadable. **Fix: `docker run --user 0:0` for the broker.**

4. **`R` didn't cover every rank.** `resource.config` listed only `flux-cn1`, but `[bootstrap]`
   declares 2 hosts, so the resource module aborted `rc1` with
   `reranking R: Number of hosts (2) is greater than node count (1)`. An excluded node still
   needs a resource entry. **Fix: `hosts = "flux-mgmt,flux-cn1"`.**

5. **Wrong core count.** `cores = "0-1"`, but `D2s_v5` = 2 vCPUs = **1 core / 2 threads**
   (hwloc sees `core0` only), so nodes were drained for "missing core1".
   **Fix: `cores = "0"`.**

6. **`base64 -w0` cert extraction (robustness, not the cause).** Kept the sentinel +
   line-wrapped base64 fix anyway — strictly more robust against az's `[stdout]`/`[stderr]`
   framing.

## Idempotency hardening

- `create_vm`: `az vm show` guard -> skip the slow create if the VM already exists.
- cert generation: skip `keygen` if the cert already exists.
- cloud-init already ran with the OLD toml, so the corrected `system.toml` was pushed to both
  live VMs (byte-identical to the cloud-init copy) instead of rebuilding from scratch.

## Status: VERIFIED (2026-07-14)

E2E PASSED on re-run `FORCE=1 RG=hugo-flux ./deploy.sh`:

```
### PROOF OF ROUTING - 'flux run hostname' must print flux-cn1:
flux-cn1
     STATE NNODES NCORES NGPUS NODELIST
      free      1      1     0 flux-cn1      <- only cn1's 1 core; flux-mgmt excluded
```

- `flux run hostname` -> `flux-cn1`; both submitted jobs completed (`CD`) on flux-cn1.
- `flux uptime`: `size 2`; `sched-simple` ready with `Rv1 rank1/core0`.

> NOTE (historical): this all-VM phase ran first in `hugo-flux`; its 2 VMs were replaced
> when the group was rebuilt into the ACI topology. Current live resources + cost are in
> "Live environment" above; tear down with `azure-verify/destroy.sh`.

## Status: VERIFIED (ACI leader) (2026-07-14)

flux-mgmt does zero compute (it's `exclude`d), so its VM was replaced with an Azure
Container Instances (ACI) container group. Deployed and proven E2E by
`FORCE=1 RG=hugo-flux ./deploy-aci.sh`:

```
### PROOF OF ROUTING - 'flux run hostname' must print flux-cn1:
flux-cn1
     STATE NNODES NCORES NGPUS NODELIST
      free      1      1     0 flux-cn1      <- only cn1's core; flux-mgmt (ACI, rank 0) excluded
```

- `flux run hostname` -> `flux-cn1`; two submitted demo jobs completed (`CD`) on flux-cn1.
- `flux uptime`: `size 2` (ACI leader rank 0 + VM compute rank 1 both joined); `1 drained`
  = rank 0 flux-mgmt, the excluded leader (harmless - see quirk below).
- ACI leader broker reached the `run` state: `quorum-full: quorum->run`,
  `online: flux-mgmt (ranks 0)`, `sched-simple ready ... Rv1 rank1/core0`.
- ACI container group: `Running`, 0 restarts, private IP in the delegated subnet (`10.42.2.0/24`).

**Key pivot from the pre-deploy plan: NO `runAsUser`.** The plan assumed the ACI broker
would run as root (`securityContext.runAsUser = 0`) to fix cert perms. That is NOT possible:
ACI does not expose `runAsUser` through the CLI / REST `2021-10-01`. So BOTH brokers run as
the image's default **`fluxuser` (uid 1002)** instead. This is safe because Flux
authenticates ranks with the shared CURVE cert, not by uid - it does not compare uids across
ranks - so a non-root, both-fluxuser instance is fully supported.

**Flux config changes (vs the all-VM deploy)**
- Hostname: ACI can't set the OS hostname, but Flux matches `[bootstrap] hosts` against the
  broker `hostname` attribute, which is overridable: `flux broker -S hostname=flux-mgmt`
  (broker.c:313-320; a `-S` attr, NOT an env var).
- Bind: `default_bind = "tcp://eth0:%p"` -> `"tcp://*:%p"` (the ACI NIC isn't named eth0).
- Cert perms: the CURVE cert is generated on the VM and `chown`ed to uid 1002 (`chmod 600`).
  It's delivered to ACI via a secret volume (read-only + world-readable), so the ACI
  entrypoint copies it to a private fluxuser path and `chmod 600`s it before starting the
  broker - Flux rejects a group/other-readable curve.cert (overlay.c:1869-1872, EPERM). The
  ACI `system.toml` repoints `curve_cert` to that private path (`/tmp/flux/curve.cert`).

**ACI plumbing (vs the all-VM deploy)**
- VNet-inject the group into a DEDICATED subnet delegated to
  `Microsoft.ContainerInstance/containerGroups` (10.42.2.0/24; a delegated subnet may hold
  only container groups, so it can't share flux-cn1's subnet).
- NAT gateway on both subnets for outbound image pull (the only supported egress for
  VNet-injected ACI).
- Expose TCP 8050 (outside ACI's reserved ranges).
- Name resolution: the ACI private IP is NOT stable across restart/maintenance. flux-cn1
  reaches the leader by name via `docker --add-host flux-mgmt:<ip>` using the IP discovered
  after creation; for a durable setup front it with an Azure Private DNS A-record.

**Observed quirk (harmless)**: rank 0 was auto-`drained` because the resource module compares
the container's real OS hostname (`SandboxHost-...`) against `flux-mgmt`. Since rank 0 is the
excluded leader, a drained rank 0 does not affect routing to rank 1.

**Reliability caveat**: rank 0 is the instance's single point of failure, and ACI takes
maintenance-driven restarts (with IP changes) more readily than a VM. Fine for verify/dev; a
downgrade for anything long-lived. A tiny B-series VM (e.g. B1ms/B2s) is the cheaper-than-D2s,
more-stable middle ground if cost is the only driver. Connection direction favors ACI:
children (flux-cn1) initiate TCP *up* to the parent, so the ACI leader only needs inbound
8050 - it never dials out to the compute nodes.

## EESSI on the compute node (Approach A) - VERIFIED (2026-07-14)

The EESSI scientific-software stack (delivered over CernVM-FS, repo `software.eessi.io`) is
available to Flux jobs on flux-cn1. `deploy-aci.sh` / `deploy.sh` provision it (step 5b) and
bind it into the broker container. Only the compute node needs it: flux-mgmt is `exclude`d and
runs on ACI (no FUSE), so EESSI lives solely on the VM - which sidesteps ACI entirely.

**Setup (per EESSI native-install docs)**
- Install `cvmfs` + `cvmfs-config-eessi`; write `/etc/cvmfs/default.local` with
  `CVMFS_CLIENT_PROFILE="single"`, `CVMFS_QUOTA_LIMIT=10000`, `CVMFS_HTTP_PROXY=DIRECT`
  (no proxy -> no WPAD). Outbound to the Stratum-1 servers uses the existing NAT gateway.
- **Persistent (non-autofs) mount on purpose**: `mount -t cvmfs software.eessi.io
  /cvmfs/software.eessi.io` (+ `user_allow_other` so the uid-1002 broker reads it across the
  bind). The broker is long-running; autofs unmounts /cvmfs on idle, so jobs would
  intermittently lose EESSI. `cvmfs_config setup` is NOT run (it configures autofs).
- Bind the repo into the broker: `-v /cvmfs/software.eessi.io:/cvmfs/software.eessi.io:ro`
  (added conditionally, only when the host has it mounted - so flux-mgmt/ACI is unaffected).

**Verified E2E (leader on ACI -> job lands on flux-cn1)**

```
$ azflux run bash -c 'source /cvmfs/software.eessi.io/versions/2023.06/init/bash; module load archspec; archspec cpu'
Found EESSI repo @ /cvmfs/software.eessi.io/versions/2023.06!
archdetect says x86_64/intel/icelake        <- D2s_v5 -> arch-optimized build auto-selected
Environment set up to use EESSI (2023.06), have fun!
icelake                                      <- real EESSI module loaded + run from CVMFS
```

- `module avail` enumerates the full stack (AmberTools, Armadillo, arpack-ng, archspec, ...).
- `which archspec` -> `.../x86_64/intel/icelake/software/archspec/0.2.5-GCCcore-12.3.0/bin/archspec`.
- Versions mounted: `2023.06`, `2025.06`, `2026.06` - pin one in `.../versions/<ver>/init/bash`.

**Use it**

```
azflux run bash -c 'source /cvmfs/software.eessi.io/versions/2023.06/init/bash && module load <pkg> && <cmd>'
```

**Scale / durability notes**
- The `single` profile has no Squid proxy; for >1 compute node add a Squid (`CVMFS_HTTP_PROXY`)
  so nodes share cache and spare the Stratum-1 servers.
- The manual mount is not in `/etc/fstab`, so a VM reboot needs a re-mount (re-running the
  deploy script's step 5b restores it). The 10 GB CVMFS cache lives in `/var/lib/cvmfs`.
