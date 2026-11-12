#!/bin/sh
# zone9-lb-bootstrap — the load balancer appliance ("Yük dengeleyici").
# (guest/storc-lb-bootstrap.sh in this repository; installed in the appliance as
# /usr/local/sbin/zone9-lb-bootstrap.)
#
# One VM per load balancer, carrying one of the customer's public IPs, with a leg
# in the customer's private network. It runs haproxy; the configuration is NOT
# written by hand and is NOT pushed by the panel — the zone9-lb daemon pulls it
# with the VM's own identity and reloads haproxy without dropping connections.
#
# This script runs on every boot (cloud-init per-boot hook) and does two things:
#
#   1. Apply the dual-leg route policy (default route on the public leg).
#   2. Enroll, once: read the single-use bootstrap token from SMBIOS
#      (/sys/class/dmi/id/product_serial, "z9:<token>"), exchange it OUTBOUND over
#      HTTPS for the VM's long-lived identity, write it to /etc/zone9/lb.env and
#      start the daemon. The panel deletes the payload once it is handed over.
#      A new token (identity reset from the panel) is detected by its marker being
#      absent and replaces the stored identity.
#
# No login on this VM (no sshd, no getty): the serial console is the only place an
# operator can read what happened, so everything is logged there too.
set -eu

API_URL="$(cat /etc/zone9/api-url 2>/dev/null || echo https://app.storc.cloud/api/v1)"
API_URL="${API_URL%/}"
STATE="${ZONE9_STATE_DIR:-/var/lib/zone9}"
ENV_FILE="${ZONE9_LB_ENV:-/etc/zone9/lb.env}"
SERIAL_FILE="${ZONE9_SERIAL_FILE:-/sys/class/dmi/id/product_serial}"
log() { logger -t zone9-lb-bootstrap "$*"; printf 'zone9-lb-bootstrap: %s\n' "$*" > /dev/console 2>/dev/null || true; }

mkdir -p "$STATE" /etc/zone9

[ -x /usr/local/sbin/zone9-guest-net ] && /usr/local/sbin/zone9-guest-net || true

# The updater is storc-agent-update (formerly zone9-agent-update). Refresh it on
# every boot, best effort. The updater updates the daemon but not itself, so a bug
# in the updater would otherwise be permanent on a locked VM (it happened: the LB
# stayed on an old daemon until fixed by hand). Verified against the release's
# SHA256SUMS; on any failure the current copy stays.
UPDATER=/usr/local/sbin/storc-agent-update
refresh_updater() {
  base="https://github.com/${ZONE9_AGENT_REPO:-storccloud/storc-agent}/releases/latest/download"
  d="$(mktemp -d)"
  if curl -fsSL --max-time 20 -o "$d/u" "$base/storc-agent-update" \
     && curl -fsSL --max-time 20 -o "$d/sums" "$base/SHA256SUMS" \
     && grep " storc-agent-update\$" "$d/sums" | sed 's# storc-agent-update$# u#' > "$d/want" \
     && (cd "$d" && sha256sum -c want >/dev/null 2>&1); then
    if ! cmp -s "$d/u" "$UPDATER"; then
      install -m 0755 "$d/u" "$UPDATER" && log "updater refreshed from latest release"
    fi
  else
    log "updater not refreshed (download or checksum failed); the current copy stays"
  fi
  rm -rf "$d"
}

# A VM that still has zone9-agent-update (a template made before the rename that was
# given this bootstrap) moves itself over. --migrate waits for a running
# zone9-agent-update to finish, disables its timer, removes its units and script,
# moves /etc/default/zone9-agent-update to /etc/default/storc-agent-update and
# installs the storc-agent-update timer. It is safe to repeat. It runs only while
# something of the old updater is left or the new timer is not enabled, so a failed
# or half-done migration is retried at the next boot and a migrated VM skips it.
migrate_updater() {
  [ -x "$UPDATER" ] || return 0
  if [ -e /etc/default/zone9-agent-update ] || [ -e /usr/local/sbin/zone9-agent-update ] \
     || [ -e /etc/systemd/system/zone9-agent-update.timer ] \
     || ! systemctl is-enabled --quiet storc-agent-update.timer 2>/dev/null; then
    if out="$("$UPDATER" --migrate 2>&1)"; then
      log "updater migrated: zone9-agent-update -> storc-agent-update"
    else
      log "updater migration failed, retried at next boot: $(printf '%s\n' "$out" | tail -n 1)"
    fi
  fi
}
refresh_updater || true
migrate_updater || true

start_daemon() {
  systemctl enable --now haproxy >/dev/null 2>&1 || true
  systemctl enable zone9-lb >/dev/null 2>&1 || true
  systemctl restart zone9-lb
}

serial="$(cat "$SERIAL_FILE" 2>/dev/null || true)"
case "$serial" in
  z9:*) token="${serial#z9:}" ;;
  *) token="" ;;
esac

# Already enrolled and no new token: just make sure the daemon runs.
if [ -z "$token" ]; then
  if [ -s "$ENV_FILE" ]; then start_daemon; log "identity present; daemon started"
  else log "no identity and no bootstrap token: this VM was not created by the panel"; fi
  exit 0
fi
marker="$STATE/lb.$(printf '%s' "$token" | cksum | cut -d' ' -f1).done"
if [ -f "$marker" ]; then
  [ -s "$ENV_FILE" ] && start_daemon
  exit 0
fi

tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
i=0; code=000
while [ "$i" -lt 30 ]; do
  code="$(curl -sS --max-time 15 -o "$tmp" -w '%{http_code}' \
          -H "Authorization: Bearer $token" "$API_URL/bootstrap?format=env" || echo 000)"
  case "$code" in
    200) break ;;
    401|410) log "panel refused the bootstrap token (HTTP $code): $(head -c 200 "$tmp")"; exit 1 ;;
  esac
  i=$((i+1)); sleep 10
done
[ "$code" = 200 ] || { log "panel unreachable after retries (last HTTP $code)"; exit 1; }

Z9_KIND=""; Z9_LB_ID=""; Z9_NODE_ID=""; Z9_DEVICE_TOKEN=""
while IFS='=' read -r k v; do
  case "$k" in
    Z9_KIND|Z9_LB_ID|Z9_NODE_ID|Z9_DEVICE_TOKEN) eval "$k=\$v" ;;
  esac
done < "$tmp"

[ "$Z9_KIND" = "lb-enroll" ] || { log "refusing bootstrap kind '$Z9_KIND': this image is a load balancer"; exit 1; }
[ -n "$Z9_DEVICE_TOKEN" ] || { log "incomplete lb-enroll payload"; exit 1; }

umask 077
printf 'ZONE9_LB_DEVICE_TOKEN=%s\nZONE9_LB_ID=%s\nZONE9_LB_NODE_ID=%s\n' \
  "$Z9_DEVICE_TOKEN" "$Z9_LB_ID" "$Z9_NODE_ID" > "$ENV_FILE"
printf 'kind=%s\nat=%s\n' "$Z9_KIND" "$(date -u +%FT%TZ)" > "$marker"
start_daemon
log "enrolled: lb=$Z9_LB_ID node=$Z9_NODE_ID; daemon started"
