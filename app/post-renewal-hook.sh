#! /usr/bin/env bash
# Deploy hook for acme-lego-cron.
# Called by lego after a successful issuance/renewal (--deploy-hook),
# and by main.py when CERT_OWNERS changes (then no LEGO_* variables are set).
#
# Changes compared to the previous version:
#  - supports lego v5 variable names (LEGO_HOOK_*), keeps v4 names as fallback
#  - copies the .crt (full chain) instead of the .pem (which also contains the private key)
#  - checks every source file BEFORE touching the certs used by the services
#  - builds the new owned_by/ folder aside and swaps it in, so a failure never leaves it empty
#  - prints a clear ERROR line on any failure
set -Eeuo pipefail
trap 'echo "ERROR: post-renewal-hook failed at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

: "${CERTS_VOLUME:?CERTS_VOLUME is not set}"
: "${CERT_OWNERS:?CERT_OWNERS is not set}"
LEGO_VOLUME="${LEGO_VOLUME:-/lego_data}"

# Will fail if volume is not mounted
chmod 555 "$CERTS_VOLUME"

# lego v5 names first, lego v4 names as fallback
NEW_CRT="${LEGO_HOOK_CERT_PATH:-${LEGO_CERT_PATH:-}}"
NEW_KEY="${LEGO_HOOK_CERT_KEY_PATH:-${LEGO_CERT_KEY_PATH:-}}"

# Not called by lego and no previous copy in the volume: take the cert from lego's storage
if [[ -z "$NEW_CRT" || -z "$NEW_KEY" ]]; then
  if [[ ! -s "${CERTS_VOLUME}/cert.crt" || ! -s "${CERTS_VOLUME}/cert.key" ]]; then
    mapfile -t found < <(find "${LEGO_VOLUME}/lego/certificates" -maxdepth 1 -name '*.crt' ! -name '*.issuer.crt')
    if [[ ${#found[@]} -ne 1 ]]; then
      echo "ERROR: expected exactly 1 certificate in ${LEGO_VOLUME}/lego/certificates, found ${#found[@]}" >&2
      exit 1
    fi
    NEW_CRT="${found[0]}"
    NEW_KEY="${NEW_CRT%.crt}.key"
    echo "No certificate given by lego, using ${NEW_CRT}"
  fi
fi

# Update the reference copy in the volume root
if [[ -n "$NEW_CRT" && -n "$NEW_KEY" ]]; then
  echo "Got new certificate: ${NEW_CRT}"
  if [[ ! -s "$NEW_CRT" || ! -s "$NEW_KEY" ]]; then
    echo "ERROR: certificate or key missing or empty (${NEW_CRT} / ${NEW_KEY})" >&2
    exit 1
  fi
  cp "$NEW_KEY" "${CERTS_VOLUME}/cert.key.tmp"
  cp "$NEW_CRT" "${CERTS_VOLUME}/cert.crt.tmp"
  chmod 400 "${CERTS_VOLUME}/cert.key.tmp"
  chmod 444 "${CERTS_VOLUME}/cert.crt.tmp"
  mv -f "${CERTS_VOLUME}/cert.key.tmp" "${CERTS_VOLUME}/cert.key"
  mv -f "${CERTS_VOLUME}/cert.crt.tmp" "${CERTS_VOLUME}/cert.crt"
fi

if [[ ! -s "${CERTS_VOLUME}/cert.crt" || ! -s "${CERTS_VOLUME}/cert.key" ]]; then
  echo "ERROR: ${CERTS_VOLUME}/cert.crt or cert.key missing, nothing to deploy" >&2
  exit 1
fi

# Build the per-owner copies in a separate folder, then swap it in
NEW_DIR="${CERTS_VOLUME}/owned_by.new"
OLD_DIR="${CERTS_VOLUME}/owned_by.old"
rm -rf "$NEW_DIR" "$OLD_DIR"
mkdir -p "$NEW_DIR"

# Split the string into an array, separator is ;
IFS=';' read -ra OWNERS <<< "$CERT_OWNERS"

for owner in "${OWNERS[@]}"; do
  [[ -n "$owner" ]] || continue  # tolerate a trailing ;
  d="${NEW_DIR}/${owner}"
  mkdir -p "$d"
  cp "${CERTS_VOLUME}/cert.key" "${d}/cert.key"
  cp "${CERTS_VOLUME}/cert.crt" "${d}/cert.crt"
  chmod 400 "${d}/cert.key" "${d}/cert.crt"
  chmod 500 "$d"
  chown -R "${owner}:${owner}" "$d"
done
chmod 555 "$NEW_DIR"

if [[ -d "${CERTS_VOLUME}/owned_by" ]]; then
  mv "${CERTS_VOLUME}/owned_by" "$OLD_DIR"
fi
mv "$NEW_DIR" "${CERTS_VOLUME}/owned_by"
rm -rf "$OLD_DIR"

echo "Copied & chowned certificates"

# This way, the first container to run (this one and docker-maintenance) will create the folder
mkdir -p "${CERTS_VOLUME}/restart_service"

RESTART_COMMAND_FILE="${CERTS_VOLUME}/restart_service/restart_command"
if [[ "${NO_RESTART:-0}" == "1" ]]; then
  # Manual run: refresh the files without restarting the services
  echo "NO_RESTART=1: certificates refreshed, no restart requested"
elif [[ -f "$RESTART_COMMAND_FILE" ]]; then
  echo "Restart command file '${RESTART_COMMAND_FILE}' already exists, a restart is already pending"
else
  # Will trigger docker maintenance container to restart the containers that use the SSL certs
  touch "$RESTART_COMMAND_FILE"
  echo "SSL restart command sent"
fi

echo "post-renewal-hook finished successfully"
