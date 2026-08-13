#!/usr/bin/env bash

siloai_vm_reconnect() {
  if [ -n "$REG" ] && [ -f "$REG" ] && [ -z "${SILOAI_SESSION_NEW:-}" ]; then
    rport="$(siloai_reg_get "$REG" ssh_port)"
    reg_rc=0; siloai_vm_qemu_live "$REG" || reg_rc=$?
    if [ "$reg_rc" = 0 ] && [ -n "$rport" ]; then
      RSSH=(-i "$KEY" -p "$rport" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=4 -o LogLevel=ERROR)
      if ssh "${RSSH[@]}" "$SSH_USER@127.0.0.1" true 2>/dev/null; then
        echo "[silo-vm] reconnecting to live $canon VM (port $rport)…" >&2
        if [ "${#MASK_ARGS[@]}" -gt 0 ] && ! ssh "${RSSH[@]}" "$SSH_USER@127.0.0.1" \
             "/opt/siloai/bin/silo-vm-run --masks-only $(printf '%q ' "${MASK_ARGS[@]}")"; then
          echo "silo-vm: could not hide the flagged project home caches in the live VM; not reconnecting" >&2
          exit 2
        fi
        if [ -n "${SILOAI_VM_EXEC:-}" ]; then
          # WARN: under set -e a bare `ssh …; xrc=$?` exits on a non-zero rc before the keep/poweroff decision.
          xrc=0
          # WARN: a prefix of the guest's own PATH, unlike SILOAI_CONTAINER_PATH (a complete container PATH with
          # ~/.local/bin first); replacing one with the other would change what the exec seam finds.
          ssh "${RSSH[@]}" "$SSH_USER@127.0.0.1" "export TERM=xterm-256color PATH=/opt/npm-global/bin:/opt/siloai/bin:/opt/mise/shims:/usr/local/bin:\$PATH MISE_DATA_DIR=/opt/mise MISE_CONFIG_DIR=/etc/mise; cd $(printf %q "$PWD") 2>/dev/null || cd /home/dev; ${SILOAI_VM_EXEC}" || xrc=$?
          if [ "${SILOAI_VM_EXEC_KEEP:-1}" != 1 ]; then
            ssh "${RSSH[@]}" "$SSH_USER@127.0.0.1" 'sudo poweroff' 2>/dev/null || true
            siloai_vm_end_session "$REG" || [ "$xrc" != 0 ] || xrc=2
          fi
          exit "$xrc"
        fi
        xrc=0
        ssh -t "${RSSH[@]}" "$SSH_USER@127.0.0.1" "export TERM=xterm-256color; tmux attach -t $(printf %q "$agent") 2>/dev/null || tmux new -A -s $(printf %q "$agent")" || xrc=$?
        if ssh "${RSSH[@]}" "$SSH_USER@127.0.0.1" "tmux has-session -t $(printf %q "$agent")" 2>/dev/null; then
          echo "[silo-vm] detached — VM left running (silo ls)" >&2
          exit 0
        fi
        echo "[silo-vm] agent exited (ssh rc=$xrc) — powering off VM" >&2
        ssh "${RSSH[@]}" "$SSH_USER@127.0.0.1" 'sudo poweroff' 2>/dev/null || true
        siloai_vm_end_session "$REG" || [ "$xrc" != 0 ] || xrc=2
        exit "$xrc"
      fi
    fi
    if [ "$reg_rc" = 2 ]; then
      echo "silo-vm: the recorded QEMU of this session cannot be inspected; not starting a second VM (silo ls)" >&2
      exit 2
    fi
    rm -f "$REG"
  fi
}

siloai_vm_register() {
  local entry
  if [ "$persist" != never ]; then
    # WHY: jq quotes every string, so a project path holding a quote or a backslash still gives a readable entry.
    # WARN: built before QEMU is disowned; a failed entry ends the launch, and the exit trap stops the unregistered VM.
    entry="$(jq -cn --arg key "$vmkey" --argjson qemu_pid "$QEMU_PID" --argjson ssh_port "$PORT" \
      --arg overlay "$OVL" --arg vfsd_pid "${VFSD_PID:-}" \
      --arg helper_pids "$(echo ${VFSD_HOME_PID:-} ${BRIDGE_PIDS[@]+"${BRIDGE_PIDS[@]}"})" \
      --arg agent "$canon" --arg project "$PWD" --arg share "$share" --argjson started "$(date +%s)" \
      '{key: $key, qemu_pid: $qemu_pid, ssh_port: $ssh_port, overlay: $overlay, vfsd_pid: $vfsd_pid,
        helper_pids: $helper_pids, agent: $agent, project: $project, share: $share, started: $started}')" \
      || { echo "silo-vm: could not record the session in the registry; stopping the VM" >&2; exit 2; }
    disown "$QEMU_PID" 2>/dev/null || true
    siloai_vm_write "$REG" "$entry"
  fi
}

