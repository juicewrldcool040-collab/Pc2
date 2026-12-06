#!/usr/bin/env bash
# =============================================================================
#  FreeCloudPC (all-in-one) — turn a free Oracle Cloud (Always Free) Ubuntu VM into a
#  private remote desktop you can open from Windows, Mac, Android or iPhone.
#
#  Stack:  XFCE desktop  +  xrdp (Remote Desktop)  +  Tailscale (private network)
#  Cost:   $0 on Oracle's Always Free Ampere A1 shape
#
#  Usage (on the VM, after SSHing in):
#     curl -fsSLO <where you host this>/freecloudpc.sh   # or upload it
#     sudo bash freecloudpc-full.sh
#  Optional flags:
#     --authkey tskey-auth-xxxx      Tailscale auth key (otherwise prompted)
#     --password 'MyPass123'         Desktop login password (otherwise prompted)
#     --user ubuntu                  Linux user to log in as (default: ubuntu)
#     --apps "vlc gimp"              Extra apt packages to install
# =============================================================================
set -euo pipefail

TS_AUTHKEY=""
DESKTOP_PASS=""
DESKTOP_USER="ubuntu"
EXTRA_APPS=""
GEOMETRY="1280x720"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --authkey)  TS_AUTHKEY="$2"; shift 2 ;;
    --password) DESKTOP_PASS="$2"; shift 2 ;;
    --user)     DESKTOP_USER="$2"; shift 2 ;;
    --apps)     EXTRA_APPS="$2"; shift 2 ;;
    --size)     GEOMETRY="$2"; shift 2 ;;
    -h|--help)  sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

c_cyan='\033[1;36m'; c_green='\033[1;32m'; c_yellow='\033[1;33m'; c_red='\033[1;31m'; c_off='\033[0m'
step() { echo -e "\n${c_cyan}==> $*${c_off}"; }
ok()   { echo -e "    ${c_green}$*${c_off}"; }
warn() { echo -e "    ${c_yellow}$*${c_off}"; }
die()  { echo -e "${c_red}ERROR: $*${c_off}" >&2; exit 1; }

# --- Checks ------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run with sudo:  sudo bash $0"
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "This script supports Ubuntu (22.04 or 24.04). Detected: ${PRETTY_NAME:-unknown}"
id "$DESKTOP_USER" &>/dev/null || die "User '$DESKTOP_USER' doesn't exist. Use --user <name>."

if [[ -z "$TS_AUTHKEY" ]]; then
  read -rsp "Paste your Tailscale auth key (tskey-auth-...): " TS_AUTHKEY; echo
fi
[[ "$TS_AUTHKEY" == tskey-* ]] || die "That doesn't look like a Tailscale auth key."

if [[ -z "$DESKTOP_PASS" ]]; then
  read -rsp "Choose a desktop password for '$DESKTOP_USER' (8+ chars): " DESKTOP_PASS; echo
  read -rsp "Repeat it: " p2; echo
  [[ "$DESKTOP_PASS" == "$p2" ]] || die "Passwords don't match."
