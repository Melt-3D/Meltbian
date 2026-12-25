#!/bin/bash
#
# Armbian image customization for a Klipper printer host (BTT CB1).
# Installs: Klipper, Moonraker, Mainsail (+ mainsail-config), Crowsnest,
#           KlipperScreen (X11 backend), moonraker-obico.
#
# Runs as root in the target chroot (arm64 under qemu). systemd is not
# running: services are enabled here and start on first boot.
# Args: $1=RELEASE $2=LINUXFAMILY $3=BOARD $4=BUILD_DESKTOP $5=ARCH

set -euo pipefail

KUSER=melt
KHOME=/home/${KUSER}
PDATA=${KHOME}/printer_data
OBICO_SERVER=https://cloud.melt3d.eu

export DEBIAN_FRONTEND=noninteractive

# Run a command as the service user. No pip cache keeps the image small.
as_user() { sudo -H -u "${KUSER}" env PIP_NO_CACHE_DIR=1 SKIP_CYTHON=1 "$@"; }
# Write stdin to a file owned by the service user.
write_as_user() { as_user tee "$1" > /dev/null; }
apt_install() { apt-get install -y --no-install-recommends "$@"; }

# --- System packages ---------------------------------------------------------
apt-get update
apt_install sudo git curl unzip nginx polkitd

# Klipper host (no MCU firmware toolchains: build firmware on a PC)
apt_install virtualenv python3-dev libffi-dev build-essential

# Moonraker (scripts/system-dependencies.json)
apt_install python3-virtualenv libopenjp2-7 libsodium-dev zlib1g-dev \
	libjpeg-dev packagekit wireless-tools

# KlipperScreen: X11 backend + PyGObject build deps (scripts/KlipperScreen-install.sh)
apt_install xinit xauth xinput x11-xserver-utils xserver-xorg-legacy \
	xserver-xorg-input-evdev xserver-xorg-input-libinput xserver-xorg-video-fbdev \
	libgirepository1.0-dev gcc libcairo2-dev pkg-config gir1.2-gtk-3.0 \
	gir1.2-nm-1.0 librsvg2-common libdbus-glib-1-dev autoconf python3-venv \
	libsystemd-dev libmpv-dev fonts-dejavu-core kbd

# moonraker-obico
apt_install python3-pip ffmpeg janus

# --- Service user ------------------------------------------------------------
useradd -m -s /bin/bash -G dialout,tty,video "${KUSER}"
passwd -l "${KUSER}"     # no password login; manage the printer via Mainsail
chmod 711 "${KHOME}"     # nginx (www-data) must reach ~/mainsail
cd "${KHOME}"

as_user mkdir -p "${PDATA}"/{config,logs,gcodes,comms,systemd}

# --- Klipper (Melt-3D fork) -------------------------------------------------
# The Melta slicer emits V/W offsets and G16. Keep the tested revision
# on a tracking branch so Moonraker can still identify the upstream.
KLIPPER_REV=2a2e3c3de14893355757e8cd718ddcb6705a113c
as_user git clone --branch dev https://github.com/Melt-3D/Klipper.git "${KHOME}/klipper"
as_user git -C "${KHOME}/klipper" checkout -B dev "${KLIPPER_REV}"
as_user git -C "${KHOME}/klipper" branch --set-upstream-to=origin/dev dev
# The pinned fork assumes a different account's home. Use Klipper's
# selected SD file and fail a probe without first-layer metadata.
# Drop the local patch once the fork includes it, before updating the pin.
as_user git -C "${KHOME}/klipper" apply /tmp/overlay/melta/klipper-g16.patch
as_user virtualenv -p python3 "${KHOME}/klippy-env"
as_user "${KHOME}/klippy-env/bin/pip" install -r "${KHOME}/klipper/scripts/klippy-requirements.txt"
# Build the C helper now, so the first boot does not compile it.
as_user "${KHOME}/klippy-env/bin/python" -c \
	"import sys; sys.path.insert(0, '${KHOME}/klipper/klippy'); import chelper; chelper.get_ffi()"

cat > /etc/systemd/system/klipper.service << EOF
[Unit]
Description=Klipper 3D printer host
After=network-online.target
Wants=udev.target

[Service]
Type=simple
User=${KUSER}
ExecStart=${KHOME}/klippy-env/bin/python ${KHOME}/klipper/klippy/klippy.py ${PDATA}/config/printer.cfg -I ${PDATA}/comms/klippy.serial -l ${PDATA}/logs/klippy.log -a ${PDATA}/comms/klippy.sock
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

