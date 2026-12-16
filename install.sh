#!/usr/bin/env bash
# Installs or updates hawk on the mini PC. Run as root from a checkout; safe to re-run:
#   git pull && sudo ./install.sh
# Copies the checkout to /opt/hawk, links /usr/local/bin/hawk, creates hawk-runner, installs the
# heartbeat timer, the OnFailure alert unit, gatus (uptime page for every app in apps/), the hawk
# status page and hawk-notifyd (the message service at 127.0.0.1:3402), Podman with a shared
# Postgres 17 (Quadlet) for podman apps, and serves https://status.<domain> and https://hawk.<domain>
# to the tailnet. Alerts go to Discord through hawk-notifyd; Resend emails only when Discord or it is down. The first run takes /etc/hawk/hawk.env from ./hawk.env (git-ignored) if it
# exists, or asks for its values.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
HAWK=/opt/hawk
ETC=/etc/hawk
DOMAIN=${DOMAIN:-andrewminghanjiang.com}
GATUS_VERSION=v5.38.0
GATUS_PORT=3400
NOTIFY_PORT=3402

die() { echo "error: $*" >&2; exit 1; }
step() { echo "==> $*"; }

[[ $EUID -eq 0 ]] || die "run as root (sudo $0)"
for cmd in systemctl tailscale go node caddy curl jq rsync visudo useradd git flock uv findmnt blkid openssl apt-get; do
  command -v "$cmd" >/dev/null || die "$cmd not found"
done

