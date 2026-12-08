#!/bin/bash
# Virtual-CD library for the ASRock Rack / AMI legacy BMC ("Remote Media").
# The BMC mounts an ISO from an NFS share by itself. We drive it with the same RPCs as its web UI.
# The library is sourced by mountcd.sh/unmountcd.sh in the FakeFish container and by ../../bin/bmc-vmedia.sh.
#
# Inputs: BMC_ENDPOINT, BMC_USERNAME, BMC_PASSWORD
#         VMEDIA_NFS_SERVER, VMEDIA_NFS_EXPORT, VMEDIA_NFS_SUBDIR  (where the BMC reads the ISO)
# The web server only speaks TLS 1.0/AES256-SHA, so curl runs with the legacy OpenSSL config next to this file.
: "${BMC_ENDPOINT:?BMC_ENDPOINT not set}" "${BMC_USERNAME:?BMC_USERNAME not set}" "${BMC_PASSWORD:?BMC_PASSWORD not set}"
: "${VMEDIA_NFS_SERVER:?VMEDIA_NFS_SERVER not set (the NFS server the BMC reads ISOs from)}"
VMEDIA_NFS_EXPORT=${VMEDIA_NFS_EXPORT:-/bootstuff}
VMEDIA_NFS_SUBDIR=${VMEDIA_NFS_SUBDIR:-ocp/tnf}
VMEDIA_OPENSSL_CONF=${VMEDIA_OPENSSL_CONF:-$(dirname "${BASH_SOURCE[0]}")/bmc-legacy-openssl.cnf}

_vm_tmp=$(mktemp -d)
_vm_cookie= _vm_token=

_vm_unzip() { gunzip -c < "$1" 2>/dev/null || cat "$1"; }

# The BMC resets the connection after answering (HTTP/1.0), so curl exits 56 on success.
# TLS: the shared library's pin-on-first-use (TLS_PIN=auto). When this file is used without the
# library (bin/bmc-vmedia.sh by hand), certificates are not checked, as before.
declare -F ff_curl >/dev/null || { [ -r "${FAKEFISH_LIB:-}" ] && . "$FAKEFISH_LIB"; }
declare -F ff_curl >/dev/null || { ff_tls() { :; }; ff_curl() { curl -k "$@"; }; }
_vm_curl() {
  local rc=0
  ff_tls "https://$BMC_ENDPOINT" || return 1
  OPENSSL_CONF=$VMEDIA_OPENSSL_CONF ff_curl -s "$@" || rc=$?
  ((rc == 0 || rc == 56))
}

vm_login() {
  _vm_curl -m 30 "https://$BMC_ENDPOINT/rpc/WEBSES/create.asp" \
    --data-urlencode "WEBVAR_USERNAME=$BMC_USERNAME" --data-urlencode "WEBVAR_PASSWORD=$BMC_PASSWORD" \
    -o "$_vm_tmp/r" || return 1
  _vm_unzip "$_vm_tmp/r" > "$_vm_tmp/login"
  _vm_cookie=$(grep -oE "'SESSION_COOKIE' *: *'[^']+" "$_vm_tmp/login" | sed -E "s/.*'//")
  _vm_token=$(grep -oE "'CSRFTOKEN' *: *'[^']+" "$_vm_tmp/login" | sed -E "s/.*'//")
  [[ -n $_vm_cookie ]] || { echo "vmedia: BMC $BMC_ENDPOINT web login failed" >&2; return 1; }
}

vm_logout() {
  if [[ -n $_vm_cookie ]]; then
    _vm_curl -m 15 -b "SessionCookie=$_vm_cookie" -H "CSRFTOKEN: $_vm_token" \
      "https://$BMC_ENDPOINT/rpc/WEBSES/logout.asp" -o /dev/null || true
  fi
  _vm_cookie=
  rm -rf "$_vm_tmp"
}

# vm_rpc <name> [key=value ...]: prints the response on one line, without the copyright header.
vm_rpc() {
  local name=$1 kv args=(); shift
  for kv in "$@"; do args+=(--data-urlencode "$kv"); done
  _vm_curl -m 60 -b "SessionCookie=$_vm_cookie" -H "CSRFTOKEN: $_vm_token" ${args[@]+"${args[@]}"} \
    "https://$BMC_ENDPOINT/rpc/$name.asp" -o "$_vm_tmp/r" || return 1
  _vm_unzip "$_vm_tmp/r" | grep -vE '^//' | tr -s ' \n' ' '
}