siloai_vm_run() {
  MOUNT_ARGS=()
  if [ "$ISO" != 1 ]; then
    MOUNT_ARGS+=( --share "$share" --workdir "$SHARE_DST" )
    [ -z "$START_DIR" ] || [ "$START_DIR" = "$SHARE_DST" ] || MOUNT_ARGS+=( --cd "$START_DIR" )
    [ -z "$HOME_SHARE" ] || MOUNT_ARGS+=( --home-share "$share" ${MASK_ARGS[@]+"${MASK_ARGS[@]}"} )
    [ "${DATA_HARDEN:-false}" != true ] || MOUNT_ARGS+=( --strict )
  fi
  run_args=()
  [ "$DATA_PROFILE" = legacy ] || run_args+=( --scoped )
  run_args+=( ${MOUNT_ARGS[@]+"${MOUNT_ARGS[@]}"} )
  # WARN: secrets reach the VM only as a 0600 file over scp, never on an argv (visible in the host `ps`).
  env_target=/home/dev/.silovmenv
  # WARN: a project home is mounted over /home/dev, so the secret file goes to the VM's /var/tmp, never the host's .silo-home.
  [ -z "$HOME_SHARE" ] || env_target="/var/tmp/.silovmenv.$$"
  [ "${DATA_HARDEN:-false}" != true ] || env_target=/var/lib/siloai-control/.silovmenv
  if [ -n "$secret_env" ]; then
    ( umask 077; printf '%s' "$secret_env" > "$TMP/vmenv" )
    if ! scp -i "$KEY" -P "$PORT" "${SSH_TRUST[@]}" -o LogLevel=ERROR \
      "$TMP/vmenv" "$SSH_USER@127.0.0.1:$env_target" >/dev/null 2>&1; then
      [ "$DATA_PROFILE" = legacy ] || { echo "silo-vm: $DATA_PROFILE environment transfer failed" >&2; exit 2; }
    fi
    rm -f "$TMP/vmenv"   # WHY: a kept VM leaves $TMP behind; the host copy of the secrets is no longer needed
    run_args+=( --env-file "$env_target" )
    { [ "$DATA_PROFILE" = legacy ] && [ "${DATA_HARDEN:-false}" != true ]; } || run_args+=( --env-required )
  fi
  if [ "${DATA_HARDEN:-false}" = true ]; then
    preserve_env="HOME,PATH,TERM,XDG_CONFIG_HOME,XDG_DATA_HOME,XDG_STATE_HOME,XDG_CACHE_HOME,LLM_USER_PATH"
    for v in $DATA_ENV_NAMES $env_names_sent; do case ",$preserve_env," in *",$v,"*) ;; *) preserve_env+=",$v" ;; esac; done
    [ "$DATA_GH" != true ] || preserve_env+=",GH_TOKEN"
    run_args+=( --harden --preserve "$preserve_env" )
  fi
  if [ -n "${SILOAI_VM_EXEC:-}" ]; then
    run_args+=( --command -- "$SILOAI_VM_EXEC" )
  elif [ "$bin" = bash ]; then
    run_args+=( --login-shell )
  else
    run_args+=( --tmux "$agent" -- "$bin" ${defargs[@]+"${defargs[@]}"} "$@" )
  fi
  remote="exec /opt/siloai/bin/silo-vm-run $(printf '%q ' "${run_args[@]}")"
  if [ -n "${SILOAI_VM_EXEC:-}" ]; then
    xrc=0
    ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" "$remote" || xrc=$?
    if [ "$persist" != never ] && [ "${SILOAI_VM_EXEC_KEEP:-0}" = 1 ]; then
      KEEP_VM=1; echo "[silo-vm] exec done (rc=$xrc) — VM left running (SILOAI_VM_EXEC_KEEP; reconnect/stop via silo)" >&2
    else
      ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" 'sudo poweroff' 2>/dev/null || true; [ -n "$REG" ] && rm -f "$REG"
      echo "[silo-vm] exec done (rc=$xrc) — VM powered off" >&2
    fi
    exit "$xrc"
  fi
  # WARN: under set -e a non-zero ssh rc would end the script before the detach check below; the rc is kept
  # and returned unless the session detached (its tmux session survives and the VM stays up).
  xrc=0
  ssh -t "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" "$remote" || xrc=$?
  if [ "$persist" != never ]; then
    if ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" "tmux has-session -t $(printf %q "$agent")" 2>/dev/null; then
      KEEP_VM=1; echo "[silo-vm] detached — VM left running; reconnect: silo vm $agent (or silo ls)" >&2
      exit 0
    fi
    echo "[silo-vm] agent exited (ssh rc=$xrc) — powering off VM" >&2
    ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" 'sudo poweroff' 2>/dev/null || true; rm -f "$REG"
  else
    echo "[silo-vm] session ended (ssh rc=$xrc) — destroying VM" >&2
  fi
  exit "$xrc"
}