step "ports: apps/*.env"
# A podman app also uses PORT+1000 for its green slot.
ports() {
  local f port
  echo "$GATUS_PORT"; echo "$NOTIFY_PORT"
  for f in "$HERE"/apps/*.env; do
    port=$(sed -n 's/^PORT=//p' "$f")
    echo "$port"
    if grep -q '^RUNTIME=podman' "$f"; then echo $((port + 1000)); fi
  done
}
dupes=$(ports | sort | uniq -d)
[[ -z $dupes ]] || die "port used twice in apps/*.env (or by gatus/notify): $dupes"

step "files: $HAWK, /usr/local/bin/hawk"
# COMMIT by content: it is rewritten every run, and hawk-notifyd reports it on /healthz.
notify_sum() { [[ -d $HAWK/notify ]] || return 0; { tar -C "$HAWK" -cf - notify; cat "$HAWK/COMMIT" 2>/dev/null || true; } | sha256sum; }
restart_notify=0
before=$(notify_sum)
rsync -a --delete --exclude .git --exclude hawk.env --exclude node_modules "$HERE/" "$HAWK/"
git -c safe.directory="$HERE" -C "$HERE" rev-parse HEAD >"$HAWK/COMMIT" 2>/dev/null || echo unknown >"$HAWK/COMMIT"
chown -R root:root "$HAWK"
[[ $(notify_sum) == "$before" ]] || restart_notify=1
ln -sfn "$HAWK/bin/hawk" /usr/local/bin/hawk

# hawk-update deploys GitHub main (pnpm ship runs it). The user who ran sudo may run it with no password.
step "ship: /usr/local/sbin/hawk-update"
install -o root -g root -m 0755 "$HERE/bin/hawk-update" /usr/local/sbin/hawk-update
if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
  rule="$SUDO_USER ALL=(root) NOPASSWD: /usr/local/sbin/hawk-update \"\""
  if [[ $(cat /etc/sudoers.d/hawk-update 2>/dev/null) != "$rule" ]]; then
    printf '%s\n' "$rule" >/etc/sudoers.d/hawk-update.tmp
    visudo -cqf /etc/sudoers.d/hawk-update.tmp || { rm -f /etc/sudoers.d/hawk-update.tmp; die "bad sudoers rule"; }
    chmod 0440 /etc/sudoers.d/hawk-update.tmp
    mv /etc/sudoers.d/hawk-update.tmp /etc/sudoers.d/hawk-update
  fi
fi

step "config: $ETC/hawk.env"
install -d -m 0755 "$ETC"
if [[ ! -f $ETC/hawk.env ]]; then
  [[ -t 0 ]] || die "no $ETC/hawk.env. Run this in a terminal to be asked for its values"
  if [[ -f $HERE/hawk.env ]]; then
    install -m 0600 "$HERE/hawk.env" "$ETC/hawk.env"
  else
    [[ -t 0 ]] || die "no $ETC/hawk.env. Run this in a terminal to be asked for its values"
    read -rsp "Resend API key: " key
    echo
    read -rp "Email from (a verified Resend domain, e.g. hawk <hawk@$DOMAIN>): " from
    read -rp "Email to: " to
    read -rp "healthchecks.io ping URL (https://hc-ping.com/<uuid>): " hc
    read -rsp "Discord bot token (blank to set later): " discord
    echo
    install -m 0600 /dev/null "$ETC/hawk.env"
    printf "RESEND_API_KEY=%s\nEMAIL_FROM='%s'\nEMAIL_TO=%s\nHC_PING_URL=%s\nDISCORD_BOT_TOKEN=%s\n" "$key" "$from" "$to" "$hc" "$discord" >"$ETC/hawk.env"
  fi
fi
for key in RESEND_API_KEY EMAIL_FROM EMAIL_TO HC_PING_URL; do
  grep -q "^$key=." "$ETC/hawk.env" || die "no $key in $ETC/hawk.env. Fix it: sudo -e $ETC/hawk.env"
done
grep -q '^DISCORD_BOT_TOKEN=.' "$ETC/hawk.env" || echo "warning: no DISCORD_BOT_TOKEN in $ETC/hawk.env. Messages queue until it is set. Fix it: sudo -e $ETC/hawk.env"

step "user: hawk-runner"
if ! id -u hawk-runner >/dev/null 2>&1; then
  useradd --system --user-group --create-home --home-dir /home/hawk-runner --shell /bin/bash hawk-runner
fi

step "gatus: $GATUS_VERSION"
restart_gatus=0
if [[ $(go version -m /usr/local/bin/gatus 2>/dev/null | awk '$1 == "mod" { print $3 }') != "$GATUS_VERSION" ]]; then
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  GOBIN=/usr/local/bin GOPATH=$tmp/go GOCACHE=$tmp/cache go install "github.com/TwiN/gatus/v5@$GATUS_VERSION"
  restart_gatus=1
fi
config=$(
  cat <<EOF
# Made by hawk's install.sh from apps/*.env. Do not edit.
web:
  address: 127.0.0.1
  port: $GATUS_PORT
storage:
  type: sqlite
  path: /var/lib/gatus/data.db
ui:
  title: hawk
  dashboard-heading: $(hostname)
alerting:
  resend:
    api-key: "\${RESEND_API_KEY}"
    from: "\${EMAIL_FROM}"
    to: "\${EMAIL_TO}"
    default-alert:
      failure-threshold: 3
      send-on-resolved: true
endpoints:
EOF
  for f in "$HERE"/apps/*.env; do
    app=$(basename "$f" .env)
    health=$(sed -n 's/^HEALTH=//p' "$f")
    cat <<EOF
  - name: $app
    url: https://$app.$DOMAIN$health
    interval: 1m
    conditions:
      - "[STATUS] == 200"
      - "[RESPONSE_TIME] < 2000"
      - "[CERTIFICATE_EXPIRATION] > 168h"
    alerts:
      - type: resend
EOF
  done
)
if [[ $(cat "$ETC/gatus.yaml" 2>/dev/null) != "$config" ]]; then
  printf '%s\n' "$config" >"$ETC/gatus.yaml"
  restart_gatus=1
fi

# MLflow was removed. Takes away its units, site and venv on boxes that still have them. Its data
# (/var/lib/mlflow, /var/backups/mlflow) and the mlflow user stay until removed by hand.
if [[ -e /etc/systemd/system/mlflow.service || -e /etc/caddy/sites/mlflow.caddy || -e /opt/mlflow ]]; then
  step "mlflow: remove"
  systemctl disable --now mlflow.service mlflow-backup.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/{mlflow.service,mlflow-backup.service,mlflow-backup.timer} /var/lib/hawk-heartbeat/mlflow-level
  systemctl daemon-reload
  if [[ -e /etc/caddy/sites/mlflow.caddy ]]; then rm -f /etc/caddy/sites/mlflow.caddy; systemctl restart caddy; fi
  rm -rf /opt/mlflow
fi

step "systemd: $(cd "$HERE/systemd" && ls | xargs)"
reload=0
for f in "$HERE"/systemd/*; do
  dest=/etc/systemd/system/$(basename "$f")
  if [[ ! -f $dest ]] || ! cmp -s "$f" "$dest"; then
    cp "$f" "$dest"
    reload=1
    if [[ $(basename "$f") == gatus.service ]]; then restart_gatus=1; fi
    if [[ $(basename "$f") == hawk-notifyd.service ]]; then restart_notify=1; fi
  fi
done
((reload == 0)) || systemctl daemon-reload
systemctl enable --now hawk-heartbeat.timer >/dev/null
systemctl enable --now hawk-status.timer >/dev/null
systemctl start hawk-status

"$HAWK/caddy/setup.sh" status "127.0.0.1:$GATUS_PORT"
"$HAWK/caddy/setup.sh" hawk /var/lib/hawk-status

# After the sites: a check of a site whose DNS record is new would cache the wrong answer.
systemctl enable gatus >/dev/null
if ((restart_gatus)) || ! systemctl is-active --quiet gatus; then systemctl restart gatus; fi
systemctl is-active --quiet gatus || die "gatus did not start. See journalctl -u gatus"

# Last, so a hawk-notifyd failure does not skip caddy or gatus.
# (podman + postgres come after it, so their alerts can reach Discord.)
systemctl enable hawk-notifyd >/dev/null
if ((restart_notify)) || ! systemctl is-active --quiet hawk-notifyd; then systemctl restart hawk-notifyd; fi
for _ in $(seq 1 30); do curl -fsS -m 2 "http://127.0.0.1:$NOTIFY_PORT/healthz" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS -m 2 "http://127.0.0.1:$NOTIFY_PORT/healthz" >/dev/null 2>&1 || die "hawk-notifyd did not start. See journalctl -u hawk-notifyd"

step "podman + postgres"
if ! command -v podman >/dev/null; then DEBIAN_FRONTEND=noninteractive apt-get install -y podman uidmap netavark aardvark-dns; fi
# hawk-runner builds images rootless: it needs subuid ranges and a user session.
if ! grep -q '^hawk-runner:' /etc/subuid 2>/dev/null; then
  usermod --add-subuids 200000-265535 --add-subgids 200000-265535 hawk-runner
fi
loginctl enable-linger hawk-runner
if [[ ! -f $ETC/postgres.env ]]; then
  install -m 0600 /dev/null "$ETC/postgres.env"
  printf 'POSTGRES_PASSWORD=%s\n' "$(openssl rand -hex 32)" >"$ETC/postgres.env"
fi
install -d -m 0755 /etc/containers/systemd /var/lib/hawk /var/lib/hawk/apps "$ETC/apps"
install -d -m 0700 "$ETC/db" /var/lib/postgres
install -d -o hawk-runner -g hawk-runner -m 0750 /var/lib/hawk-images
restart_postgres=0
for f in "$HERE"/containers/*; do
  dest=/etc/containers/systemd/$(basename "$f")
  if [[ ! -f $dest ]] || ! cmp -s "$f" "$dest"; then
    cp "$f" "$dest"
    restart_postgres=1
  fi
done
if ((restart_postgres)); then systemctl daemon-reload; fi
if ((restart_postgres)) || ! systemctl is-active --quiet postgres; then systemctl restart postgres; fi
for _ in $(seq 1 60); do podman exec postgres pg_isready -q -U postgres 2>/dev/null && break; sleep 1; done
podman exec postgres pg_isready -q -U postgres || die "postgres did not start. See journalctl -u postgres"
if [[ -z $(podman exec postgres psql -U postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'apps'") ]]; then
  podman exec postgres createdb -U postgres apps
fi
podman exec postgres psql -q -U postgres -d apps -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm' -c 'CREATE EXTENSION IF NOT EXISTS vector'
systemctl enable --now hawk-backup.timer >/dev/null

cat <<EOF

Done. Status pages: https://hawk.$DOMAIN (deploys) and https://status.$DOMAIN (uptime).
Notify service: http://127.0.0.1:$NOTIFY_PORT/v1/messages (Discord token: sudo -e $ETC/hawk.env, then sudo systemctl restart hawk-notifyd)
Test the alerts:  sudo hawk notify "hello from hawk"  &&  sudo systemctl start hawk-heartbeat

Next, for each app:
  (one time) sudo hawk runner https://github.com/andrew-personal-software <token>
    token: gh api -X POST orgs/andrew-personal-software/actions/runners/registration-token -q .token
  sudo hawk setup <app> [checkout]
EOF