# --- Moonraker ---------------------------------------------------------------
as_user git clone https://github.com/Melt-3D/Moonraker.git "${KHOME}/moonraker"
as_user virtualenv -p python3 "${KHOME}/moonraker-env"
as_user "${KHOME}/moonraker-env/bin/pip" install -r "${KHOME}/moonraker/scripts/moonraker-requirements.txt"

write_as_user "${PDATA}/systemd/moonraker.env" << EOF
MOONRAKER_DATA_PATH="${PDATA}"
MOONRAKER_ARGS="-m moonraker"
PYTHONPATH="${KHOME}/moonraker"
EOF

groupadd -f moonraker-admin
# Unit text matches Moonraker's own template (SV1), so its service validation passes.
cat > /etc/systemd/system/moonraker.service << EOF
# systemd service file for moonraker
[Unit]
Description=API Server for Klipper SV1
Requires=network-online.target
After=network-online.target

[Install]
WantedBy=multi-user.target

[Service]
Type=simple
User=${KUSER}
SupplementaryGroups=moonraker-admin
RemainAfterExit=yes
EnvironmentFile=${PDATA}/systemd/moonraker.env
ExecStart=${KHOME}/moonraker-env/bin/python \$MOONRAKER_ARGS
Restart=always
RestartSec=10
EOF

# PolicyKit: let Moonraker manage services, reboot, shut down and run
# PackageKit updates (scripts/set-policykit-rules.sh).
cat > /etc/polkit-1/rules.d/moonraker.rules << 'EOF'
// Allow Moonraker User to manage systemd units, reboot and shutdown the system
polkit.addRule(function(action, subject) {
    if ((action.id == "org.freedesktop.systemd1.manage-units" ||
         action.id == "org.freedesktop.login1.power-off" ||
         action.id == "org.freedesktop.login1.power-off-multiple-sessions" ||
         action.id == "org.freedesktop.login1.reboot" ||
         action.id == "org.freedesktop.login1.reboot-multiple-sessions" ||
         action.id == "org.freedesktop.login1.halt" ||
         action.id == "org.freedesktop.login1.halt-multiple-sessions" ||
         action.id.startsWith("org.freedesktop.packagekit.")) &&
        subject.user == "@KUSER@") {
        // Only allow processes with the "moonraker-admin" supplementary group
        var regex = "^Groups:.+?\\s@GID@[\\s\\0]";
        var cmdpath = "/proc/" + subject.pid.toString() + "/status";
        try {
            polkit.spawn(["grep", "-Po", regex, cmdpath]);
            return polkit.Result.YES;
        } catch (error) {
            return polkit.Result.NOT_HANDLED;
        }
    }
});
EOF
sed -i -e "s|@KUSER@|${KUSER}|" \
	-e "s|@GID@|$(getent group moonraker-admin | cut -d: -f3)|" \
	/etc/polkit-1/rules.d/moonraker.rules

# --- Mainsail + mainsail-config ----------------------------------------------
as_user mkdir -p "${KHOME}/mainsail"
as_user curl -fsSL -o "${KHOME}/mainsail.zip" \
	https://github.com/Melt-3D/Mainsail/releases/latest/download/mainsail.zip
as_user unzip -q "${KHOME}/mainsail.zip" -d "${KHOME}/mainsail"
rm -f "${KHOME}/mainsail.zip"

as_user git clone https://github.com/Melt-3D/Mainsail-config.git "${KHOME}/mainsail-config"
as_user ln -sf "${KHOME}/mainsail-config/mainsail.cfg" "${PDATA}/config/mainsail.cfg"

cat > /etc/nginx/conf.d/upstreams.conf << 'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

upstream apiserver {
    ip_hash;
    server 127.0.0.1:7125;
}
EOF

cat > /etc/nginx/sites-available/mainsail << 'EOF'
server {
    listen 80 default_server;
    root @KHOME@/mainsail;
    index index.html;
    server_name _;

    # Large G-code uploads
    client_max_body_size 0;
    proxy_request_buffering off;

    location / {
        try_files $uri $uri/ /index.html;
    }

    location = /index.html {
        add_header Cache-Control "no-store, no-cache, must-revalidate";
    }

    location /websocket {
        proxy_pass http://apiserver/websocket;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_read_timeout 86400;
    }

    location ~ ^/(printer|api|access|machine|server)/ {
        proxy_pass http://apiserver$request_uri;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Scheme $scheme;
    }

    # Crowsnest camera 1 (ustreamer on port 8080)
    location /webcam/ {
        postpone_output 0;
        proxy_buffering off;
        proxy_ignore_headers X-Accel-Buffering;
        access_log off;
        proxy_pass http://127.0.0.1:8080/;
    }
}
EOF
sed -i "s|@KHOME@|${KHOME}|" /etc/nginx/sites-available/mainsail
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/mainsail /etc/nginx/sites-enabled/mainsail

