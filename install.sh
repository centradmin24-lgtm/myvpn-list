#!/usr/bin/env bash
# MyVPN server installer: sing-box with VLESS + Reality, no domain needed.
# Tested target: Debian 11/12, Ubuntu 20.04+ (amd64 / arm64), run as root.
#
# Safe next to an existing WireGuard / other VPN: it only adds its own files
# (/opt/myvpn, /etc/myvpn, myvpn.service), listens on one TCP port, and never
# touches WireGuard, iptables/nftables rules, sysctl or other services.
# If the chosen TCP port is already taken it stops instead of taking it over.
#
#   bash install.sh                 install (or re-print the entry if already installed)
#   bash install.sh uninstall       remove everything
#   bash install.sh password NEW    set / change the connection password (users enter it in the app)
#
# Optional settings (environment variables, remembered for later runs):
#   PASSWORD=888999  PORT=443  SNI=www.microsoft.com  SERVER_ID=de-1  COUNTRY=DE  NAME="Germany"  PUBLIC_IP=1.2.3.4
#   Without PASSWORD the server gets a random key that goes into the server list (no password asked).
set -euo pipefail

SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.9}"
USER_PORT="${PORT:-}"
USER_SNI="${SNI:-}"
CONF_DIR=/etc/myvpn
STATE="$CONF_DIR/state.env"
BIN=/opt/myvpn/sing-box
UNIT=/etc/systemd/system/myvpn.service
# Password -> VLESS UUID (UUID v5). The app computes the same, so only the password has to be shared.
PW_NAMESPACE=6f1c7a52-9b1e-4c1e-9a7e-3d1f2b8c4e10

die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root (sudo bash install.sh)"

if [ "${1:-}" = "uninstall" ]; then
  systemctl disable --now myvpn 2>/dev/null || true
  rm -f "$UNIT"
  rm -rf "$CONF_DIR" /opt/myvpn
  systemctl daemon-reload
  echo "MyVPN server removed."
  exit 0
fi

command -v systemctl >/dev/null || die "systemd is required"
if [ "${1:-}" = "password" ]; then
  PASSWORD="${2:-}"
  [ -n "$PASSWORD" ] || die "usage: bash install.sh password NEW_PASSWORD"
fi

