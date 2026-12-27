#!/usr/bin/env bash
# Topology, preflight budgets and the defaults of a new instance.
# shellcheck disable=SC2034
profile_settings() {
  case $1 in
    lite) WORKERS=1 NEED_MEM_MIB=8192 ;;
    full) WORKERS=2 NEED_MEM_MIB=12288 ;;
    *) die "unknown profile '$1' (expected lite or full)" ;;
  esac
  # 15 GiB must stay free after a cluster and its images are created.
  NEED_DISK_GIB=30
}

# The only place where these defaults are defined.
instance_defaults() {
  PROFILE=${REQUESTED_PROFILE:-full}
  HTTP_PORT=${HTTP_PORT:-18080}
  POD_CIDR=${POD_CIDR:-10.201.0.0/16}
  SERVICE_CIDR=${SERVICE_CIDR:-10.202.0.0/16}
}
