#!/usr/bin/env bash
# Host hardening: SSH, sysctl and unattended-upgrades. Idempotent; fatal on failure (a node that could not be
# hardened must not be reported as set up).
#
# The autoinstall already creates the administrator with key-only SSH (allow-pw: false). This script makes the
# posture explicit and durable, and applies the pieces the installer cannot (they need a running system):
#   * /etc/ssh/sshd_config.d/99-hardening.conf   key-only authentication, no root login, no X11/agent forwarding
#   * /etc/sysctl.d/90-hardening.conf             network and kernel-pointer hardening (Kubernetes parameters are in
#                                                 99-kubernetes.conf, written by 02-kernel.sh, and load after this)
#   * /etc/apt/apt.conf.d/52unattended-upgrades-local   security updates on, kernel/runtime/kubernetes packages held
#   * /var/log/installer/autoinstall-user-data   the installer keeps a root-only copy of the seed's user-data, including the password
#                                                 hash and any Ubuntu Pro token; they are redacted here (a credential has no business in a log)
# The sshd configuration is validated (sshd -t) BEFORE it is activated: an invalid file is rolled back and the
# script fails, so a bad edit can never lock the operator out.
#
# CONFIG
#   SSH_ALLOW_TCP_FORWARDING  false|loopback|true (default false). false: no port forwarding. loopback: `ssh -L` only to the node's own loopback
#                             (`AllowTcpForwarding local` plus `PermitOpen 127.0.0.1:* [::1]:*`), which is what carrying a `kubectl port-forward` to an admin
#                             UI needs and cannot be used to reach the LAN or the internet through the node (no `-R`, no `-D`). true: any `-L` / `-R` forwarding.

# Exit codes: 0 when the node is hardened, 1 on any failure (including an sshd configuration that was rejected and rolled back).
# # Stop on any error, unset variable or failed pipe.
set -euo pipefail

# info <message>: a note.
info() { echo "  [hardening] $*"; }
# ok <message>: a step that is in place.
ok()   { echo "  [OK] $*"; }
# die <message>: report the failure and stop with status 1.
die()  { echo "  [FAIL] $*" >&2; exit 1; }

# The one setting: whether SSH may forward TCP ports (off unless asked; `loopback` is the narrow opt-in).
SSH_ALLOW_TCP_FORWARDING="${SSH_ALLOW_TCP_FORWARDING:-false}"
[[ "${SSH_ALLOW_TCP_FORWARDING}" == true || "${SSH_ALLOW_TCP_FORWARDING}" == false || "${SSH_ALLOW_TCP_FORWARDING}" == loopback ]] \
  || die "SSH_ALLOW_TCP_FORWARDING must be false, loopback or true"
# The lines written into the sshd configuration. `local` allows only `-L` (not `-R`); PermitOpen then limits the destination a client may ask for to the node's own
# loopback, so the forward ends at a port `kubectl port-forward` opened there and nowhere else. (The client must name 127.0.0.1, not `localhost`: PermitOpen compares the text.)
case "${SSH_ALLOW_TCP_FORWARDING}" in
  true)     fwd_lines="AllowTcpForwarding yes" ;;
  loopback) fwd_lines="AllowTcpForwarding local
PermitOpen 127.0.0.1:* [::1]:*" ;;
  *)        fwd_lines="AllowTcpForwarding no" ;;
esac

echo "==> 08-hardening: SSH, sysctl, unattended upgrades"

# First boot: let cloud-init finish so it does not compete for the apt/dpkg locks or rewrite these files.
if command -v cloud-init >/dev/null 2>&1; then
  timeout 600 cloud-init status --wait >/dev/null 2>&1 || info "cloud-init did not report done within 600 s; continuing"
fi

# install_file <path> <mode> <content-on-stdin>: write only when the content changes. Returns 0 if changed, 1 if not.
install_file() {
  local path="$1" mode="$2" tmp
  tmp="$(mktemp)"
  cat >"${tmp}"
  if [[ -f "${path}" ]] && cmp -s "${tmp}" "${path}"; then
    rm -f -- "${tmp}"; chmod "${mode}" "${path}"; return 1
  fi
  install -D -m "${mode}" -o root -g root "${tmp}" "${path}"
  rm -f -- "${tmp}"
  return 0
}