# --- packages ---------------------------------------------------------------
need=()
for c in curl tar; do command -v "$c" >/dev/null || need+=("$c"); done
command -v uuidgen >/dev/null || need+=(uuid-runtime)
if [ ${#need[@]} -gt 0 ]; then
  if command -v apt-get >/dev/null; then
    apt-get update -qq && apt-get install -y -qq "${need[@]}"
  elif command -v dnf >/dev/null; then
    dnf install -y -q "${need[@]}"
  else
    die "please install: ${need[*]}"
  fi
fi

# --- sing-box binary --------------------------------------------------------
case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "unsupported CPU: $(uname -m)" ;;
esac
if ! "$BIN" version 2>/dev/null | grep -q "$SINGBOX_VERSION"; then
  echo "Installing sing-box $SINGBOX_VERSION ($ARCH)..."
  tmp="$(mktemp -d)"
  name="sing-box-${SINGBOX_VERSION}-linux-${ARCH}"
  curl -fsSL -o "$tmp/sb.tar.gz" "https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/${name}.tar.gz"
  tar -xzf "$tmp/sb.tar.gz" -C "$tmp"
  mkdir -p "$(dirname "$BIN")"
  install -m 755 "$tmp/$name/sing-box" "$BIN"
  rm -rf "$tmp"
fi

# --- keys (generated once, reused on re-runs) ---------------------------------
mkdir -p "$CONF_DIR"
chmod 700 "$CONF_DIR"
if [ ! -f "$STATE" ]; then
  UUID="$("$BIN" generate uuid)"
  KP="$("$BIN" generate reality-keypair)"
  PRIVATE_KEY="$(echo "$KP" | awk '/PrivateKey/ {print $2}')"
  PUBLIC_KEY="$(echo "$KP" | awk '/PublicKey/ {print $2}')"
  SHORT_ID="$("$BIN" generate rand 8 --hex)"
  cat > "$STATE" <<EOF
UUID=$UUID
PRIVATE_KEY=$PRIVATE_KEY
PUBLIC_KEY=$PUBLIC_KEY
SHORT_ID=$SHORT_ID
EOF
  chmod 600 "$STATE"
fi
# shellcheck disable=SC1090
. "$STATE"
if [ -n "${PASSWORD:-}" ]; then
  UUID="$(uuidgen --sha1 --namespace "$PW_NAMESPACE" --name "$PASSWORD")"
  AUTH=password
  sed -i '/^UUID=/d;/^AUTH=/d' "$STATE"
  printf 'UUID=%s\nAUTH=password\n' "$UUID" >> "$STATE"
fi
AUTH="${AUTH:-}"

# Port / SNI: what you pass now, else what the last run used, else the defaults.
PORT=443
SNI=www.microsoft.com
# shellcheck disable=SC1090
[ -f "$CONF_DIR/settings.env" ] && . "$CONF_DIR/settings.env"
PORT="${USER_PORT:-$PORT}"
SNI="${USER_SNI:-$SNI}"

# --- refuse to take a port another program already uses -----------------------
if command -v ss >/dev/null; then
  mypid="$(systemctl show -p MainPID --value myvpn 2>/dev/null || echo 0)"
  holder="$(ss -Hltnp "sport = :$PORT" 2>/dev/null | grep -v "pid=${mypid:-0}," || true)"
  if [ -n "$holder" ]; then
    echo "$holder" >&2
    die "TCP port $PORT is already used by another program. No service was started or changed. Pick a free port, e.g.: PORT=8443 bash install.sh"
  fi
fi
printf 'PORT=%s\nSNI=%s\n' "$PORT" "$SNI" > "$CONF_DIR/settings.env"

# --- sing-box server config ---------------------------------------------------
cat > "$CONF_DIR/config.json" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "::",
      "listen_port": $PORT,
      "users": [ { "name": "default", "uuid": "$UUID", "flow": "xtls-rprx-vision" } ],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "reality": {
          "enabled": true,
          "handshake": { "server": "$SNI", "server_port": 443 },
          "private_key": "$PRIVATE_KEY",
          "short_id": [ "$SHORT_ID" ]
        }
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ]
}
EOF
"$BIN" check -c "$CONF_DIR/config.json" || die "generated config failed sing-box check"

cat > "$UNIT" <<EOF
[Unit]
Description=MyVPN (sing-box VLESS Reality)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$BIN run -c $CONF_DIR/config.json
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now myvpn >/dev/null 2>&1
systemctl restart myvpn
sleep 1
systemctl is-active --quiet myvpn || { journalctl -u myvpn -n 20 --no-pager; die "service did not start"; }

# --- firewall -----------------------------------------------------------------
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow "$PORT"/tcp >/dev/null
fi

# --- print the entry for servers.json -------------------------------------------
if [ -z "${PUBLIC_IP:-}" ]; then
  PUBLIC_IP="$(curl -4 -fsS --max-time 5 https://api.ipify.org || curl -4 -fsS --max-time 5 https://ifconfig.me || true)"
fi
[ -n "$PUBLIC_IP" ] || PUBLIC_IP="SET_THIS_SERVER_IP"
SERVER_ID="${SERVER_ID:-$(hostname -s)}"
COUNTRY="${COUNTRY:-}"
NAME="${NAME:-$SERVER_ID}"

echo
echo "MyVPN server is running on port $PORT."
echo "Add this entry to the \"servers\" array in servers/servers.json, then run: node tools/sign.js"
echo "----------------------------------------------------------------------"
[ "$AUTH" = password ] && echo "(connection password is set: users enter it in the app; change it with: bash install.sh password NEW)"
cat <<EOF
{
  "id": "$SERVER_ID",
  "name": { "uk": "$NAME", "ru": "$NAME", "en": "$NAME" },
  "country": "$COUNTRY",
  "enabled": true,
  "type": "vless-reality",
  "host": "$PUBLIC_IP",
  "port": $PORT,
  $( [ "$AUTH" = password ] && echo '"auth": "password",' || echo "\"uuid\": \"$UUID\"," )
  "flow": "xtls-rprx-vision",
  "sni": "$SNI",
  "public_key": "$PUBLIC_KEY",
  "short_id": "$SHORT_ID"
}
EOF
echo "----------------------------------------------------------------------"
