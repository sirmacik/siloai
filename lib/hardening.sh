#!/usr/bin/env bash

siloai_hardening_check() {
  local runtime="$1" info
  [ "${DATA_HARDEN:-false}" = true ] || return 0
  [ "$(uname -s)" = Linux ] && [ "$(id -u)" != 0 ] || {
    echo 'siloai: runtime hardening requires an unprivileged Linux launcher' >&2; return 2;
  }
  [ -z "${SILOAI_DRYRUN:-}" ] || return 0
  case "$runtime" in
    podman)
      info="$(podman info --format '{{.Host.Security.Rootless}} {{.Host.CgroupsVersion}}')" || return
      [ "$info" = 'true v2' ] || { echo 'siloai: hardening requires rootless Podman with cgroup v2' >&2; return 2; }
      ;;
    docker)
      info="$(docker info --format '{{json .}}')" || return
      jq -e '. as $v
        | def flag($f): if ($v | has($f)) then $v[$f] else $v[$f | sub("Cpu"; "CPU")] end;
        ([$v.SecurityOptions[]? | select(type == "string" and contains("rootless"))] | length > 0)
        and (($v.CgroupVersion | tostring) == "2") and ($v.CgroupDriver == "systemd")
        and (["MemoryLimit", "PidsLimit", "CpuCfsQuota", "CpuCfsPeriod"] | all(flag(.) == true))' <<< "$info" >/dev/null || {
        echo 'siloai: hardened Docker needs rootless cgroup v2/systemd and memory/pids/CPU controllers' >&2; return 2;
      }
      ;;
    vm) ;;
    *) echo 'siloai: runtime hardening unavailable on this adapter' >&2; return 2 ;;
  esac
}

# siloai_hardening_run_args <runtime> — sets HARDEN_RUN_ARGS to the container flags of a hardened launch.
siloai_hardening_run_args() {
  HARDEN_RUN_ARGS=( --read-only --cap-drop=ALL --security-opt=no-new-privileges
    --pids-limit=256 --memory=4g --cpus=2
    --tmpfs /tmp:rw,nosuid,nodev,noexec,size=256m
    --tmpfs /run:rw,nosuid,nodev,noexec,size=64m )
  if [ "$1" = podman ] && [ -r /sys/fs/selinux/enforce ] && [ "$(cat /sys/fs/selinux/enforce)" = 1 ]; then
    echo 'siloai: hardened project mounts on enforcing SELinux need a verified snapshot labeling adapter' >&2; return 2
  fi
}