# ── SSH ─────────────────────────────────────────────────────────────────────────
# The sshd drop-in this script owns.
SSHD_CONF=/etc/ssh/sshd_config.d/99-hardening.conf
# Keep a copy of the existing file, to restore it if sshd rejects the new one.
prev=""
if [[ -f "${SSHD_CONF}" ]]; then prev="$(mktemp)"; cp -p "${SSHD_CONF}" "${prev}"; fi
# Whether the file changed this run (a re-run changes nothing and reloads nothing).
changed=0
# Key-only authentication, no root login, idle sessions dropped after fifteen minutes, verbose logging and no X11 or agent forwarding.
if install_file "${SSHD_CONF}" 0644 <<EOT
# Managed by node-provisioning (08-hardening.sh). Key-only SSH.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AuthenticationMethods publickey

# Drop idle sessions after 15 minutes (3 x 300 s)
ClientAliveInterval 300
ClientAliveCountMax 3

LogLevel VERBOSE
SyslogFacility AUTHPRIV

X11Forwarding no
AllowAgentForwarding no
${fwd_lines}
EOT
then changed=1; fi
# Validate the new configuration before using it; on failure restore the previous file (or remove the new one) and stop, so a bad edit can never lock the operator out.
if (( changed )) && command -v sshd >/dev/null 2>&1; then
  if ! sshd -t >/dev/null 2>&1; then
    if [[ -n "${prev}" ]]; then install -m 0644 -o root -g root "${prev}" "${SSHD_CONF}"; else rm -f -- "${SSHD_CONF}"; fi
    [[ -z "${prev}" ]] || rm -f -- "${prev}"
    die "sshd rejected the hardening configuration; it was rolled back"
  fi
  # Reload under either service name (Ubuntu calls it `ssh`, other systems `sshd`).
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || info "could not reload sshd (not running?)"
fi
[[ -z "${prev}" ]] || rm -f -- "${prev}"
ok "ssh hardening in place (port forwarding: ${SSH_ALLOW_TCP_FORWARDING})"

# ── sysctl (security only; Kubernetes requirements are in 99-kubernetes.conf) ────
changed=0
# Network and kernel-pointer hardening: no source routing, no ICMP redirects, log impossible addresses, SYN cookies, restricted kernel pointers and dmesg.
if install_file /etc/sysctl.d/90-hardening.conf 0644 <<'EOT'
# Managed by node-provisioning (08-hardening.sh).
# Disable IP source routing
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
# Ignore ICMP redirects
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
# Log suspicious packets
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
# SYN flood protection
net.ipv4.tcp_syncookies = 1
# Kernel pointer and log hardening
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
EOT
then changed=1; fi
# Apply the file now, only when it changed.
if (( changed )); then sysctl -q -p /etc/sysctl.d/90-hardening.conf >/dev/null; fi
ok "sysctl hardening in place"

# ── Unattended upgrades (a drop-in; the package's own 50unattended-upgrades is left alone) ──
# Security updates run by themselves, but never for the kernel, the container runtime or Kubernetes, which are upgraded deliberately; no automatic reboot.
install_file /etc/apt/apt.conf.d/52unattended-upgrades-local 0644 <<'EOT' || true
// Managed by node-provisioning (08-hardening.sh).
// Never upgrade the kernel, container runtime or Kubernetes automatically: do that deliberately.
Unattended-Upgrade::Package-Blacklist {
    "linux-image*";
    "linux-headers*";
    "linux-modules*";
    "cri-o*";
    "crun";
    "conmon";
    "kubeadm";
    "kubelet";
    "kubectl";
};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOT
ok "unattended-upgrades policy in place"

# ── Credentials left in the installer's copy of the seed ───────────────────────
# Subiquity copies the seed's user-data to /var/log/installer/autoinstall-user-data (mode 0400, root only), re-serialised as
# YAML: the values may be quoted or not. Redact every password/token value in place; the file keeps its mode and every other line.
# The installer's own copy of the seed.
INSTALLER_COPY=/var/log/installer/autoinstall-user-data
# A password or token line with a value.
secret_line='^[[:space:]]*(password|token):[[:space:]]*[^[:space:]]'
# Redact in place unless every such value is already redacted (so a re-run changes nothing); the file keeps its mode (0400, root).
if [[ -f "${INSTALLER_COPY}" ]] && grep -E "${secret_line}" "${INSTALLER_COPY}" | grep -qv '<redacted>'; then
  tmp="$(mktemp)"
  sed -E 's/^([[:space:]]*(password|token):[[:space:]]*)[^[:space:]].*$/\1"<redacted>"/' "${INSTALLER_COPY}" >"${tmp}"
  install -m 0400 -o root -g root "${tmp}" "${INSTALLER_COPY}"
  rm -f -- "${tmp}"
  ok "credentials redacted in ${INSTALLER_COPY}"
else
  ok "no credentials left in the installer's copy of the seed"
fi

echo "==> 08-hardening: done"