# --- Crowsnest (upstream installer, unattended mode) -------------------------
# Adds the Mainsail apt repo and installs ustreamer from it.
as_user git clone https://github.com/Melt-3D/Crowsnest.git "${KHOME}/crowsnest"
(
	cd "${KHOME}/crowsnest"
	CROWSNEST_UNATTENDED=1 CROWSNEST_ADD_CROWSNEST_MOONRAKER=0 BASE_USER="${KUSER}" \
		bash tools/install.sh
)

# --- KlipperScreen -----------------------------------------------------------
as_user git clone https://github.com/Melt-3D/KlipperScreen.git "${KHOME}/KlipperScreen"
as_user python3 -m venv "${KHOME}/.KlipperScreen-env"
# PyGObject and pycairo compile from source here; slow under qemu.
as_user "${KHOME}/.KlipperScreen-env/bin/pip" install --disable-pip-version-check \
	-r "${KHOME}/KlipperScreen/scripts/KlipperScreen-requirements.txt"

sed -e "s|KS_USER|${KUSER}|g" \
	-e "s|KS_ENV|${KHOME}/.KlipperScreen-env|g" \
	-e "s|KS_DIR|${KHOME}/KlipperScreen|g" \
	-e "s|KS_BACKEND|X|g" \
	"${KHOME}/KlipperScreen/scripts/KlipperScreen.service" \
	> /etc/systemd/system/KlipperScreen.service

cat > /etc/X11/Xwrapper.config << 'EOF'
allowed_users=anybody
needs_root_rights=yes
EOF

# TFT35 SPI display (fbtft, 480x320) and its touch controller (tsc2007).
# The udev symlink gives X a fixed path: the fb number depends on probe order.
cat > /etc/udev/rules.d/99-tft35.rules << 'EOF'
SUBSYSTEM=="graphics", KERNEL=="fb[0-9]*", ATTR{name}=="fb_st7796s", SYMLINK+="fb_tft35", GROUP="video", MODE="0660"
EOF

mkdir -p /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/50-tft35.conf << 'EOF'
Section "ServerFlags"
    Option "AutoAddGPU" "off"
EndSection

Section "Device"
    Identifier "TFT35"
    Driver "fbdev"
    Option "fbdev" "/dev/fb_tft35"
EndSection

Section "Screen"
    Identifier "TFT35 Screen"
    Device "TFT35"
EndSection
EOF

if grep -q '^overlays=' /boot/armbianEnv.txt; then
	grep -q '^overlays=.*tft35_spi' /boot/armbianEnv.txt ||
		sed -i 's/^overlays=\(.*\)/overlays=\1 tft35_spi/' /boot/armbianEnv.txt
else
	echo 'overlays=tft35_spi' >> /boot/armbianEnv.txt
fi

groupadd -f klipperscreen
groupadd -f network
groupadd -f netdev
usermod -aG klipperscreen,network,netdev "${KUSER}"

cat > /etc/polkit-1/rules.d/KlipperScreen.rules << 'EOF'
polkit.addRule(function(action, subject) {
    if (action.id.indexOf("org.freedesktop.NetworkManager.") == 0 &&
        subject.isInGroup("network")) {
        return polkit.Result.YES;
    }
});
polkit.addRule(function(action, subject) {
    if ((action.id == "org.freedesktop.login1.power-off" ||
         action.id == "org.freedesktop.login1.power-off-multiple-sessions" ||
         action.id == "org.freedesktop.login1.reboot" ||
         action.id == "org.freedesktop.login1.reboot-multiple-sessions" ||
         action.id == "org.freedesktop.login1.halt" ||
         action.id == "org.freedesktop.login1.halt-multiple-sessions" ||
         action.id.startsWith("org.freedesktop.NetworkManager.")) &&
        subject.isInGroup("klipperscreen")) {
        return polkit.Result.YES;
    }
});
EOF

