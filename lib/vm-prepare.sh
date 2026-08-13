#!/usr/bin/env bash

siloai_vm_project_prepare() {
  SHARE_SRC="$PWD"; SHARE_DST="$PWD"; START_DIR=""; browser_id=""
  if [ "$DATA_PROFILE" = project ]; then
    if [ -n "$DATA_HOME" ]; then
      _ensure=()
      [ "$BROWSER_MODE" != sidecar ] || _ensure=( --browser-ensure --runtime "$BRT" )
      browser_id="$(siloai_core project_home prepare --tree "$DATA_TREE" --project-home "$DATA_HOME" \
        --inherit "$DATA_INHERIT" --seed "$DATA_SNAPSHOT" --browser "$([ -n "${DATA_BROWSER:-}" ] && echo true || echo false)" \
        ${_ensure[@]+"${_ensure[@]}"})" || exit 2
      if [ "$BROWSER_MODE" = sidecar ]; then
        [ -n "$browser_id" ] || { echo "siloai: browser: ensure returned no container ID for $DATA_BROWSER" >&2; exit 2; }
      fi
    fi
    SHARE_SRC="$DATA_WORKSPACE"; SHARE_DST="$DATA_WORKSPACE"; START_DIR="$DATA_WORKDIR"
    if [ "$DATA_WORKSPACE_SOURCE" = snapshot ]; then
      # WARN: as run.sh, only the snapshot's workspace/ is shared; a failed snapshot never falls back to the live tree.
      _snap="$(printf '%s\n' "$DATA_PLAN_JSON" | siloai_core project_snapshot create --agent "$canon")" || exit 2
      siloai_json_vars "$_snap" _snap_run=.run _snap_ws=.workspace || exit 2
      printf 'siloai: project: workspace snapshot %s; review with: silo snapshot review %s\n' "$_snap_run" "$_snap_run" >&2
      SHARE_SRC="$_snap_ws"
    fi
  fi
}

