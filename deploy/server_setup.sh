#!/bin/bash
# Set up the cloud server as the AlphaLab engine (D2, decided 9 Dec 2026). One run, as root,
# on a fresh Debian 13 (or 12) server, AFTER deploy/pi_handover.sh has run on the Pi:
#
#     curl -fsSL https://raw.githubusercontent.com/artenzie/alphalab/main/deploy/server_setup.sh -o setup.sh
#     bash setup.sh
#
# It asks you two things: to open a Tailscale login link, and for the Pi's password (once).
# Safe to run again if it stops part way.
#
#  1. system packages, automatic security updates (reboot at 04:00 UTC if one needs it),
#     and a 2 GB swap file on a server with under 2 GB of RAM
#  2. user artem (same paths as on the Pi), SSH keys only
#  3. Tailscale (name alphalab-1) and a firewall: SSH and Tailscale in, nothing else
#  4. the code and its venv
#  5. .env, rclone.conf, the databases and data/active_experiment, copied from the Pi over
#     Tailscale (never printed); then the Pi's data/active_experiment is emptied, so even a
#     restarted Pi timer would do nothing
#  6. the timers, backup and status page (deploy/install.sh), and a test alert to your phone
set -euo pipefail

PI=${PI:-100.83.207.37}
REPO_URL=https://github.com/artenzie/alphalab.git
HOME_A=/home/artem
APP=$HOME_A/alphalab
CTL=/root/.ssh/alphalab-pi.sock
step() { echo; echo "== $*"; }
as_artem() { sudo -u artem -H bash -c "cd $APP && $*"; }

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

step "1/6 system packages and automatic security updates"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get -y -q -o Dpkg::Options::=--force-confold upgrade
apt-get install -y -q git python3-venv python3-pip rclone unattended-upgrades curl ca-certificates \
    ufw sudo openssh-client
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
cat > /etc/apt/apt.conf.d/52alphalab-reboot <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
EOF
timedatectl set-timezone UTC
systemctl enable --now systemd-timesyncd 2>/dev/null || true
mkdir -p /var/log/journal && systemctl restart systemd-journald
if [ ! -f /swapfile ] && [ "$(awk '/MemTotal/ {print $2}' /proc/meminfo)" -lt 1900000 ]; then
    echo "small server: adding a 2 GB swap file so pip and the runs never run out of memory"
    fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap -q /swapfile && swapon /swapfile
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
python3 -c 'import sys; assert sys.version_info >= (3, 11), sys.version' \
    || { echo "Python 3.11 or newer is needed (use the Debian 13 image)" >&2; exit 1; }

step "2/6 user artem, SSH keys only"
id artem >/dev/null 2>&1 || useradd -m -s /bin/bash artem
install -d -m 700 -o artem -g artem $HOME_A/.ssh
install -m 600 -o artem -g artem /root/.ssh/authorized_keys $HOME_A/.ssh/authorized_keys
cat > /etc/ssh/sshd_config.d/10-alphalab.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
systemctl reload ssh

step "3/6 Tailscale and firewall"
command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh
if ! tailscale ip -4 >/dev/null 2>&1; then
    echo ">>> Open the login link below on your laptop and sign in with your Tailscale account."
    tailscale up --hostname=alphalab-1
fi
until tailscale ip -4 >/dev/null 2>&1; do sleep 2; done
echo "Tailscale address: $(tailscale ip -4)"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 22/tcp >/dev/null
ufw allow 41641/udp >/dev/null
ufw allow in on tailscale0 >/dev/null
ufw --force enable >/dev/null
echo "firewall: SSH (keys only) and Tailscale in; the status page is reachable over Tailscale only"

step "4/6 code and venv"
if [ -d $APP/.git ]; then
    sudo -u artem git -C $APP pull --ff-only
else
    sudo -u artem git clone -q $REPO_URL $APP
fi
[ -x $APP/venv/bin/python ] || sudo -u artem python3 -m venv $APP/venv
sudo -u artem $APP/venv/bin/pip install -q --upgrade pip
sudo -u artem $APP/venv/bin/pip install -q -r $APP/requirements.txt

step "5/6 secrets and databases from the Pi ($PI over Tailscale)"
if [ -s $APP/.env ] && ls $APP/data/*.db >/dev/null 2>&1; then
    echo "already copied: skipping (delete $APP/.env to copy again)"
else
    echo ">>> Enter the Pi's password for artem (asked once)."
    rm -f $CTL
    ssh -o StrictHostKeyChecking=accept-new -o ControlMaster=yes -o ControlPath=$CTL -fN "artem@$PI"
    pi() { ssh -o ControlPath=$CTL "artem@$PI" "$@"; }
    if pi 'systemctl is-active --quiet alphalab-tick.timer'; then
        echo "The Pi's timer is still running. On the Pi run: sudo ~/alphalab/deploy/pi_handover.sh" >&2
        exit 1
    fi
    T=$(mktemp -d)
    pi 'cd ~ && tar czf - alphalab/.env alphalab/data/active_experiment .config/rclone/rclone.conf \
            $(ls alphalab/data/*.db | grep -v -- -backup-)' | tar xzf - -C "$T"
    install -m 600 -o artem -g artem "$T/alphalab/.env" $APP/.env
    install -m 644 -o artem -g artem "$T"/alphalab/data/*.db $APP/data/
    install -m 644 -o artem -g artem "$T/alphalab/data/active_experiment" $APP/data/active_experiment
    install -d -m 700 -o artem -g artem $HOME_A/.config $HOME_A/.config/rclone
    install -m 600 -o artem -g artem "$T/.config/rclone/rclone.conf" $HOME_A/.config/rclone/rclone.conf
    rm -rf "$T"
    as_artem "venv/bin/python - <<'EOF'
import pathlib, sqlite3, sys
for db in sorted(pathlib.Path('data').glob('*.db')):
    ok = sqlite3.connect(db).execute('PRAGMA integrity_check').fetchone()[0]
    print(f'  {db.name}: integrity {ok}')
    if ok != 'ok':
        sys.exit('copy is damaged: stop and tell Claude')
EOF"
    pi 'cd ~/alphalab && venv/bin/python -m runner.tick deactivate'
    ssh -o ControlPath=$CTL -O exit "artem@$PI" 2>/dev/null || true
    echo "copied; the Pi's active experiment is now empty, so the Pi can't run the engine"
fi
as_artem "rclone lsd gdrive: >/dev/null && echo 'rclone: Google Drive reachable'"

step "6/6 timers, backup and status page"
$APP/deploy/install.sh
as_artem "venv/bin/python -m runner.status | head -12"
as_artem "venv/bin/python -m runner.alerts test" || echo "(test alert failed: check NTFY_TOPIC)"

echo
echo "All done. The server is now the engine. Status page: http://$(tailscale ip -4):8080/"
echo "Log in from your laptop with:  ssh artem@alphalab-1   (or ssh root@<IPv4> for admin)"