# Password panel: root helper that sets the password of the printer user.
# A set password can only be changed with the current password.
cat > /usr/local/sbin/user-set-password << 'EOF'
#!/bin/bash
# Set the password of the printer user (KlipperScreen password panel).
#   user-set-password --status   print "set" or "unset"
#   user-set-password            stdin line 1: current password (empty if unset)
#                                stdin line 2: new password
set -euo pipefail

USER_NAME=@KUSER@
MIN_LEN=8

hash="$(getent shadow "${USER_NAME}" | cut -d: -f2)"
# Empty, locked ("!...") or disabled ("*") hash: no usable password yet.
has_password() { [[ -n "${hash}" && "${hash}" != '!'* && "${hash}" != '*'* ]]; }

if [[ "${1:-}" == "--status" ]]; then
	if has_password; then echo set; else echo unset; fi
	exit 0
fi
if [[ $# -ne 0 ]]; then
	echo "Usage: user-set-password [--status]" >&2
	exit 2
fi

IFS= read -r current || true
IFS= read -r new || true

if has_password; then
	# Check the current password against the shadow hash. Password and hash
	# go through stdin and the environment, never the command line.
	if ! printf '%s\n' "${current}" | HASH="${hash}" perl -e \
		'my $pw = <STDIN>; chomp $pw; my $c = crypt($pw, $ENV{HASH}); exit(defined $c && $c eq $ENV{HASH} ? 0 : 1)'; then
		sleep 3 # slow down guessing
		echo "The current password is wrong." >&2
		exit 1
	fi
fi

if (( ${#new} < MIN_LEN )); then
	echo "The new password must have at least ${MIN_LEN} characters." >&2
	exit 1
fi

printf '%s:%s\n' "${USER_NAME}" "${new}" | chpasswd
echo "Password changed."
EOF
sed -i "s|@KUSER@|${KUSER}|" /usr/local/sbin/user-set-password
chmod 755 /usr/local/sbin/user-set-password

# sudo for the printer user: only the commands the KlipperScreen panels need.
cat > /etc/sudoers.d/klipperscreen << EOF
# Password panel
${KUSER} ALL=(root) NOPASSWD: /usr/local/sbin/user-set-password "", /usr/local/sbin/user-set-password --status
# Cloud Link panel and CloudConnect link.sh restart the Obico client
${KUSER} ALL=(root) NOPASSWD: /usr/bin/systemctl stop moonraker-obico, /usr/bin/systemctl restart moonraker-obico
EOF
chmod 440 /etc/sudoers.d/klipperscreen
visudo -cf /etc/sudoers.d/klipperscreen

# --- moonraker-obico ---------------------------------------------------------
as_user git clone https://github.com/Melt-3D/CloudConnect.git "${KHOME}/moonraker-obico"
as_user virtualenv -p /usr/bin/python3 --system-site-packages "${KHOME}/moonraker-obico-env"
as_user "${KHOME}/moonraker-obico-env/bin/pip" install -q -r "${KHOME}/moonraker-obico/requirements.txt"

# Not linked yet: on first boot it waits for linking (see notes).
write_as_user "${PDATA}/config/moonraker-obico.cfg" << EOF
[server]
url = ${OBICO_SERVER}

[moonraker]
host = 127.0.0.1
port = 7125

[webcam]
disable_video_streaming = False
# Webcam URLs come from the [webcam cam1] section in moonraker.conf.

[logging]
path = ${PDATA}/logs/moonraker-obico.log

[tunnel]
EOF

write_as_user "${PDATA}/config/moonraker-obico-update.cfg" << EOF
[update_manager moonraker-obico]
type: git_repo
path: ${KHOME}/moonraker-obico
origin: https://github.com/Melt-3D/CloudConnect.git
env: ${KHOME}/moonraker-obico-env/bin/python
requirements: requirements.txt
install_script: install.sh
managed_services:
  moonraker-obico
EOF

as_user ln -sf "${KHOME}/moonraker-obico/include_cfgs/moonraker_obico_macros.cfg" \
	"${PDATA}/config/moonraker_obico_macros.cfg"

cat > /etc/systemd/system/moonraker-obico.service << EOF
#Systemd service file for moonraker-obico
[Unit]
Description=Moonraker-Obico
After=network-online.target moonraker.service

[Install]
WantedBy=multi-user.target

[Service]
Type=simple
User=${KUSER}
WorkingDirectory=${KHOME}/moonraker-obico
ExecStart=${KHOME}/moonraker-obico-env/bin/python3 -m moonraker_obico.app -c ${PDATA}/config/moonraker-obico.cfg
Restart=always
RestartSec=5
EOF

# --- Moonraker config --------------------------------------------------------
write_as_user "${PDATA}/config/moonraker.conf" << 'EOF'
[server]
host: 0.0.0.0
port: 7125
klippy_uds_address: ~/printer_data/comms/klippy.sock

[authorization]
trusted_clients:
    10.0.0.0/8
    127.0.0.0/8
    169.254.0.0/16
    172.16.0.0/12
    192.168.0.0/16
    FE80::/10
    ::1/128
cors_domains:
    *.lan
    *.local
    *://localhost
    *://localhost:*
    *://my.mainsail.xyz

[octoprint_compat]
# Upload from PrusaSlicer/OrcaSlicer with host type "OctoPrint"

[history]

[webcam cam1]
service: mjpegstreamer-adaptive
target_fps: 15
stream_url: /webcam/?action=stream
snapshot_url: /webcam/?action=snapshot

[update_manager]
refresh_interval: 168
enable_auto_refresh: True

# Klipper and Moonraker come from Melt-3D forks. Do not report the expected
# "unofficial remote/branch" anomalies. Warnings (dirty repo, ...) still show.
[update_manager klipper]
report_anomalies: False

[update_manager moonraker]
report_anomalies: False

[update_manager mainsail]
type: web
channel: stable
repo: Melt-3D/Mainsail
path: ~/mainsail

[update_manager mainsail-config]
type: git_repo
primary_branch: master
path: ~/mainsail-config
origin: https://github.com/Melt-3D/Mainsail-config.git
managed_services: klipper

[update_manager crowsnest]
type: git_repo
path: ~/crowsnest
origin: https://github.com/Melt-3D/Crowsnest.git
primary_branch: v5
managed_services: crowsnest
system_dependencies: system-dependencies.json
virtualenv: ~/crowsnest-env
requirements: requirements.txt

[update_manager KlipperScreen]
type: git_repo
path: ~/KlipperScreen
origin: https://github.com/Melt-3D/KlipperScreen.git
virtualenv: ~/.KlipperScreen-env
requirements: scripts/KlipperScreen-requirements.txt
system_dependencies: scripts/system-dependencies.json
managed_services: KlipperScreen

[include moonraker-obico-update.cfg]
EOF

# --- Starter printer.cfg -----------------------------------------------------
# Klipper reports a config error until the real printer config is added.
write_as_user "${PDATA}/config/printer.cfg" << 'EOF'
[include mainsail.cfg]
[include moonraker_obico_macros.cfg]

# Add the printer configuration below: [mcu], [printer], steppers, heaters, ...
EOF

# --- CAN bus (can0) ----------------------------------------------------------
# systemd-networkd brings can0 up at 1 Mbit/s, also after the USB-CAN bridge
# re-enumerates (firmware restart). NetworkManager does not manage CAN links.
cat > /etc/systemd/network/80-can.network << 'EOF'
[Match]
Name=can0

[CAN]
BitRate=1M
EOF

cat > /etc/systemd/network/80-can.link << 'EOF'
[Match]
Type=can

[Link]
TransmitQueueLength=1024
EOF

systemctl enable systemd-networkd.service

# --- Branding ----------------------------------------------------------------
# Plymouth boot logo. dpkg-divert keeps the custom watermark when
# armbian-plymouth-theme updates.
PLY=/usr/share/plymouth/themes/armbian
dpkg-divert --local --rename --add "${PLY}/watermark.png"
install -m 644 /tmp/overlay/melta/watermark.png "${PLY}/watermark.png"
install -m 644 /tmp/overlay/melta/bgrt-fallback.png "${PLY}/bgrt-fallback.png"

# Mainsail theme
as_user cp -r /tmp/overlay/melta/mainsail-theme "${PDATA}/config/.theme"

# --- Enable services (start on first boot) -----------------------------------
# crowsnest.service is enabled by its installer.
systemctl enable klipper.service moonraker.service nginx.service \
	KlipperScreen.service moonraker-obico.service

# Do not delay boot waiting for the network. All services above retry on their own.
systemctl mask NetworkManager-wait-online.service systemd-networkd-wait-online.service

# --- No first-login wizard ---------------------------------------------------
# The image is ready on first boot. SSH host keys are still regenerated by
# armbian-firstrun.service.
rm -f /root/.not_logged_in_yet
# No root password login (build default is 1234). Add a user or SSH key here later.
passwd -l root

apt-get clean
