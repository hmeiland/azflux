#!/usr/bin/env bash
#
# destroy.sh - delete everything created by deploy.sh (the whole resource group).
#
# USAGE
#   ./destroy.sh                 # prompts once, then deletes RG in the background
#   RG=my-rg ./destroy.sh        # target a non-default resource group
#   FORCE=1 ./destroy.sh         # skip the confirmation prompt
#
set -euo pipefail

RG="${RG:-flux-verify-rg}"

command -v az >/dev/null || { printf 'ERROR: az CLI not found.\n' >&2; exit 1; }
az account show >/dev/null 2>&1 || { printf "ERROR: not logged in. Run 'az login'.\n" >&2; exit 1; }
az group show -n "$RG" >/dev/null 2>&1 || { printf "Resource group '%s' does not exist. Nothing to do.\n" "$RG"; exit 0; }

if [ "${FORCE:-0}" != "1" ]; then
  read -r -p "Delete resource group '$RG' and ALL its resources? [y/N] " ans
  case "$ans" in y|Y) ;; *) printf 'Aborted.\n'; exit 1 ;; esac
fi

printf "Deleting resource group '%s' (running in the background)...\n" "$RG"
az group delete -n "$RG" --yes --no-wait
printf "Submitted. Check status with: az group show -n %s\n" "$RG"