fi
[[ ${#DESKTOP_PASS} -ge 8 ]] || die "Password must be at least 8 characters."

export DEBIAN_FRONTEND=noninteractive

# --- 1. Swap (helps a lot on small free VMs) ---------------------------------
step "Adding 4 GB swap"
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  ok "Swap on"
else
  ok "Swap already present"
fi

# --- 2. Desktop --------------------------------------------------------------
step "Installing XFCE desktop (takes a few minutes)"
apt-get update -y
apt-get install -y --no-install-recommends \
  xfce4 xfce4-goodies xfce4-terminal dbus-x11 xorg \
  xrdp xorgxrdp \
  fonts-noto fonts-noto-color-emoji \
  file-roller mousepad ristretto thunar-archive-plugin \
  curl ca-certificates iptables-persistent
ok "Desktop installed"

step "Installing a web browser"
if apt-get install -y firefox-esr 2>/dev/null; then
  ok "Firefox ESR installed"
else
  # Ubuntu ships Firefox as a snap
  snap install firefox && ok "Firefox (snap) installed" || warn "Browser install failed — install one later"
fi

if [[ -n "$EXTRA_APPS" ]]; then
  step "Installing extra apps: $EXTRA_APPS"
  # shellcheck disable=SC2086
  apt-get install -y $EXTRA_APPS || warn "Some extra apps failed to install"
fi

# --- 3. xrdp config ----------------------------------------------------------
step "Configuring Remote Desktop (xrdp)"
echo "$DESKTOP_USER:$DESKTOP_PASS" | chpasswd
sudo -u "$DESKTOP_USER" bash -c 'echo "xfce4-session" > ~/.xsession'
adduser xrdp ssl-cert >/dev/null 2>&1 || true

# Snappier sessions: cap colour depth at 24-bit and turn on compression
sed -i 's/^#\?max_bpp=.*/max_bpp=24/' /etc/xrdp/xrdp.ini
sed -i 's/^#\?bitmap_compression=.*/bitmap_compression=true/' /etc/xrdp/xrdp.ini
sed -i 's/^#\?bulk_compression=.*/bulk_compression=true/' /etc/xrdp/xrdp.ini

# Stop the "authentication required to create a color managed device" popups
mkdir -p /etc/polkit-1/localauthority/50-local.d
cat > /etc/polkit-1/localauthority/50-local.d/45-allow-colord.pkla <<'EOF'
[Allow Colord all Users]
Identity=unix-user:*
Action=org.freedesktop.color-manager.create-device;org.freedesktop.color-manager.create-profile;org.freedesktop.color-manager.delete-device;org.freedesktop.color-manager.delete-profile;org.freedesktop.color-manager.modify-device;org.freedesktop.color-manager.modify-profile
ResultAny=no
ResultInactive=no
ResultActive=yes
EOF

systemctl enable --now xrdp
systemctl restart xrdp
ok "xrdp running on port 3389"

# --- 4. Tailscale ------------------------------------------------------------
step "Installing Tailscale"
curl -fsSL https://tailscale.com/install.sh | sh
systemctl enable --now tailscaled
tailscale up --authkey="$TS_AUTHKEY" --hostname="freecloudpc" --reset

TS_IP=""
for _ in $(seq 1 15); do
  TS_IP="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  [[ -n "$TS_IP" ]] && break
  sleep 2
done
[[ -n "$TS_IP" ]] || die "No Tailscale IP. Check that the auth key is valid and not expired."
ok "Tailscale IP: $TS_IP"

# --- 5. Firewall: Remote Desktop only over Tailscale -------------------------
step "Locking Remote Desktop to your Tailscale network"
# Oracle's Ubuntu images ship strict iptables rules; allow 3389 only via tailscale0
iptables -C INPUT -i tailscale0 -p tcp --dport 3389 -j ACCEPT 2>/dev/null \
  || iptables -I INPUT 1 -i tailscale0 -p tcp --dport 3389 -j ACCEPT
iptables -C INPUT -p tcp --dport 3389 -j DROP 2>/dev/null \
  || iptables -A INPUT -p tcp --dport 3389 -j DROP
netfilter-persistent save >/dev/null
ok "Port 3389 reachable only from your own devices"


USER_HOME="$(getent passwd "$DESKTOP_USER" | cut -d: -f6)"
WEB=/opt/freecloudpc-web

# --- 6. Phone app: packages -------------------------------------------------------------
step "Installing VNC server and web client"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y tigervnc-standalone-server tigervnc-common novnc websockify python3
ok "Installed"

# --- 7. Phone app password ---------------------------------------------------------
step "Setting the app password"
echo "    Note: VNC only uses the first 8 characters of the password."
while true; do
  read -rsp "    App password (6-8 chars): " P1; echo
  read -rsp "    Repeat it: " P2; echo
  [[ "$P1" == "$P2" ]] || { warn "Didn't match, try again."; continue; }
  [[ ${#P1} -ge 6 ]]   || { warn "Use at least 6 characters."; continue; }
  break
done
install -d -o "$DESKTOP_USER" -g "$DESKTOP_USER" -m 700 "$USER_HOME/.vnc"
printf '%s\n' "$P1" | vncpasswd -f > "$USER_HOME/.vnc/passwd"
chown "$DESKTOP_USER:$DESKTOP_USER" "$USER_HOME/.vnc/passwd"; chmod 600 "$USER_HOME/.vnc/passwd"
unset P1 P2

cat > "$USER_HOME/.vnc/xstartup" <<'EOF'
#!/bin/sh
unset SESSION_MANAGER
unset DBUS_SESSION_BUS_ADDRESS
exec dbus-launch --exit-with-session startxfce4
EOF
chown "$DESKTOP_USER:$DESKTOP_USER" "$USER_HOME/.vnc/xstartup"; chmod 755 "$USER_HOME/.vnc/xstartup"
ok "Password set"

# --- 8. Phone app services -------------------------------------------------------------
step "Creating background services"
cat > /etc/systemd/system/freecloudpc-vnc.service <<EOF
[Unit]
Description=FreeCloudPC VNC desktop
After=network.target

[Service]
Type=simple
User=$DESKTOP_USER
WorkingDirectory=$USER_HOME
ExecStartPre=-/usr/bin/tigervncserver -kill :1
ExecStart=/usr/bin/tigervncserver :1 -fg -localhost yes -geometry $GEOMETRY -depth 24 -xstartup $USER_HOME/.vnc/xstartup -SecurityTypes VncAuth -PasswordFile $USER_HOME/.vnc/passwd
ExecStop=/usr/bin/tigervncserver -kill :1
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/freecloudpc-web.service <<EOF
[Unit]
Description=FreeCloudPC web client
After=freecloudpc-vnc.service
Requires=freecloudpc-vnc.service

[Service]
Type=simple
ExecStart=/usr/bin/websockify --web $WEB 127.0.0.1:6080 127.0.0.1:5901
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# --- 9. Phone app files --------------------------------------------------------
step "Building the FreeCloudPC web app"
rm -rf "$WEB"; cp -r /usr/share/novnc "$WEB"

echo 'iVBORw0KGgoAAAANSUhEUgAAAMAAAADACAYAAABS3GwHAAAC60lEQVR42u3dIVIrQRiF0ZtUqpDBhS0QHA7LMlggy8DicBRbQGJRQVFQuBSQmu57jn6CnvzfdJMML6vtbn8IlFq7BAgABAACAAGAAEAAIAAQAAgABAACAAGAAEAAIAAQAAgABAACAAGAAEAAIAAQAAgABAACAAGAAEAAIAAQAAgABAACAAGAAEAAIAAQAAgAjrRxCZbj8v7pqH//cnftov3SarvbH1yGMQZeEAIw9GIQgKEXgwAMvhAEYPCFEG+DGv75fkYBGH4/qyOQYXIksgMYfmsQgMGxFgEYGGsSgEGxNgEYEGsUgMGwVgGAANwRrVkABsHaBWAAXAMBQDwL5C4XzwzFH8UbeOwABt8u0LsDGHpqfwk2/FQegQy+Y1DtDmD4qQ3A8FMbgOF3nWsDMPzUBmD4qQ3A8JPWt0ENf7wl2hqA4ReCIxCLuiGNeFNau/vT/NoMdwQy/I5FjkC4WQkAEZQF4PgjAjsANAbg7m8XsAMgAgGAALAL9ATg/C8COwAIAASAY5AAQAAgAByDBAACAAGAAGCiAGb8bioEAAIAAYAAQAAgAOJ/jhNA/EVYPAskABAACAAEAAKAP7JxCb483p7VrPXm4d0LbgfoHP7G9QrAMFh3Bv6OsP/60OTnEJxfXE3/or+9Pi/iOOST4IVpGP6mdQoAZgnAn0XGg3B2ACgOwC7g7l+/A4jA8NcfgURg+Ot/BxCB16v+l2AReJ3S/jDc58X1Z5MGv/pp0O8XWwyGPrM9C5QTPBfT9IhA67p9EAYCAAGAABAACAAEAAIAAYAAQAAgABAACAAEAAIAAYAAQAAgABAACCATfHOKdcZXJBmI+LYYO4AhsG4BGAbrdQTitMcrg2oHAAGAAEAAIAAQAMTboPHJcbxtagcw/PGcjwAMlwgEAAIAAYAA0vYOi3eCBFA7XIY/PgcAOwAIAAQAAgABgABAACAAEAACAAGAAEAAIAAQAAgABAACAAGAAEAAIAAQAAzqA6n64L0mO5lWAAAAAElFTkSuQmCC' | base64 -d > "$WEB/icon-192.png"
echo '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' | base64 -d > "$WEB/icon-512.png"

cat > "$WEB/manifest.json" <<'EOF'
{
  "name": "FreeCloudPC",
  "short_name": "FreeCloudPC",
  "description": "Your free cloud desktop",
  "start_url": "/vnc.html?autoconnect=true&resize=remote&reconnect=true&reconnect_delay=2000&show_dot=true",
  "scope": "/",
  "display": "fullscreen",
  "orientation": "landscape",
  "background_color": "#0f172a",
  "theme_color": "#0f172a",
  "icons": [
    { "src": "/icon-192.png", "sizes": "192x192", "type": "image/png", "purpose": "any maskable" },
    { "src": "/icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any maskable" }
  ]
}
EOF

# Minimal service worker so Chrome treats it as an installable app
cat > "$WEB/sw.js" <<'EOF'
self.addEventListener('install', e => self.skipWaiting());
self.addEventListener('activate', e => self.clients.claim());
self.addEventListener('fetch', e => {});
EOF

# Landing page: sends you straight into the desktop
cat > "$WEB/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>FreeCloudPC</title>
<link rel="manifest" href="/manifest.json"><meta name="theme-color" content="#0f172a">
<link rel="icon" href="/icon-192.png">
<meta http-equiv="refresh" content="0; url=/vnc.html?autoconnect=true&resize=remote&reconnect=true&reconnect_delay=2000&show_dot=true">
</head><body style="background:#0f172a;color:#e2e8f0;font-family:sans-serif;text-align:center;padding-top:30vh">
Opening FreeCloudPC…
</body></html>
EOF

# Hook manifest, icon and service worker into the noVNC page
python3 - "$WEB/vnc.html" <<'EOF'
import sys
p = sys.argv[1]; h = open(p, encoding="utf-8").read()
tags = ('<link rel="manifest" href="/manifest.json">'
        '<meta name="theme-color" content="#0f172a">'
        '<meta name="mobile-web-app-capable" content="yes">'
        '<link rel="apple-touch-icon" href="/icon-192.png">'
        '<link rel="icon" href="/icon-192.png">'
        '<script>if("serviceWorker" in navigator)navigator.serviceWorker.register("/sw.js");</script>')
if 'rel="manifest"' not in h:
    h = h.replace("</head>", tags + "</head>", 1)
h = h.replace("<title>noVNC</title>", "<title>FreeCloudPC</title>")
open(p, "w", encoding="utf-8").write(h)
EOF
ok "Web app built"

systemctl daemon-reload
systemctl enable --now freecloudpc-vnc.service
sleep 3
systemctl enable --now freecloudpc-web.service
sleep 2
systemctl is-active --quiet freecloudpc-vnc  || die "VNC desktop failed to start:  journalctl -u freecloudpc-vnc -n 50"
systemctl is-active --quiet freecloudpc-web  || die "Web client failed to start:  journalctl -u freecloudpc-web -n 50"
ok "Desktop and web client running (local only)"

# --- 10. Publish over HTTPS to your tailnet ----------------------------------
step "Publishing over HTTPS (private to your Tailscale devices)"
TS_NAME="$(tailscale status --json | python3 -c 'import sys,json;print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
if tailscale serve --bg --https=443 http://127.0.0.1:6080 >/dev/null 2>&1; then
  URL="https://$TS_NAME/"
  ok "Published at $URL"
else
  URL=""
  warn "Tailscale couldn't enable HTTPS. In the Tailscale admin console go to"
  warn "DNS → enable MagicDNS and HTTPS Certificates, then run:"
  warn "   sudo tailscale serve --bg --https=443 http://127.0.0.1:6080"
fi

echo -e "${c_green}
=============================================================
  FreeCloudPC is ready
=============================================================
  On your Android phone:
    1. Install Tailscale from the Play Store, sign in, turn it on
    2. Open Chrome and go to:
         ${URL:-https://$TS_NAME/  (after enabling HTTPS, see above)}
    3. Tap ⋮ → \"Install app\" (or \"Add to Home screen\" → Install)
    4. Launch FreeCloudPC from your home screen, enter your app password

  Tip: tap the small tab on the left edge for the keyboard,
       settings and full-screen controls.
=============================================================${c_off}"
