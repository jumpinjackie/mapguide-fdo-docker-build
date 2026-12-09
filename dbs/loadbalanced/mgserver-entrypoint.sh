#!/bin/bash
#
# Per-container identity for one member of a MapGuide site.
#
# The installer produces a *site* server: it writes MachineIp and SiteConnectionProperties.IpAddress
# as the same value, which is the site-server rule in MgServerManager::Initialize(). This script
# rewrites only the identity keys, so a support server is the same image with different MG_*
# environment variables.
#
# MG_MACHINE_IP  this container's fixed address (must be non-loopback)
# MG_SITE_IP     the site server's fixed address
# MG_IS_SITE_SERVER  1 for the site server, 0 for a support server
# MG_WORKER_NAME / MG_WORKER_IP  the support server to pre-seed into the site's server list
set -euo pipefail

PREFIX=$(ls -d /usr/local/mapguideopensource-[0-9]* 2>/dev/null | sort -V | tail -1 || true)
if [ -z "$PREFIX" ]; then
    echo "FATAL: no installed MapGuide tree under /usr/local" >&2
    exit 1
fi
CFG="$PREFIX/server/bin/serverconfig.ini"

: "${MG_MACHINE_IP:?set MG_MACHINE_IP to the fixed IP of this container}"
: "${MG_SITE_IP:?set MG_SITE_IP to the fixed IP of the site server}"
: "${MG_IS_SITE_SERVER:=1}"

sed -i \
    -e "s|^MachineIp[[:space:]]*=.*|MachineIp                          = ${MG_MACHINE_IP}|" \
    -e "s|^IpAddress[[:space:]]*=.*|IpAddress                          = ${MG_SITE_IP}|" \
    -e "s|^SiteService[[:space:]]*=.*|SiteService                        = ${MG_IS_SITE_SERVER}|" \
    -e "s|^LogsPath[[:space:]]*=.*|LogsPath                           = /srv/mg/Logs|" \
    -e "s|^TempPath[[:space:]]*=.*|TempPath                           = /srv/mg/Temp|" \
    "$CFG"

# Pre-seed the site server's authoritative server list. A support server that is not in this list
# retries registration every 60 s and is never accepted, so the positive case needs the entry.
# The guard stops a container restart from appending the sections twice; serverconfig.ini lives in
# the container's writable layer, so the second start would otherwise see the first one's edit.
if [ "$MG_IS_SITE_SERVER" = "1" ]; then
    : "${MG_WORKER_IP:?set MG_WORKER_IP to the fixed IP of the support server}"
    : "${MG_WORKER_NAME:=mg-worker}"
    if ! grep -q '^\[SupportServers\]' "$CFG"; then
        printf '\n' >> "$CFG"
        cat >> "$CFG" <<EOF
[SupportServers]
Identifiers = ${MG_WORKER_NAME}

[SupportServer_${MG_WORKER_NAME}]
Name        = ${MG_WORKER_NAME}
Description = credential verification support server
IpAddress   = ${MG_WORKER_IP}
EOF
    fi
fi

# Fail loudly instead of letting MgSecurityManager fall back to a process-local credential: the
# point of this stack is to exercise the shared file, and a silent fallback still serves requests.
CREDENTIAL="$PREFIX/server/bin/systemcredential"
if [ ! -s "$CREDENTIAL" ]; then
    echo "FATAL: no systemcredential in $(dirname "$CREDENTIAL")" >&2
    exit 1
fi

# mgserver.sh exports LD_LIBRARY_PATH/NLSPATH, creates /var/lock/mgserver and runs `mgserver run`
# from the install's server/bin directory - which is where systemcredential and LogsPath resolve.
# MgLogManager only mkdir()s the last path element, so the parent of /srv/mg/Logs has to exist.
mkdir -p /srv/mg/Logs /srv/mg/Temp
cd "$PREFIX/server/bin"
exec ./mgserver.sh