_vm_hapi() { grep -oE 'HAPI_STATUS *: *-?[0-9]+' <<<"$1" | grep -oE -- '-?[0-9]+$'; }

# _vm_checked <label> <rpc> [args...]: run the RPC and fail unless HAPI_STATUS is 0.
_vm_checked() {
  local label=$1 out st; shift
  out=$(vm_rpc "$@") || { echo "vmedia: $label: request failed" >&2; return 1; }
  st=$(_vm_hapi "$out")
  [[ $st == 0 ]] || { echo "vmedia: $label failed (HAPI_STATUS=$st)" >&2; return 1; }
  echo "vmedia: ok: $label" >&2
}

# The CD/DVD entry of getrmediacfg, with the share password masked.
vm_cd_entry() {
  vm_rpc getrmediacfg | grep -oE "\{ 'IMG_TYPE' : 'CD/DVD'[^}]*\}" | sed -E "s/'PWORD' : '[^']*'/'PWORD' : '***'/"
}

# Returns 0 if the virtual CD is attached (START_FLAG 1 and STATUS_FLAG 0).
vm_is_attached() {
  local e; e=$(vm_cd_entry)
  grep -q "'START_FLAG' : 1" <<<"$e" && grep -q "'STATUS_FLAG' : 0," <<<"$e"
}

vm_status() {
  echo "remote media enabled: $(vm_rpc getremotesession | grep -oE "'RMEDIAENABLE' *: *[0-9]+" | grep -oE '[0-9]+$')"
  vm_cd_entry
  echo "(START_FLAG 1 + STATUS_FLAG 0 = virtual CD attached; STATUS_FLAG 255 = not running)"
}

# vm_start: start the registered image. Right after setmediacfg the BMC can answer HAPI -2 for a while.
vm_start() {
  local i out st
  for i in $(seq 1 12); do
    out=$(vm_rpc startredirection MEDIA_TYPE=2 "IMAGE_TYPE=CD/DVD" START_BIT=1) || out=
    st=$(_vm_hapi "$out")
    if [[ $st == 0 ]]; then echo "vmedia: ok: start CD/DVD redirection (attempt $i)" >&2; return 0; fi
    echo "vmedia: start attempt $i: HAPI_STATUS=${st:-none}" >&2
    sleep 5
  done
  echo "vmedia: start CD/DVD redirection failed" >&2
  return 1
}

# vm_stop: stop the virtual CD. Succeeds if it was not running.
vm_stop() {
  vm_is_attached || { echo "vmedia: CD/DVD redirection not running" >&2; return 0; }
  _vm_checked "stop CD/DVD redirection" startredirection MEDIA_TYPE=2 "IMAGE_TYPE=CD/DVD" START_BIT=0
}

# vm_attach <name.iso>: point the BMC at the share, register the file (32 characters max) and start it.
vm_attach() {
  local name=$1 oper=1
  [[ $name == *.iso && $name != */* && ${#name} -le 32 ]] || { echo "vmedia: bad image name '$name' (file name only, .iso, 32 characters max)" >&2; return 1; }
  vm_stop || return 1
  _vm_checked "enable remote media (NFS $VMEDIA_NFS_SERVER:$VMEDIA_NFS_EXPORT/$VMEDIA_NFS_SUBDIR)" setmediacfg \
    RMEDIAENABLE=1 "IP_ADDR=$VMEDIA_NFS_SERVER" "SRC_PATH=$VMEDIA_NFS_EXPORT/$VMEDIA_NFS_SUBDIR" SHR_TYPE=0 \
    UNAME= PWORD= DOMAIN_NAME= || return 1
  # ADD=1 when no CD image is registered yet, otherwise MODIFY=2 (replace).
  vm_cd_entry | grep -q "'IMG_NAME' : '[^']\+'" && oper=2
  _vm_checked "register CD/DVD image $name (oper $oper)" setmediaimage \
    MEDIA_TYPE=2 "IMAGE_OPER=$oper" "IMAGE_TYPE=CD/DVD" "IMAGE_NAME=$name" || return 1
  vm_start
}
