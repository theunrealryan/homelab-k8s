#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

here=$(cd "$(dirname "$0")" && pwd)
work="$here/.work"

vbm_bin="${VBOXMANAGE:-}"
if [ -z "$vbm_bin" ]; then
  if command -v VBoxManage >/dev/null 2>&1; then
    vbm_bin=$(command -v VBoxManage)
  elif [ -x "/c/Program Files/Oracle/VirtualBox/VBoxManage.exe" ]; then
    vbm_bin="/c/Program Files/Oracle/VirtualBox/VBoxManage.exe"
  else
    echo "VBoxManage não encontrado; defina VBOXMANAGE" >&2
    exit 1
  fi
fi
vbm() { "$vbm_bin" "$@" | tr -d '\r'; }

seed_cmdline() {
  local winpid
  winpid=$(ps -p "$1" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ -n "$winpid" ]; then
    powershell.exe -NoProfile -Command "(Get-CimInstance Win32_Process -Filter 'ProcessId=$winpid').CommandLine" 2>/dev/null | tr -d '\r'
  fi
}

if [ -f "$work/seed.pid" ]; then
  seed_pid=$(cat "$work/seed.pid")
  if [[ "$seed_pid" =~ ^[0-9]+$ ]]; then
    case "$(seed_cmdline "$seed_pid")" in
      *http.server*) kill "$seed_pid" 2>/dev/null || true ;;
    esac
  fi
  rm -f "$work/seed.pid"
fi

props=$(vbm list systemproperties)
machine_folder=$(sed -n 's/^Default machine folder: *//p' <<<"$props")
if command -v cygpath >/dev/null 2>&1 && [ -n "$machine_folder" ]; then machine_folder=$(cygpath -u "$machine_folder"); fi

remove_vm_folder() {
  local dir="$machine_folder/$1"
  [ -n "$machine_folder" ] || return 0
  if [ -f "$dir/.homelab-kubeadm" ]; then
    if rm -rf "${dir:?}"; then
      echo "pasta de $1 removida"
    else
      echo "aviso: não consegui apagar $dir; apague à mão" >&2
    fi
  elif [ -f "$dir/root.vdi" ]; then
    echo "aviso: $dir tem root.vdi mas não tem a marca deste script; mantida" >&2
  fi
}

for vm in kcp kw1; do
  vms=$(vbm list vms)
  if grep -q "^\"$vm\" " <<<"$vms"; then
    marker=$(vbm getextradata "$vm" homelab/kubeadm)
    if ! grep -q '^Value: 1$' <<<"$marker"; then
      echo "aviso: a VM $vm não foi criada por este script; ignorada" >&2
      continue
    fi
    vbm controlvm "$vm" poweroff 2>/dev/null || true
    for _ in $(seq 1 30); do
      info=$(vbm showvminfo "$vm" --machinereadable 2>/dev/null) || break
      grep -q '^VMState="running"' <<<"$info" || break
      sleep 1
    done
    vbm unregistervm "$vm" --delete
    echo "VM $vm removida"
  fi
  remove_vm_folder "$vm"
done

rm -rf "$work/seed" "$work/kubeconfig" "$work/known_hosts" "$work/prep-node.indented"
rm -f "$work"/kubeadm-init.log "$work"/kubeadm-join.log "$work"/calico.yaml "$work"/local-path-storage.yaml "$work"/servicemonitors.yaml "$work"/seed.log "$work"/serial-*.log || echo "aviso: não consegui apagar todos os arquivos de $work" >&2