siloai_vm_disk_prepare() {
  OVL="$TMP/overlay.qcow2"
  if [ "$VM_LAYOUT" = layered ]; then
    qemu-img create -q -f qcow2 -b "$VM_LAYERED/upper.qcow2" -F qcow2 "$OVL"
  else
    qemu-img create -q -f qcow2 -b "$GOLDEN" -F qcow2 "$OVL"
  fi
  vc=( -a "$OVL" )
  if [ "$ISO" != 1 ] && [ "$DATA_PROFILE" = scoped ]; then
    siloai_core state_store snapshot --home "$DATA_HOME" --config "$DATA_CONFIG" --destination "$TMP/scoped/dev"
    vc+=( --run-command 'rm -rf /home/dev; install -d -m 700 -o dev -g dev /home/dev' --copy-in "$TMP/scoped/dev:/home" )
  fi
  if [ "$ISO" != 1 ] && [ "$DATA_PROFILE" = legacy ]; then
    # WHY: a static copy first; virt-customize's tar aborts when a live file (an active SQLite WAL) changes mid-read.
    STAGE="$TMP/cfg"
    for d in "${dirs[@]}"; do
      [ -e "$HOME/$d" ] || continue
      if [ -f "$HOME/$d" ]; then
        mkdir -p "$STAGE/$(dirname "$d")"; cp -a "$HOME/$d" "$STAGE/$d" 2>/dev/null || true
      else
        mkdir -p "$STAGE/$d"
        if have rsync; then
          rsync -rlpt --no-owner --no-group \
            --exclude='*.sqlite-wal' --exclude='*.sqlite-shm' --exclude='*.sock' \
            --exclude='*.log' --exclude='logs/***' --exclude='[Cc]ache/***' \
            "$HOME/$d/" "$STAGE/$d/" 2>/dev/null || true
        else
          cp -a "$HOME/$d/." "$STAGE/$d/" 2>/dev/null || true
        fi
      fi
      [ -e "$STAGE/$d" ] && vc+=( --copy-in "$STAGE/$d:/home/dev/$(dirname "/$d" | sed 's#^/##')" )
    done
  fi
  if [ "${DATA_HARDEN:-false}" = true ]; then
    vc+=( --run-command 'useradd --system --create-home --home-dir /var/lib/siloai-control --shell /bin/bash silo-control; chmod 700 /var/lib/siloai-control; rm -f /etc/sudoers.d/dev; usermod -G "" dev; passwd -l dev; printf "silo-control ALL=(ALL) NOPASSWD:ALL\n" > /etc/sudoers.d/silo-control; chmod 440 /etc/sudoers.d/silo-control' )
    ssh-keygen -q -t ed25519 -N '' -f "$TMP/ssh_host_ed25519_key"
    vc+=( --copy-in "$TMP/ssh_host_ed25519_key:/etc/ssh"
      --run-command 'chmod 600 /etc/ssh/ssh_host_ed25519_key; printf "HostKey /etc/ssh/ssh_host_ed25519_key\nAllowUsers silo-control\nPermitUserRC no\nPermitUserEnvironment no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n" > /etc/ssh/sshd_config.d/00-siloai-key.conf' )
  fi
  # WHY: the guest launcher comes from this checkout, so golden images built before it still boot; root-owned,
  # so the agent (dev) cannot change what the control user runs.
  vc+=( --mkdir /opt/siloai/bin --copy-in "$HERE/rootfs/opt/siloai/bin/silo-vm-run:/opt/siloai/bin"
        --run-command 'chown root:root /opt/siloai/bin/silo-vm-run; chmod 755 /opt/siloai/bin/silo-vm-run' )
  if [ "$DATA_PROFILE" = project ] && [ -n "$DATA_HOME" ] && [ "${DATA_HARDEN:-false}" != true ]; then
    # WHY: the project home is shared over /home/dev after login, which hides ~/.ssh; a root-owned key file keeps
    # later logins (persist reconnects) working without writing a key into the host's .silo-home.
    mkdir -p "$TMP/keys"; cp "$PUB" "$TMP/keys/dev"
    vc+=( --mkdir /etc/ssh/siloai-keys --copy-in "$TMP/keys/dev:/etc/ssh/siloai-keys"
          --run-command 'chown -R root:root /etc/ssh/siloai-keys; chmod 755 /etc/ssh/siloai-keys; chmod 644 /etc/ssh/siloai-keys/dev; printf "AuthorizedKeysFile /etc/ssh/siloai-keys/%%u .ssh/authorized_keys\n" > /etc/ssh/sshd_config.d/01-siloai-keys.conf' )
  fi
  vc+=( --ssh-inject "$SSH_USER:file:$PUB" --run-command 'chown -R dev:dev /home/dev' )
  echo "[silo-vm] preparing $VM_LAYOUT $([ "$VM_LAYOUT" = layered ] && echo 'seed disk' || echo overlay) ($([ "$ISO" = 1 ] && echo 'key only — ISOLATED' || echo 'configs + key'))…" >&2
  SEED="$TMP/seed.img"
  if [ "$VM_LAYOUT" = layered ]; then
    # WARN: the seed disk can hold the host key of a hardened launch and copied agent configs; it is written 0600
    # and deleted when the guest reports it consumed (see the seed handshake before the sshd wait).
    siloai_vm_layered_seed "$TMP" "$SEED" "${vc[@]:2}" >/dev/null || { echo "silo-vm: could not prepare the layered seed disk" >&2; exit 1; }
  else
    # WHY: the appliance needs no network for these steps; --no-network skips its user-mode network setup.
    virt-customize --no-network "${vc[@]}" >/dev/null
  fi
}

siloai_vm_env_collect() {
  # WHY: a URL may carry a key (`?key=`, `user:token@`), so a rewritten *_URL travels in the 0600 secret file too.
  secret_env=""; env_names_sent=""; _vmval=""
  if [ "$ISO" != 1 ]; then
    siloai_env_collect 10.0.2.2 || exit 2
    for v in ${ENV_SET[@]+"${ENV_SET[@]}"}; do
      siloai_env_value_var _vmval "$v"
      secret_env+="export $v=$(printf %q "$_vmval")"$'\n'; env_names_sent+=" $v"
    done
    # WHY: the host OS keyring is unreachable in the VM, so the live gh token is forwarded.
    gh_rc=0
    if [ "$DATA_PROFILE" != legacy ]; then
      [ "$DATA_GH" != true ] || siloai_gh_token true || exit 2
    else
      siloai_gh_token false || gh_rc=$?
    fi
    if [ "$gh_rc" = 0 ] && { [ "$DATA_PROFILE" = legacy ] || [ "$DATA_GH" = true ]; }; then
      secret_env+="export GH_TOKEN=$(printf %q "$GH_TOKEN")"$'\n'
    fi
  fi
}
