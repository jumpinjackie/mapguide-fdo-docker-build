#!/bin/bash
#
# Verify the per-install internal server-to-server credential (server/bin/systemcredential) on a
# real MapGuide site: one site server and one support server, from one image, so both start with the
# same file.
#
# Positive: the site registers its services on the support server, and the support server registers
# on the site. Both calls authenticate with the shared credential.
# Negative: overwrite the support server's file with the pair that used to be compiled in and
# restart it. The site must refuse the registration with MgAuthenticationFailedException, which the
# operation log records as Failure.
#
# This needs a built installer (the image build is also what exercises post_install's creation of
# systemcredential). It is not a load-balanced deployment: see
# docs/mapguide-load-balancing-assessment.md, section 9.1.1.

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
. "$ROOT/container_engine.sh"

CONF=Release
NO_BUILD=0
KEEP=0
PROJECT=mapguide-credential-verify
IMAGE=${MG_VERIFY_IMAGE:-localhost/mapguide-verify:local}
STARTUP_TIMEOUT=90          # both servers loading the credential and accepting connections
REGISTRATION_TIMEOUT=180    # one ServiceRegistrationTimerInterval (60 s) plus startup

indent()
{
    sed 's/^/    /'
}

compose()
{
    "$DOCKER_CMD" compose -p "$PROJECT" -f "$HERE/docker-compose.yml" "$@"
}

container_id()
{
    cid=$(compose ps -q "$1" 2>/dev/null | head -n 1)
    if [ -z "$cid" ]; then
        # Not every compose implementation answers `ps -q <service>`; the labels are the fallback.
        cid=$("$DOCKER_CMD" ps -q \
            --filter "label=com.docker.compose.project=${PROJECT}" \
            --filter "label=com.docker.compose.service=$1" 2>/dev/null | head -n 1)
    fi
    printf '%s' "$cid"
}

exec_in()
{
    cid=$(container_id "$1")
    if [ -z "$cid" ]; then
        return 1
    fi
    shift
    "$DOCKER_CMD" exec -i "$cid" "$@"
}

CFG_PATH=/srv/mg/Logs
CTX=

cleanup()
{
    if [ -n "$CTX" ] && [ -d "$CTX" ]; then
        rm -rf "$CTX"
    fi
    if [ "$KEEP" = "1" ]; then
        echo "[verify]: --keep set; leaving $PROJECT running"
        return
    fi
    compose down -v >/dev/null 2>&1 || true
}

fail()
{
    echo "[verify]: FAIL: $*"
    echo "[verify]: recent logs:"
    compose logs --tail=40 2>/dev/null | tail -n 40 | indent
    exit 1
}

while [ $# -gt 0 ]; do    # Until you run out of parameters...
    case "$1" in
        --conf)
            CONF="$2"
            shift
            ;;
        --image)
            IMAGE="$2"
            shift
            ;;
        --no-build)
            NO_BUILD=1
            ;;
        --keep)
            KEEP=1
            ;;
        --help)
            echo "Usage: $0 (options)"
            echo "Options:"
            echo "  --conf [Release|Debug, default: Release]"
            echo "  --image [server image tag, default: $IMAGE]"
            echo "  --no-build [reuse the existing image; the default rebuilds it from the installer]"
            echo "  --keep [leave the stack running, and the support server restored]"
            echo "  --help [Display usage]"
            exit
            ;;
    esac
    shift
done

trap cleanup EXIT

# The image is Ubuntu 22.04, so prefer the ubuntu22 installer when both it and the generic one are
# present. The generic package is self-contained but is not the artifact this image is built for.
INSTALLER=$(ls "$ROOT/artifacts/$CONF"/mapguideopensource-*-ubuntu22-install.run 2>/dev/null | head -n 1)
if [ -z "$INSTALLER" ]; then
    INSTALLER=$(ls "$ROOT/artifacts/$CONF"/mapguideopensource-*-install.run 2>/dev/null | head -n 1)
fi
if [ -z "$INSTALLER" ]; then
    echo "[verify]: FAIL: no installer in artifacts/$CONF"
    echo "         build one first: ./make_installer.sh ubuntu 22 $CONF"
    exit 1
fi

if ! compose version >/dev/null 2>&1; then
    echo "[verify]: FAIL: '$DOCKER_CMD compose' is not available"
    exit 1
fi

# The image is rebuilt from the installer by default. Reusing a stale image would let the old
# hard-coded pair pass, which is the one false positive this check must not produce.
export MG_VERIFY_IMAGE="$IMAGE"
if [ "$NO_BUILD" = "1" ] && [ -n "$("$DOCKER_CMD" images -q "$IMAGE" 2>/dev/null)" ]; then
    echo "[verify]: reusing $IMAGE (--no-build)"
else
    CTX=$(mktemp -d)
    cp "$HERE/Dockerfile.mgserver" "$HERE/mgserver-entrypoint.sh" "$CTX/"
    installer_name=$(basename "$INSTALLER")
    # Hardlink when the installer and the temporary context are on one filesystem; the installer is
    # large enough that a copy is the slow fallback.
    ln "$INSTALLER" "$CTX/$installer_name" 2>/dev/null || cp "$INSTALLER" "$CTX/$installer_name"
    echo "[verify]: building $IMAGE from $installer_name"
    "$DOCKER_CMD" build -f "$CTX/Dockerfile.mgserver" \
        --build-arg "MG_INSTALLER=$installer_name" -t "$IMAGE" "$CTX" | indent
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ]; then
        fail "image build failed"
    fi
    rm -rf "$CTX"
    CTX=
fi

echo "[verify]: starting $PROJECT"
compose up -d --force-recreate | indent
rc=${PIPESTATUS[0]}
if [ "$rc" -ne 0 ]; then
    fail "compose up failed"
fi

echo "[verify]: waiting for both servers to load the shared credential"
deadline=$((SECONDS + STARTUP_TIMEOUT))
site_loaded=0
worker_loaded=0
while [ "$SECONDS" -lt "$deadline" ]; do
    if compose logs mg-site 2>/dev/null | grep -qF 'Loaded the internal system credential from systemcredential'; then
        site_loaded=1
    fi
    if compose logs mg-worker 2>/dev/null | grep -qF 'Loaded the internal system credential from systemcredential'; then
        worker_loaded=1
    fi
    if [ "$site_loaded" = "1" ] && [ "$worker_loaded" = "1" ]; then
        break
    fi
    sleep 2
done
if [ "$site_loaded" != "1" ]; then
    fail "mg-site did not load systemcredential"
fi
if [ "$worker_loaded" != "1" ]; then
    fail "mg-worker did not load systemcredential"
fi
echo "  >> both servers loaded the shared credential"

echo "[verify]: checking the file post_install created"
if ! exec_in mg-site sh -c 'f=$(ls -d /usr/local/mapguideopensource-[0-9]* | sort -V | tail -1)/server/bin/systemcredential; [ "$(stat -c %a "$f")" = "600" ] && [ "$(wc -l < "$f")" -eq 2 ]'; then
    fail "systemcredential is not a two-line 0600 file"
fi
echo "  >> systemcredential is 0600 with two lines"

echo "[verify]: waiting for registration to succeed"
deadline=$((SECONDS + REGISTRATION_TIMEOUT))
registered=0
while [ "$SECONDS" -lt "$deadline" ]; do
    if exec_in mg-worker sh -c "test -f $CFG_PATH/Admin.log && grep -qE 'RegisterServicesOnServers.*Success' $CFG_PATH/Admin.log" 2>/dev/null; then
        registered=1
        break
    fi
    sleep 3
done
if [ "$registered" != "1" ]; then
    fail "no successful RegisterServicesOnServers on the worker"
fi
echo "  >> registration succeeded with the shared credential"

echo "[verify]: presenting the former published pair to the site"
marker=$(exec_in mg-site sh -c "wc -l < $CFG_PATH/Admin.log 2>/dev/null || echo 0" | tr -d ' \r')
case "$marker" in
    ''|*[!0-9]*)
        marker=0
        ;;
esac

# A quoted heredoc keeps the password's backtick and quote literal. Both lines are the pair that
# used to be compiled into MgSecurityManager.
if ! exec_in mg-worker bash -c 'f=$(ls -d /usr/local/mapguideopensource-[0-9]* | sort -V | tail -1)/server/bin/systemcredential; cat > "$f"' <<'EOF'
2ACd2Gh2N2OqU
DD@(.ngQu0^'cH0@`ng
EOF
then
    fail "could not overwrite the worker's systemcredential"
fi

compose restart mg-worker | indent
rc=${PIPESTATUS[0]}
if [ "$rc" -ne 0 ]; then
    fail "could not restart mg-worker"
fi

echo "[verify]: waiting for the site to refuse the mismatched credential"
deadline=$((SECONDS + REGISTRATION_TIMEOUT))
refused=0
while [ "$SECONDS" -lt "$deadline" ]; do
    # Only lines written after the marker count: the positive phase's Success entry is above it.
    if exec_in mg-site sh -c "tail -n +$((marker + 1)) $CFG_PATH/Admin.log 2>/dev/null | grep -qE 'RegisterServicesOnServers.*Failure'" 2>/dev/null; then
        refused=1
        break
    fi
    sleep 3
done
if [ "$refused" != "1" ]; then
    fail "the site did not refuse the former published pair"
fi
echo "  >> the site refused the former published pair"

if [ "$KEEP" = "1" ]; then
    # Put the worker back on the image's credential so the stack is left in the passing state.
    compose up -d --force-recreate mg-worker >/dev/null 2>&1 || true
fi

echo "[verify]: PASS"
echo "  >> the shared systemcredential authenticates server-to-server registration"
echo "  >> a mismatched credential is refused"
exit 0
