#!/bin/sh

#echo "WhereAmI?: $PWD"
#ls $PWD


# Set safe shell defaults
set -euf

FDOVER_MAJOR=4
FDOVER_MINOR=2
FDOVER_MAJOR_MINOR=${FDOVER_MAJOR}.${FDOVER_MINOR}
FDOVER_POINT=0
FDOVER_MAJOR_MINOR_REV=${FDOVER_MAJOR_MINOR}.${FDOVER_POINT}
MGVER_MAJOR=4
MGVER_MINOR=0
MGVER_MAJOR_MINOR=${MGVER_MAJOR}.${MGVER_MINOR}
MGVER_POINT=1
MGVER_MAJOR_MINOR_REV=${MGVER_MAJOR_MINOR}.${MGVER_POINT}

MG_INST=/usr/local/mapguideopensource-${MGVER_MAJOR_MINOR_REV}
FDO_INST=/usr/local/fdo-${FDOVER_MAJOR_MINOR_REV}

MSSQL_ODBC_DOWNLOAD_URL="https://learn.microsoft.com/sql/connect/odbc/download-odbc-driver-for-sql-server"

DRY_RUN=0
HEADLESS=0
NO_SERVICE_INSTALL=0
NO_MGSERVER_START=0
NO_TOMCAT_START=0
NO_HTTPD_START=0
INSTALLER_TITLE="MapGuide Open Source installer"

# The MapGuide Server and the Web Tier are separate components. Both are installed by default;
# --no-server and --no-webtier turn one of them off (a web-tier-only install points at a server on
# another machine, a server-only install is for a host that gets its web tier elsewhere).
WITH_SERVER=1
WITH_WEBTIER=1

DEFAULT_ENABLE_TOMCAT=N

DEFAULT_SERVER_IP="127.0.0.1"

DEFAULT_ADMIN_PORT=2810
DEFAULT_CLIENT_PORT=2811
DEFAULT_SITE_PORT=2812

DEFAULT_HTTPD_PORT=8008
DEFAULT_TOMCAT_PORT=8009
DEFAULT_DEV_HTTP_SERVER_PORT=8000

DEFAULT_HTTPD_USER=daemon
DEFAULT_HTTPD_GROUP=daemon

HAVE_TOMCAT=0
TOMCAT_AJP_SECRET="mapguide4java"
TOMCAT_AJP_LISTEN_HOST="127.0.0.1"

# The optional bundled MgDevHttpServer (a MapAgent-only development web server)
HAVE_DEV_HTTP_SERVER=0

# Optional directory of .mgp resource packages to load into the repository before starting the server
LOAD_PACKAGES_DIR=""
PACKAGE_LOAD_FAILED=0

csmap_choice="full"

server_ip="127.0.0.1"
webtier_server_ip="127.0.0.1"

admin_port=2810
client_port=2811
site_port=2812

httpd_port=8008
tomcat_port=8009
dev_http_server_port=8000

httpd_user=daemon
httpd_group=daemon

fdo_provider_choice=""
extras_choice=""

# Must have root
if ! [ "$(id -u)" = "0" ]; then
    echo "You must run this script with superuser privileges"
    exit 1
fi

while [ $# -gt 0 ]; do    # Until you run out of parameters...
    case "$1" in
        -dry-run|--dry-run)
            DRY_RUN=1
            ;;
        -headless|--headless)
            HEADLESS=1
            ;;
        -no-service-install|--no-service-install)
            NO_SERVICE_INSTALL=1
            ;;
        -no-mgserver-start|--no-mgserver-start)
            NO_MGSERVER_START=1
            ;;
        -no-tomcat-start|--no-tomcat-start)
            NO_TOMCAT_START=1
            ;;
        -no-httpd-start|--no-httpd-start)
            NO_HTTPD_START=1
            ;;
        -with-server|--with-server)
            WITH_SERVER=1
            ;;
        -no-server|--no-server)
            WITH_SERVER=0
            ;;
        -with-webtier|--with-webtier)
            WITH_WEBTIER=1
            ;;
        -no-webtier|--no-webtier)
            WITH_WEBTIER=0
            ;;
        -with-dev-http-server|--with-dev-http-server)
            HAVE_DEV_HTTP_SERVER=1
            ;;
        -dev-http-server-port|--dev-http-server-port)
            dev_http_server_port=$2
            shift
            ;;
        -load-packages|--load-packages)
            LOAD_PACKAGES_DIR=$2
            shift
            ;;
        -with-sdf|--with-sdf)
            fdo_provider_choice="$fdo_provider_choice sdf"
            ;;
        -with-shp|--with-shp)
            fdo_provider_choice="$fdo_provider_choice shp"
            ;;
        -with-sqlite|--with-sqlite)
            fdo_provider_choice="$fdo_provider_choice sqlite"
            ;;
        -with-gdal|--with-gdal)
            fdo_provider_choice="$fdo_provider_choice gdal"
            ;;
        -with-ogr|--with-ogr)
            fdo_provider_choice="$fdo_provider_choice ogr"
            ;;
        -with-rdbms|--with-rdbms)
            fdo_provider_choice="$fdo_provider_choice odbc mysql postgresql sqlserverspatial"
            ;;
        -with-odbc|--with-odbc)
            fdo_provider_choice="$fdo_provider_choice odbc"
            ;;
        -with-mysql|--with-mysql)
            fdo_provider_choice="$fdo_provider_choice mysql"
            ;;
        -with-postgresql|--with-postgresql)
            fdo_provider_choice="$fdo_provider_choice postgresql"
            ;;
        -with-sqlserverspatial|--with-sqlserverspatial)
            fdo_provider_choice="$fdo_provider_choice sqlserverspatial"
            ;;
        -with-kingoracle|--with-kingoracle)
            fdo_provider_choice="$fdo_provider_choice kingoracle"
            ;;
        -with-wfs|--with-wfs)
            fdo_provider_choice="$fdo_provider_choice wfs"
            ;;
        -with-wms|--with-wms)
            fdo_provider_choice="$fdo_provider_choice wms"
            ;;
        -server-ip|--server-ip)
            server_ip="$2"
            webtier_server_ip="$2"
            shift
            ;;
        -admin-port|--admin-port)
            admin_port=$2
            shift
            ;;
        -client-port|--client-port)
            client_port=$2
            shift
            ;;
        -site-port|--site-port)
            site_port=$2
            shift
            ;;
        -httpd-port|--httpd-port)
            httpd_port=$2
            shift
            ;;
        -httpd-user|--httpd-user)
            httpd_user=$2
            shift
            ;;
        -httpd-group|--httpd-group)
            httpd_group=$2
            shift
            ;;
        -tomcat-port|--tomcat-port)
            tomcat_port=$2
            shift
            ;;
        -with-tomcat|--with-tomcat)
            HAVE_TOMCAT=1
            ;;
        -help|--help)
            echo "Usage: installer.run -- (add options here)"
            echo "Options:"
            echo "  --dry-run [Bail before actual installation, to see what configuration will be applied]"
            echo "  --headless [Install headlessly (skip UI)]"
            echo "  --with-sdf [Include SDF Provider]"
            echo "  --with-shp [Include SHP Provider]"
            echo "  --with-sqlite [Include SQLite Provider]"
            echo "  --with-gdal [Include GDAL Provider]"
            echo "  --with-ogr [Include OGR Provider]"
            echo "  --with-rdbms [Include all RDBMS Providers]"
            echo "  --with-odbc [Include RDBMS Provider for ODBC]"
            echo "  --with-mysql [Include RDBMS Provider for MySQL]"
            echo "  --with-postgresql [Include RDBMS Provider for PostgreSQL/PostGIS]"
            echo "  --with-sqlserverspatial [Include RDBMS Provider for SQL Server Spatial]"
            echo "  --with-kingoracle [Include King Oracle Provider]"
            echo "  --with-wfs [Include WFS Provider]"
            echo "  --with-wms [Include WMS Provider]"
            echo "  --with-tomcat [Enable Tomcat]"
            echo "  --with-server / --no-server [Install the MapGuide Server, default: yes]"
            echo "  --with-webtier / --no-webtier [Install the MapGuide Web Tier, default: yes]"
            echo "  --with-dev-http-server [Also start the bundled MgDevHttpServer (MapAgent only)]"
            echo "  --no-service-install [Skip service installation]"
            echo "  --no-mgserver-start [Do not start mgserver after installation]"
            echo "  --no-tomcat-start [Do not start tomcat after installation]"
            echo "  --no-httpd-start [Do not start httpd after installation]"
            echo "  --load-packages [Directory of .mgp packages to load before starting mgserver]"
            echo "  --server-ip [Server IP, default: $DEFAULT_SERVER_IP]"
            echo "  --admin-port [Admin Server Port, default: $DEFAULT_ADMIN_PORT]"
            echo "  --client-port [Client Server Port, default: $DEFAULT_CLIENT_PORT]"
            echo "  --site-port [Site Server Port, default: $DEFAULT_SITE_PORT]"
            echo "  --httpd-port [HTTPD port, default: $DEFAULT_HTTPD_PORT]"
            echo "  --tomcat-port [Tomcat Port, default: $DEFAULT_TOMCAT_PORT]"
            echo "  --dev-http-server-port [MgDevHttpServer Port, default: $DEFAULT_DEV_HTTP_SERVER_PORT]"
            echo "  --httpd-user [Run HTTPD under this user, default: $DEFAULT_HTTPD_USER]"
            echo "  --httpd-group [Run HTTPD under this group, default: $DEFAULT_HTTPD_GROUP]"
            exit
            ;;
    esac
    shift   # Check next set of parameters.
done

validate_configuration()
{
    # Called once the command line and the UI have both had their say, because either can produce
    # a combination that would silently install nothing (or configure a component that is absent).
    if [ "$WITH_SERVER" = "0" ] && [ "$WITH_WEBTIER" = "0" ]; then
        echo "[install]: ERROR: at least one of the MapGuide Server or the Web Tier must be installed"
        echo "[install]:        remove --no-server or --no-webtier"
        exit 1
    fi
    if [ "$WITH_SERVER" = "0" ] && [ -n "$LOAD_PACKAGES_DIR" ]; then
        echo "[install]: ERROR: --load-packages needs the MapGuide Server component"
        echo "[install]:        packages are loaded into the server's repository"
        exit 1
    fi
    if [ -n "$LOAD_PACKAGES_DIR" ] && [ ! -d "$LOAD_PACKAGES_DIR" ]; then
        echo "[install]: ERROR: the package directory '$LOAD_PACKAGES_DIR' does not exist"
        exit 1
    fi
    if [ "$WITH_WEBTIER" = "0" ] && [ "$HAVE_TOMCAT" = "1" ]; then
        echo "[install]: ERROR: --with-tomcat needs the Web Tier component"
        exit 1
    fi
    if [ "$WITH_WEBTIER" = "0" ] && [ "$HAVE_DEV_HTTP_SERVER" = "1" ]; then
        echo "[install]: ERROR: --with-dev-http-server needs the Web Tier component"
        echo "[install]:        MgDevHttpServer is part of the bundled web extensions"
        exit 1
    fi
}

dialog_check()
{
    if [ "$HEADLESS" != "1" ];
    then
        DIALOG=${DIALOG=dialog}
        if [ -x "$(command -v $DIALOG)" ]; then
            echo "[install]: dialog was found. Proceeding with interactive installer"
        else
            echo "[install]: The executable dialog was not found. Attempting to automatically install it"
            packagesNeeded="dialog"
            echo "[install]: Installing pre-requisite packages: ${packagesNeeded}"
            if [ -x "$(command -v apt-get)" ]; #ubuntu/debian
            then
                apt-get install -y "${packagesNeeded}"
            elif [ -x "$(command -v dnf)" ]; #centos/fedora/rhel
            then
                dnf install -y "${packagesNeeded}"
            elif [ -x "$(command -v zypper)" ]; #suse
            then
                zypper install -n "${packagesNeeded}"
            else
                echo "We could not determine your distro to know how to acquire package: ${packagesNeeded}"
                echo "Please install the dialog package using your distro's package manager"
                echo "Otherwise, you will have to run this installer with --headless and provide all the configuration"
                echo "arguments up-front. Run with --help for all the possible configuration arguments"
                exit 1
            fi
        fi
    fi
}

try_install_libaio()
{
    packagesNeeded="libaio"
    echo "[install]: Attempting to install packages: ${packagesNeeded}"
    if [ -x "$(command -v apt-get)" ]; #ubuntu/debian
    then
        apt-get install -y "${packagesNeeded}"
    elif [ -x "$(command -v dnf)" ]; #centos/fedora/rhel
    then
        dnf install -y "${packagesNeeded}"
    elif [ -x "$(command -v zypper)" ]; #suse
    then
        zypper install -n "${packagesNeeded}"
    else
        echo "==== WARNING ===="
        echo "We could not determine your distro to know how to acquire package: ${packagesNeeded}"
        echo "Please install the libaio package using your distro's package manager"
    fi
}

main()
{
    dialog_check
    if [ "$HEADLESS" != "1" ]
    then
        dialog_welcome
        dialog_components
        dialog_fdo_provider
        if [ "$WITH_SERVER" = "1" ]; then
            dialog_server
        fi
        if [ "$WITH_WEBTIER" = "1" ]; then
            dialog_webtier
        fi
        dialog_extras
        if [ "$WITH_SERVER" = "1" ]; then
            dialog_packages
        fi
    fi
    validate_configuration
    dump_configuration
    install_prerequisites
    install_fdo
    install_mapguide_packages
    post_install
    if [ "$PACKAGE_LOAD_FAILED" = "1" ]; then
        echo "[install]: ERROR: one or more resource packages could not be loaded"
        exit 1
    fi
}

set_server_vars()
{
    vars=$(cat $1)
    set $vars
    server_ip=${1:-$DEFAULT_SERVER_IP}
    admin_port=${2:-$DEFAULT_ADMIN_PORT}
    client_port=${3:-$DEFAULT_CLIENT_PORT}
    site_port=${4:-$DEFAULT_SITE_PORT}
}

set_webtier_vars()
{
    vars=$(cat $1)
    set $vars
    webtier_server_ip=${1:-$DEFAULT_SERVER_IP}
    httpd_port=${2:-$DEFAULT_HTTPD_PORT}
    enable_tomcat=${3:-$DEFAULT_ENABLE_TOMCAT}
    tomcat_port=${4:-$DEFAULT_TOMCAT_PORT}
    httpd_user=${5:-$DEFAULT_HTTPD_USER}
    httpd_group=${6:-$DEFAULT_HTTPD_GROUP}
    enable_dev_http_server=${7:-N}
    dev_http_server_port=${8:-$DEFAULT_DEV_HTTP_SERVER_PORT}
    case $enable_tomcat in
        y*|Y*)
            HAVE_TOMCAT=1
            ;;
        *)
            HAVE_TOMCAT=0
            ;;
    esac
    case $enable_dev_http_server in
        y*|Y*)
            HAVE_DEV_HTTP_SERVER=1
            ;;
        *)
            HAVE_DEV_HTTP_SERVER=0
            ;;
    esac
}

dump_configuration()
{
    echo "********* Configuration Summary ************"
    echo " Default Ports (Server)"
    echo "  Admin: ${DEFAULT_ADMIN_PORT}"
    echo "  Client: ${DEFAULT_CLIENT_PORT}"
    echo "  Site: ${DEFAULT_SITE_PORT}"
    echo " Default Ports (WebTier)"
    echo "  Apache: ${DEFAULT_HTTPD_PORT}"
    echo "  Tomcat: ${DEFAULT_TOMCAT_PORT}"
    echo " Configured Ports (Server)"
    echo "  Admin: ${admin_port}"
    echo "  Client: ${client_port}"
    echo "  Site: ${site_port}"
    echo " Configured Ports (WebTier)"
    echo "  Apache: ${httpd_port}"
    echo "  Tomcat: ${tomcat_port}"
    echo " Other choices"
    echo "  FDO: ${fdo_provider_choice}"
    echo "  CS-Map: ${csmap_choice}"
    echo "  Extras: ${extras_choice}"
    echo "  Server IP: ${server_ip}"
    echo " Enable Tomcat: ${HAVE_TOMCAT}"
    echo " Run httpd under user: ${httpd_user}"
    echo " Run httpd under group: ${httpd_group}"
    echo " Install Server: ${WITH_SERVER}"
    echo " Install Web Tier: ${WITH_WEBTIER}"
    echo " Enable MgDevHttpServer: ${HAVE_DEV_HTTP_SERVER}"
    echo " MgDevHttpServer Port: ${dev_http_server_port}"
    echo " Load packages from: ${LOAD_PACKAGES_DIR:-none}"
    echo " No service install: ${NO_SERVICE_INSTALL}"
    echo " No mgserver start: ${NO_MGSERVER_START}"
    echo " No httpd start: ${NO_HTTPD_START}"
    echo " No tomcat start: ${NO_TOMCAT_START}"
    echo "********************************************"
    if [ "$DRY_RUN" = "1" ]; then
        exit 0
    fi
}

# $1 = dialog exit status, $2 = the file its stderr was captured to (or empty).
# dialog returns 0 on OK, 1 on Cancel, 255 on Escape and another non-zero value on an error.
# Under `set -e`, a bare `dialog ...` that fails terminates the script before its status can be
# checked, and because stderr is redirected to the temp file the error message disappears with it
# (the installer just exits silently). Capture the status in a `||` list and report here instead.
check_dialog_status()
{
    _cds_status=$1
    _cds_tempfile=$2
    if [ "$_cds_status" = "0" ]; then
        return 0
    fi
    if [ "$_cds_status" = "1" ] || [ "$_cds_status" = "255" ]; then
        echo "Cancelled"
        exit "$_cds_status"
    fi
    echo "[install]: ERROR: dialog failed (exit $_cds_status)"
    if [ -n "$_cds_tempfile" ] && [ -f "$_cds_tempfile" ]; then
        cat "$_cds_tempfile"
    fi
    exit 1
}

dialog_components()
{
    tempfile=$(mktemp 2>/dev/null) || tempfile=/tmp/test$$
    server_state=OFF
    webtier_state=OFF
    if [ "$WITH_SERVER" = "1" ]; then server_state=ON; fi
    if [ "$WITH_WEBTIER" = "1" ]; then webtier_state=ON; fi
    status=0
    $DIALOG --backtitle "$INSTALLER_TITLE" \
            --title "Components" --clear \
            --checklist "Check the components you want to install" 15 61 2 \
            server  "MapGuide Server"   $server_state \
            webtier "MapGuide Web Tier" $webtier_state 2> $tempfile || status=$?
    check_dialog_status "$status" "$tempfile"
    components_choice=$(cat $tempfile | sed s/\"//g)
    WITH_SERVER=0
    WITH_WEBTIER=0
    for component in $components_choice
    do
        case $component in
            server)
                WITH_SERVER=1
                ;;
            webtier)
                WITH_WEBTIER=1
                ;;
        esac
    done
    rm $tempfile
}

dialog_welcome()
{
    status=0
    $DIALOG --backtitle "$INSTALLER_TITLE" \
            --title "Welcome" --clear \
            --yesno "Welcome to the MapGuide Open Source installer. Would you like to proceed?" 10 30 || status=$?
    check_dialog_status "$status" ""
}

dialog_fdo_provider()
{
    tempfile=$(mktemp 2>/dev/null) || tempfile=/tmp/test$$
    trap 'rm -f $tempfile' 0 1 2 5 15

    #arcsde    	"OSGeo FDO Provider for ArcSDE" off \
    # Disable RDBMS provider selection by default
    status=0
    $DIALOG --backtitle "$INSTALLER_TITLE" \
            --title "FDO Providers" --clear \
            --checklist "Check the FDO Providers you want to install" 20 61 5 \
            sdf  		"OSGeo FDO Provider for SDF" ON \
            shp    		"OSGeo FDO Provider for SHP" ON \
            sqlite 		"OSGeo FDO Provider for SQLite" ON \
            gdal    		"OSGeo FDO Provider for GDAL" ON \
            ogr    		"OSGeo FDO Provider for OGR" ON \
            kingoracle  "OSGeo FDO Provider for Oracle" off \
            odbc	    "OSGeo FDO Provider for ODBC" off \
            mysql	    "OSGeo FDO Provider for MySQL" off \
            postgresql  "OSGeo FDO Provider for PostgreSQL/PostGIS" off \
            sqlserverspatial "OSGeo FDO Provider for SQL Server Spatial" off \
            wfs    		"OSGeo FDO Provider for WFS" ON \
            wms   		"OSGeo FDO Provider for WMS" ON  2> $tempfile || status=$?
    check_dialog_status "$status" "$tempfile"
    fdo_provider_choice=$(cat $tempfile | sed s/\"//g)
    rm $tempfile
}

dialog_server()
{
    tempfile=$(mktemp 2>/dev/null) || tempfile=/tmp/form.$$
    status=0
    dialog --backtitle "$INSTALLER_TITLE" --title "Server Configuration" \
            --form "\nSet the port numbers that the MapGuide Server will listen on" 25 60 16 \
            "Server IP:"   1 1 "${DEFAULT_SERVER_IP}"   1 25 25 30 \
            "Admin Port:"  2 1 "${DEFAULT_ADMIN_PORT}"  2 25 25 30 \
            "Client Port:" 3 1 "${DEFAULT_CLIENT_PORT}" 3 25 25 30 \
            "Site Port:"   4 1 "${DEFAULT_SITE_PORT}"   4 25 25 30 2> $tempfile || status=$?
    check_dialog_status "$status" "$tempfile"
    set_server_vars $tempfile
    rm $tempfile
}

dialog_tomcat()
{
    tempfile=$(mktemp 2>/dev/null) || tempfile=/tmp/form.$$
    status=0
    dialog --title "Enable Tomcat" \
           --yesno "Do you want to enable Tomcat to run Java MapGuide applications?" 10 40 2> $tempfile || status=$?
    if [ "$status" = "0" ]; then
        HAVE_TOMCAT=1
        #echo "Enable tomcat"
    elif [ "$status" = "1" ]; then
        HAVE_TOMCAT=0
        #echo "Disable tomcat"
    else
        check_dialog_status "$status" "$tempfile"
    fi
    rm $tempfile
}

dialog_webtier()
{
    while true; do
        tempfile=$(mktemp 2>/dev/null) || tempfile=/tmp/form.$$
        status=0
        dialog --backtitle "$INSTALLER_TITLE" --title "Web Tier Configuration" \
                --form "\nSet the port numbers that Apache/Tomcat will listen on.\n\nTomcat is only needed for Java MapGuide applications; MgDevHttpServer is an optional MapAgent-only development server." 23 72 12 \
                "Connect to Server IP:"   1 1 "${DEFAULT_SERVER_IP}"     1 25 25 30 \
                "Apache Port:"           2 1 "${DEFAULT_HTTPD_PORT}"    2 25 25 30 \
                "Enable Tomcat (Y/N)?:"  3 1 "${DEFAULT_ENABLE_TOMCAT}" 3 25 1 30 \
                "Tomcat Port:"           4 1 "${DEFAULT_TOMCAT_PORT}"   4 25 25 30 \
                "Run httpd as user:"     5 1 "${httpd_user}"            5 25 25 30 \
                "Run httpd as group:"    6 1 "${httpd_group}"           6 25 25 30 \
                "MgDevHttpServer (Y/N)?:"  7 1 "N"                    7 25 1 30 \
                "MgDevHttpServer Port:"  8 1 "${DEFAULT_DEV_HTTP_SERVER_PORT}" 8 25 25 30 2> $tempfile || status=$?
        check_dialog_status "$status" "$tempfile"
        set_webtier_vars $tempfile
        rm $tempfile
        if httpd_identity_ok; then
            return 0
        fi
        candidates=$(list_httpd_candidates)
        status=0
        dialog --backtitle "$INSTALLER_TITLE" --title "Web Tier Configuration" --msgbox \
                "The user '${httpd_user}' or group '${httpd_group}' does not exist on this system.\n\nAccounts present: ${candidates:-none detected}\n\nEnter an existing user and group." 12 62 || status=$?
        check_dialog_status "$status" ""
    done
}

dialog_packages()
{
    tempfile=$(mktemp 2>/dev/null) || tempfile=/tmp/form.$$
    status=0
    dialog --backtitle "$INSTALLER_TITLE" --title "Resource Packages" \
            --form "\nOptionally load every .mgp resource package in a directory before the server is started.\n\nLeave blank to load none." 15 72 3 \
            "Packages directory:" 1 1 "${LOAD_PACKAGES_DIR}" 1 22 44 255 2> $tempfile || status=$?
    check_dialog_status "$status" "$tempfile"
    LOAD_PACKAGES_DIR=$(cat $tempfile)
    rm $tempfile
}

dialog_extras()
{
    tempfile=$(mktemp 2>/dev/null) || tempfile=/tmp/form.$$
    # The tomcat auto-start opt-out is only offered when Tomcat was enabled; there is nothing to
    # start otherwise.
    set -- noserviceinstall "do not install services" OFF \
           nomgserverstart "do not start mgserver" OFF \
           nohttpdstart "do not start httpd" OFF
    if [ "$HAVE_TOMCAT" = "1" ]; then
        set -- "$@" notomcatstart "do not start tomcat" OFF
    fi
    status=0
    $DIALOG --backtitle "$INSTALLER_TITLE" \
            --title "Extra Features" --clear \
            --checklist "Check the extra features you want to enable/install" 20 61 5 \
            "$@" 2> $tempfile || status=$?
    check_dialog_status "$status" "$tempfile"
    extras_choice=$(cat $tempfile | sed s/\"//g)
    for extra in $extras_choice
    do
        case $extra in
            noserviceinstall)
                NO_SERVICE_INSTALL=1
                ;;
            nomgserverstart)
                NO_MGSERVER_START=1
                ;;
            nohttpdstart)
                NO_HTTPD_START=1
                ;;
            notomcatstart)
                NO_TOMCAT_START=1
                ;;
        esac
    done
    # re-read to trim these extraneous options
    extras_choice=$(cat $tempfile | sed s/noserviceinstall//g | sed s/nomgserverstart//g | sed s/nohttpdstart//g | sed s/notomcatstart//g | sed s/\"//g)
    rm $tempfile
}

httpd_identity_ok()
{
    id -u "${httpd_user}" >/dev/null 2>&1 && id -g "${httpd_group}" >/dev/null 2>&1
}

list_httpd_candidates()
{
    # Only used to make the "bad user name" failure actionable
    candidates=
    for candidate in daemon www-data apache httpd wwwrun lighttpd; do
        if id -u "${candidate}" >/dev/null 2>&1; then
            candidates="${candidates} ${candidate}"
        fi
    done
    echo "${candidates# }"
}

require_httpd_identity()
{
    # The bundled httpd.conf runs as ${httpd_user}:${httpd_group}. Do not create the account: an
    # installer that silently invents a system user is worse than one that asks. Interactive
    # installs nominate a replacement in dialog_webtier; a headless install has to pass
    # --httpd-user/--httpd-group for a pair that already exists.
    if httpd_identity_ok; then
        return 0
    fi
    candidates=$(list_httpd_candidates)
    echo "[install]: ERROR: the httpd user '${httpd_user}' or group '${httpd_group}' does not exist."
    if [ -n "${candidates}" ]; then
        echo "[install]:        Accounts present on this system: ${candidates}"
    fi
    echo "[install]:        Re-run with --httpd-user <user> --httpd-group <group>."
    exit 1
}

check_utf8_locale()
{
    # Xerces-C (mgserver) and Apache's APR transcoder fail to initialise when the process locale
    # has no UTF-8 charset ("Could not load a transcoding service"). The launchers pick a UTF-8
    # locale when the environment has none, but one has to exist on the system for that to work.
    if command -v locale >/dev/null 2>&1; then
        if [ "$(locale charmap 2>/dev/null)" = "UTF-8" ]; then
            return
        fi
        for candidate in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
            if locale -a 2>/dev/null | grep -qx "${candidate}"; then
                return
            fi
        done
    fi
    echo "[install]: WARNING: no UTF-8 locale is installed. MapGuide Server and Apache can fail to"
    echo "[install]:          start with 'Could not load a transcoding service' until one is."
}

check_libcrypt()
{
    # The Apache web tier links libcrypt.so.1 (libxcrypt, XCRYPT_2.0 versioned symbols). It is
    # present on Debian/Ubuntu but is a separate package on several distributions.
    if command -v ldconfig >/dev/null 2>&1 && ! ldconfig -p 2>/dev/null | grep -q 'libcrypt\.so\.1'; then
        echo "[install]: WARNING: libcrypt.so.1 was not found. The Apache/MapGuide web tier will not start."
        echo "[install]:          Install libxcrypt-compat (Fedora/RHEL/Arch) or libcrypt1 (Debian/openSUSE)."
    fi
}

install_prerequisites()
{
    # The binaries bundle every library they need other than the system C/C++ runtime (glibc,
    # libstdc++, libgcc_s); see the "Generic build runtime requirements" section in the README
    # for the few system packages the web tier and the optional tools rely on.
    check_utf8_locale
    if [ "$WITH_WEBTIER" = "1" ]; then
        require_httpd_identity
        check_libcrypt
    fi

    if [ ${HAVE_TOMCAT} = "1" ]; then
        # However, we should still check if java is present if tomcat is enabled
        JAVA_CMD=java
        HAVE_JAVA=0
        if [ -x "$(command -v $JAVA_CMD)" ]; then
            HAVE_JAVA=1
        else
            echo "java not found globally. Falling back to JAVA_HOME env var"
            JAVA_CMD=$JAVA_HOME/bin/java
            if [ -x "$(command -v $JAVA_CMD)" ]; then
                HAVE_JAVA=1
            else
                echo "==== WARNING ===="
                echo "We could not find java on this system. The bundled tomcat will not run without java installed"
                echo "Please install java through your distro's package manager"
            fi
        fi
        if [ "${HAVE_JAVA}" = "1" ]; then
            JAVA_VER=$($JAVA_CMD -version 2>&1 >/dev/null | grep -E "\S+\s+version" | awk '{print $3}' | tr -d '"')
            echo "[install]: Found java version ${JAVA_VER}"
        fi
    fi
}

install_fdo()
{
    # set initial registration state
    arcsde_registered=0
    gdal_registered=0
    kingoracle_registered=0
    mysql_registered=0
    odbc_registered=0
    ogr_registered=0
    postgresql_registered=0
    sdf_registered=0
    shp_registered=0
    sqlite_registered=0
    sqlserverspatial_registered=0
    wfs_registered=0
    wms_registered=0

    # Include core and rdbms packages regardless of choice.
    # fdo_provider_choice="core rdbms $fdo_provider_choice"
    # Download and install Ubuntu packages for FDO
    # for file in $fdo_provider_choice
    # do
    #     download_file="${TEMPDIR}/fdo-${file}_${FDOVER}.deb"
    #     wget -N -O "${download_file}" "${URL}/fdo-${file}_${FDOVER}.deb"
    #     dpkg -E -G --install "${download_file}"
    # done

    # Copy FDO directory from installer staging area. The destination can already exist -- a
    # reinstall over one, or a directory the harness created as a mount point -- so create it and
    # copy the contents: `cp -R <dir> <existing dir>` would put the tree one level too deep.
    mkdir -p ${FDO_INST}
    cp -R fdo-${FDOVER_MAJOR_MINOR_REV}/. ${FDO_INST}/

    # Nuke the old providers.xml, we're rebuiding it
    providersxml=${FDO_INST}/lib64/providers.xml
    echo "<?xml version=\"1.0\" encoding=\"utf-8\" standalone=\"no\" ?>" > ${providersxml}
    echo "<FeatureProviderRegistry>" >> ${providersxml}
    for file in $fdo_provider_choice
    do
        case $file in
          arcsde)
            if [ $arcsde_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering ArcSDE Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.ArcSDE.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for ArcSDE</DisplayName>" >> ${providersxml}
            echo "    <Description>Read/write access to an ESRI ArcSDE-based data store, using Oracle and SQL Server</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libArcSDEProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            arcsde_registered=1
            ;;
          gdal)
            if [ $gdal_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering GDAL Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.Gdal.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for GDAL</DisplayName>" >> ${providersxml}
            echo "    <Description>FDO Provider for GDAL</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libGRFPProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            gdal_registered=1
            ;;
          kingoracle)
            if [ $kingoracle_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering King Oracle Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>King.Oracle.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for Oracle</DisplayName>" >> ${providersxml}
            echo "    <Description>Read/write access to spatial and attribute data in Oracle Spatial</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libKingOracleProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            kingoracle_registered=1
            # libaio is a dependency of OCI and not the provider itself
            try_install_libaio
            ;;
          odbc)
            if [ $odbc_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering ODBC Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.ODBC.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for ODBC</DisplayName>" >> ${providersxml}
            echo "    <Description>FDO Provider for ODBC</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libODBCProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            odbc_registered=1
            ;;
          mysql)
            if [ $mysql_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering MySQL Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.MySQL.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for MySQL</DisplayName>" >> ${providersxml}
            echo "    <Description>FDO Provider for MySQL</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libMySQLProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            mysql_registered=1
            ;;
          postgresql)
            if [ $postgresql_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering PostgreSQL Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.PostgreSQL.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for PostgreSQL/PostGIS</DisplayName>" >> ${providersxml}
            echo "    <Description>Read/write access to PostgreSQL/PostGIS-based data store. Supports spatial data types and spatial query operations</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libPostgreSQLProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            postgresql_registered=1
            ;;
          sqlserverspatial)
            if [ $sqlserverspatial_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering SQL Server Spatial Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.SQLServerSpatial.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for SQL Server Spatial</DisplayName>" >> ${providersxml}
            echo "    <Description>Read/Write access to feature data in a MS SQL Server spatially enabled data store. Supports geospatial and non-geospatial data and schema.</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libSQLServerSpatialProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            sqlserverspatial_registered=1
            echo ""
            echo "NOTE: The SQL Server Spatial Provider needs the Microsoft ODBC Driver for SQL Server,"
            echo "      which this installer does not bundle. Install it before connecting to a SQL"
            echo "      Server data store. Download it from:"
            echo "        ${MSSQL_ODBC_DOWNLOAD_URL}"
            echo "      The provider uses the newest driver it finds (18 over 17); set the"
            echo "      FDO_SQLSERVER_ODBC_DRIVER environment variable to use a different driver."
            echo ""
            ;;
          ogr)
            if [ $ogr_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering OGR Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.OGR.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for OGR</DisplayName>" >> ${providersxml}
            echo "    <Description>FDO Access to OGR Data Sources</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libOGRProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            ogr_registered=1
            ;;
          sdf)
            if [ $sdf_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering SDF Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.SDF.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for SDF</DisplayName>" >> ${providersxml}
            echo "    <Description>Read/write access to Autodesk's spatial database format, a file-based geodatabase that supports multiple features/attributes, spatial indexing and file-locking</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libSDFProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            sdf_registered=1
            ;;
          shp)
            if [ $shp_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering SHP Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.SHP.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for SHP</DisplayName>" >> ${providersxml}
            echo "    <Description>Read/write access to spatial and attribute data in an ESRI SHP file</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libSHPProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            shp_registered=1
            ;;
          sqlite)
            if [ $sqlite_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering SQLite Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.SQLite.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for SQLite</DisplayName>" >> ${providersxml}
            echo "    <Description>Read/write access to feature data in a SQLite file</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libSQLiteProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            sqlite_registered=1
            ;;
          wfs)
            if [ $wfs_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering WFS Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.WFS.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for WFS</DisplayName>" >> ${providersxml}
            echo "    <Description>Read access to OGC WFS-based data store</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libWFSProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            wfs_registered=1
            ;;
          wms)
            if [ $wms_registered -eq 1 ];
            then
                continue
            fi
            echo "Registering WMS Provider"
            echo "  <FeatureProvider>" >> ${providersxml}
            echo "    <Name>OSGeo.WMS.${FDOVER_MAJOR_MINOR}</Name>" >> ${providersxml}
            echo "    <DisplayName>OSGeo FDO Provider for WMS</DisplayName>" >> ${providersxml}
            echo "    <Description>Read access to OGC WMS-based data store</Description>" >> ${providersxml}
            echo "    <IsManaged>False</IsManaged>" >> ${providersxml}
            echo "    <Version>${FDOVER_MAJOR_MINOR_REV}.0</Version>" >> ${providersxml}
            echo "    <FeatureDataObjectsVersion>${FDOVER_MAJOR_MINOR_REV}.0</FeatureDataObjectsVersion>" >> ${providersxml}
            echo "    <LibraryPath>libWMSProvider.so</LibraryPath>" >> ${providersxml}
            echo "  </FeatureProvider>" >> ${providersxml}
            wms_registered=1
            ;;
        esac
    done
    echo "</FeatureProviderRegistry>" >> ${providersxml}
}

install_mapguide_packages()
{
    # Download Ubuntu packages for MapGuide
    # mapguide_packages="platformbase coordsys common server webextensions httpd"
    # if [ "$csmap_choice" = "lite" ]; then
    #     mapguide_packages="platformbase coordsys-lite common server webextensions httpd"
    # fi
    # for file in $mapguide_packages
    # do
    #     download_file="${TEMPDIR}/mapguideopensource-${file}_${MGVER}.deb"
    #     wget -N -O "${download_file}" "${URL}/mapguideopensource-${file}_${MGVER}.deb"
    #     dpkg -E -G --install "${download_file}"
    # done

    if [ ! -d "mapguideopensource-${MGVER_MAJOR_MINOR_REV}" ]; then
        echo "[install]: FATAL - the installer has no mapguideopensource-${MGVER_MAJOR_MINOR_REV} tree"
        exit 1
    fi
    # The destination can already exist -- a reinstall over one, or a directory the harness created
    # as a mount point -- so create it and copy the contents: `cp -R <dir> <existing dir>` would put
    # the tree one level too deep and leave ${MG_INST} with nothing in it.
    mkdir -p ${MG_INST}
    # lib64 and share hold the libraries and the CS-Map dictionaries, which either component needs.
    copy_install_dir lib64
    copy_install_dir share
    if [ "$WITH_SERVER" = "1" ]; then
        copy_install_dir server
    fi
    if [ "$WITH_WEBTIER" = "1" ]; then
        copy_install_dir webserverextensions
    fi
}

# $1 = a top-level directory of the packaged install tree
copy_install_dir()
{
    src="mapguideopensource-${MGVER_MAJOR_MINOR_REV}/$1"
    if [ ! -d "$src" ]; then
        echo "[install]: FATAL - the installer's MapGuide tree has no $1 directory"
        exit 1
    fi
    mkdir -p "${MG_INST}/$1"
    cp -R "$src/." "${MG_INST}/$1/"
}

# The server reads fonts only from the directories named by LinuxFontDirectories, whose shipped
# default is the msttcore location that only a core-fonts package provides. On a machine with just
# the distribution's fonts that setting resolves to nothing, the font list is empty, and every text
# primitive and label is silently dropped. Name the directories this machine actually has.
set_font_directories()
{
    serverconfig=${MG_INST}/server/bin/serverconfig.ini
    if [ ! -f "$serverconfig" ]; then
        return 0
    fi

    if ! grep -q '^[[:space:]]*LinuxFontDirectories' "$serverconfig"; then
        echo "[config]: serverconfig.ini has no LinuxFontDirectories setting, not setting one"
        return 0
    fi
    current=$(sed -n 's/^[[:space:]]*LinuxFontDirectories[[:space:]]*=[[:space:]]*//p' "$serverconfig" | head -n 1)

    # A setting that already resolves is left alone: the administrator may have chosen it.
    resolved=0
    saved_ifs=$IFS
    IFS=:
    for dir in $current; do
        if [ -n "$dir" ] && [ -d "$dir" ]; then
            resolved=1
        fi
    done
    IFS=$saved_ifs
    if [ "$resolved" = "1" ]; then
        echo "[config]: LinuxFontDirectories already resolves, leaving it as '$current'"
        return 0
    fi

    all=$(find /usr/share/fonts /usr/local/share/fonts -type f \
        \( -name '*.ttf' -o -name '*.otf' -o -name '*.ttc' \) 2>/dev/null \
        | sed 's#/[^/]*$##' | sort -u)
    if [ -z "$all" ]; then
        echo "[config]: WARNING - no TrueType fonts found under /usr/share/fonts."
        echo "[config]: MapGuide will run, but text will not render. Install a font package"
        echo "[config]: (for example fonts-dejavu-core) and set LinuxFontDirectories in"
        echo "[config]: ${serverconfig} to the directory it installs into."
        return 0
    fi

    # A font name that matches nothing falls back to the first font in the list, so list the
    # mainstream Latin families first instead of whatever the distribution sorts first.
    preferred=$(printf '%s\n' "$all" | grep -iE 'msttcore|liberation|dejavu' || true)
    rest=$(printf '%s\n' "$all" | grep -ivE 'msttcore|liberation|dejavu' || true)
    found=$(printf '%s\n%s\n' "$preferred" "$rest" | grep -v '^$' | paste -sd: -)

    # escape the sed replacement: a font directory may contain & or a backslash
    escaped=$(printf '%s' "$found" | sed 's/[\\&]/\\&/g')
    echo "[config]: Setting LinuxFontDirectories to '$found'"
    sed -i "s#^\([[:space:]]*LinuxFontDirectories[[:space:]]*=[[:space:]]*\).*#\1${escaped}#" "$serverconfig"
}

# The installer may run on a systemd distro (Ubuntu, Fedora, RHEL, Arch, openSUSE) or on a host or
# container without systemd (the generic installer is distro-agnostic). Prefer native systemd units
# so the daemons are supervised and start at boot; fall back to the SysV scripts otherwise. The
# Ubuntu installer uses the same detection because its smoke test runs the .run in a container,
# where systemd is not PID 1.
have_systemd()
{
    [ -d /run/systemd/system ] && command -v systemctl > /dev/null 2>&1
}

# Service registration/creation is skipped by --no-service-install in both the systemd and SysV
# paths. The flag is independent of --headless, as its help text says.
services_install_enabled()
{
    [ "$NO_SERVICE_INSTALL" != "1" ]
}

# $1 = service name, $2 = start priority, $3 = kill priority
register_sysv_service()
{
    if command -v update-rc.d > /dev/null 2>&1; then
        update-rc.d "$1" defaults "$2" "$3" || echo "[config]: WARNING - update-rc.d could not register $1"
    elif command -v chkconfig > /dev/null 2>&1; then
        chkconfig --add "$1" || echo "[config]: WARNING - chkconfig could not register $1"
        chkconfig "$1" on 2> /dev/null || true
    else
        echo "[config]: WARNING - neither update-rc.d nor chkconfig is available; $1 will not start at boot"
    fi
}

# $1 = service name
start_service()
{
    if have_systemd; then
        if [ -f "/etc/systemd/system/$1.service" ]; then
            systemctl start "$1.service"
        else
            echo "[install]: WARNING - $1.service not found"
        fi
    elif [ -e "/etc/init.d/$1" ]; then
        "/etc/init.d/$1" start
    else
        echo "[install]: WARNING - $1 service entry not found"
    fi
}

# $1 = service name. A component that a previous install enabled, but this one was told not to
# install, must not keep starting at boot.
remove_systemd_service()
{
    if [ -f "/etc/systemd/system/$1.service" ]; then
        systemctl disable "$1.service" > /dev/null 2>&1 || true
        rm -f "/etc/systemd/system/$1.service"
    fi
}

# $1 = service name
remove_sysv_service()
{
    if [ -e "/etc/init.d/$1" ]; then
        if command -v update-rc.d > /dev/null 2>&1; then
            update-rc.d -f "$1" remove > /dev/null 2>&1 || true
        elif command -v chkconfig > /dev/null 2>&1; then
            chkconfig --del "$1" > /dev/null 2>&1 || true
        fi
        rm -f "/etc/init.d/$1"
    fi
}

# Mirrors server/bin/mgserver.sh so a one-shot mgserver command (loadpackage) runs with the same
# library and message-catalogue environment as the installed launcher.
open_mgserver_env()
{
    export LD_LIBRARY_PATH="${FDO_INST}/lib64:${MG_INST}/lib64:${MG_INST}/server/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export NLSPATH="${FDO_INST}/nls/%N${NLSPATH:+:$NLSPATH}"
    if [ "$(locale charmap 2>/dev/null)" != "UTF-8" ]; then
        for mg_utf8 in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
            if LC_ALL="$mg_utf8" locale charmap 2>/dev/null | grep -qx "UTF-8"; then
                export LANG="$mg_utf8"
                export LC_ALL="$mg_utf8"
                break
            fi
        done
    fi
    mkdir -p /var/lock/mgserver 2> /dev/null || true
}

# Loads every .mgp package in $LOAD_PACKAGES_DIR through the server's own loadpackage command, one
# server process per package, before the server daemon is started. A package that fails to load is
# reported and the installer exits non-zero at the end rather than pretending the deployment is as
# configured.
load_packages()
{
    if [ -z "$LOAD_PACKAGES_DIR" ]; then
        return 0
    fi
    echo "[install]: Loading .mgp packages from ${LOAD_PACKAGES_DIR}"
    found=0
    # set -f disables pathname expansion, so globs cannot be used here; split the find output on
    # newlines instead (a .mgp file name containing a newline is not something to support).
    saved_ifs=$IFS
    IFS='
'
    for pkg in $(find "$LOAD_PACKAGES_DIR" -maxdepth 1 -type f -name '*.mgp' | sort); do
        found=1
        echo "[install]: Loading package: $(basename "$pkg")"
        # A one-shot server can wedge in exit-time teardown, so bound it rather than let the
        # installer hang after the package has already been applied.
        if ( cd "${MG_INST}/server/bin" || exit 1; open_mgserver_env; timeout 600 ./mgserver loadpackage "$pkg" ); then
            echo "[install]: Loaded $(basename "$pkg")"
        else
            echo "[install]: WARNING - failed to load $(basename "$pkg")"
            PACKAGE_LOAD_FAILED=1
        fi
    done
    IFS=$saved_ifs
    if [ "$found" = "0" ]; then
        echo "[install]: WARNING - no .mgp packages found in ${LOAD_PACKAGES_DIR}"
    fi
}

post_install()
{
    # Each component the installer was told to install must actually be there, or the sed below
    # fails with "can't read ...: No such file or directory" and looks like a font or configuration
    # problem rather than an installer that produced nothing for that component.
    if [ "$WITH_SERVER" = "1" ] && [ ! -f "${MG_INST}/server/bin/serverconfig.ini" ]; then
        echo "[install]: FATAL - ${MG_INST} has no server/bin/serverconfig.ini"
        echo "[install]: this installer did not populate the MapGuide Server component"
        exit 1
    fi
    if [ "$WITH_WEBTIER" = "1" ] && [ ! -f "${MG_INST}/webserverextensions/www/webconfig.ini" ]; then
        echo "[install]: FATAL - ${MG_INST} has no webserverextensions/www/webconfig.ini"
        echo "[install]: this installer did not populate the MapGuide Web Tier component"
        exit 1
    fi

    if [ "$WITH_SERVER" = "1" ]; then
        echo "[config]: Updating serverconfig.ini with configuration choices"
        sed -i 's/MachineIp.*= '"${DEFAULT_SERVER_IP}"'/MachineIp = '"${server_ip}"'/g' ${MG_INST}/server/bin/serverconfig.ini
        sed -i 's/IpAddress.*= '"${DEFAULT_SERVER_IP}"'/IpAddress = '"${server_ip}"'/g' ${MG_INST}/server/bin/serverconfig.ini
        sed -i 's/Port.*= '"${DEFAULT_ADMIN_PORT}"'/Port = '"${admin_port}"'/g' ${MG_INST}/server/bin/serverconfig.ini
        sed -i 's/Port.*= '"${DEFAULT_CLIENT_PORT}"'/Port = '"${client_port}"'/g' ${MG_INST}/server/bin/serverconfig.ini
        sed -i 's/Port.*= '"${DEFAULT_SITE_PORT}"'/Port = '"${site_port}"'/g' ${MG_INST}/server/bin/serverconfig.ini

        # Generate the per-install internal server-to-server credential, which replaces the old
        # hard-coded system user/password. It sits next to serverconfig.ini (the server's working
        # directory) and is read by MgSecurityManager. Keep it across upgrades; in a multi-server
        # site, copy the same file to every server (including support servers).
        systemcredential="${MG_INST}/server/bin/systemcredential"
        if [ ! -f "$systemcredential" ]; then
            ( umask 077; {
                head -c 24 /dev/urandom | base64
                head -c 32 /dev/urandom | base64
            } > "$systemcredential" )
            chmod 600 "$systemcredential"
            echo "[config]: Generated internal system credential"
        fi

        set_font_directories
        # The OGC service descriptions name the web tier's address. The server owns these files
        # (they are under server/Wfs and server/Wms), so they are configured with the server even
        # when the web tier is installed on another host, using the port the caller supplied.
        echo "[config]: Updating OGC configuration files with configuration choices"
        sed -i 's/'"localhost:${DEFAULT_HTTPD_PORT}"'/'"localhost:${httpd_port}"'/g' ${MG_INST}/server/Wfs/OgcWfsService.config.awd
        sed -i 's/'"localhost:${DEFAULT_HTTPD_PORT}"'/'"localhost:${httpd_port}"'/g' ${MG_INST}/server/Wms/OgcWmsService.config.awd
    else
        echo "[config]: Skipping MapGuide Server configuration"
    fi

    if [ "$WITH_WEBTIER" = "1" ]; then
        echo "[config]: Updating webconfig.ini with configuration choices"
        sed -i 's/IpAddress.*= '"${DEFAULT_SERVER_IP}"'/IpAddress = '"${webtier_server_ip}"'/g' ${MG_INST}/webserverextensions/www/webconfig.ini
        sed -i 's/Port.*= '"${DEFAULT_ADMIN_PORT}"'/Port = '"${admin_port}"'/g' ${MG_INST}/webserverextensions/www/webconfig.ini
        sed -i 's/Port.*= '"${DEFAULT_CLIENT_PORT}"'/Port = '"${client_port}"'/g' ${MG_INST}/webserverextensions/www/webconfig.ini
        sed -i 's/Port.*= '"${DEFAULT_SITE_PORT}"'/Port = '"${site_port}"'/g' ${MG_INST}/webserverextensions/www/webconfig.ini
        echo "[config]: Updating httpd.conf with configuration choices"
        sed -i 's/Listen '"${DEFAULT_HTTPD_PORT}"'/Listen '"${httpd_port}"'/g' ${MG_INST}/webserverextensions/apache2/conf/httpd.conf
        sed -i 's/User '"${DEFAULT_HTTPD_USER}"'/User '"${httpd_user}"'/g' ${MG_INST}/webserverextensions/apache2/conf/httpd.conf
        sed -i 's/Group '"${DEFAULT_HTTPD_GROUP}"'/Group '"${httpd_group}"'/g' ${MG_INST}/webserverextensions/apache2/conf/httpd.conf
    else
        echo "[config]: Skipping MapGuide Web Tier configuration"
    fi

    if [ ${HAVE_TOMCAT} = "1" ]; then
        echo "[config]: Writing workers.properties for mod_jk"
        cat << EOF > ${MG_INST}/webserverextensions/apache2/conf/mapguide/workers.properties
# Define 1 real worker using ajp13
worker.list=worker1
# Set properties for worker1 (ajp13)
worker.worker1.type=ajp13
worker.worker1.host=${TOMCAT_AJP_LISTEN_HOST}
worker.worker1.port=${tomcat_port}
worker.worker1.lbfactor=50
worker.worker1.cachesize=10
worker.worker1.cache_timeout=600
worker.worker1.socket_keepalive=1
worker.worker1.recycle_timeout=300
worker.worker1.secret=${TOMCAT_AJP_SECRET}
EOF
        echo "[config]: Updating tomcat configs with configuration choices"
        sed -i "s|<!-- Define an AJP 1.3 Connector on port 8009 -->|<Connector protocol=\"AJP/1.3\" address=\"${TOMCAT_AJP_LISTEN_HOST}\" secret=\"${TOMCAT_AJP_SECRET}\" port=\"${tomcat_port}\" redirectPort=\"8443\" />|g" ${MG_INST}/webserverextensions/tomcat/conf/server.xml
    else
        echo "[config]: Skipping tomcat configuration"
    fi

    if [ "$WITH_WEBTIER" = "1" ]; then
        echo "[config]: Ensuring key directories exist"
        mkdir -p ${MG_INST}/webserverextensions/apache2/logs
        mkdir -p ${MG_INST}/webserverextensions/Temp
        mkdir -p ${MG_INST}/webserverextensions/www/fusion/lib/tcpdf/cache

        echo "[config]: Fixing permissions for certain folders"
        chmod 770 ${MG_INST}/webserverextensions/Temp

        if id "$httpd_user" >/dev/null 2>&1; then
            echo "[config]: chown-ing some key directories to user '$httpd_user'"
            chown ${httpd_user}:${httpd_group} ${MG_INST}/webserverextensions/Temp
            chown ${httpd_user}:${httpd_group} ${MG_INST}/webserverextensions/www/fusion/lib/tcpdf/cache
        else
            echo "[config]: User '$httpd_user' does not exist. Will not attempt any chown-ing of certain directories for temporary data"
            echo "[config]: Some web application behaviour may not work properly"
        fi
    fi

    # The development server listens where the MapGuide Server does when both are on this host (the
    # configured --server-ip); in a web-tier-only install that address is the remote server's, so it
    # listens on all interfaces instead, as the bundled Apache listener does.
    if [ "$WITH_SERVER" = "1" ]; then
        dev_http_server_bind=$server_ip
    else
        dev_http_server_bind=0.0.0.0
    fi

    if ! services_install_enabled;
    then
        echo "[config]: Skipping service registration as --no-service-install specified"
    elif have_systemd; then
        echo "[config]: Registering systemd services"
        mkdir -p /etc/systemd/system

        if [ "$WITH_SERVER" = "1" ]; then
            cat << EOF > /etc/systemd/system/mapguide.service
[Unit]
Description=MapGuide Server
After=network.target

[Service]
Type=forking
UMask=0022
PIDFile=/var/lock/mgserver/mgserverd.lock
ExecStart=${MG_INST}/server/bin/mgserverd.sh
ExecStop=${MG_INST}/server/bin/mapguidectl stop
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        else
            remove_systemd_service mapguide
        fi

        if [ "$WITH_WEBTIER" = "1" ]; then
            cat << EOF > /etc/systemd/system/apache-mapguide.service
[Unit]
Description=Apache HTTP Server (MapGuide)
After=network.target mapguide.service

[Service]
Type=forking
UMask=0022
PIDFile=${MG_INST}/webserverextensions/apache2/logs/httpd.pid
ExecStart=${MG_INST}/webserverextensions/apache2/bin/apachectl start
ExecStop=${MG_INST}/webserverextensions/apache2/bin/apachectl stop
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

            if [ "${HAVE_TOMCAT}" = "1" ]; then
                cat << EOF > /etc/systemd/system/tomcat-mapguide.service
[Unit]
Description=Tomcat servlet engine (MapGuide)
After=network.target

[Service]
Type=forking
UMask=0022
Environment=CATALINA_PID=${MG_INST}/webserverextensions/tomcat/temp/tomcat.pid
PIDFile=${MG_INST}/webserverextensions/tomcat/temp/tomcat.pid
ExecStart=${MG_INST}/webserverextensions/tomcat/bin/startup.sh
ExecStop=${MG_INST}/webserverextensions/tomcat/bin/shutdown.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
            else
                remove_systemd_service tomcat-mapguide
            fi
        else
            remove_systemd_service apache-mapguide
            remove_systemd_service tomcat-mapguide
        fi

        if [ "$HAVE_DEV_HTTP_SERVER" = "1" ]; then
            cat << EOF > /etc/systemd/system/mgdevhttpserver-mapguide.service
[Unit]
Description=MapGuide development HTTP server
After=network.target mapguide.service

[Service]
Type=simple
UMask=0022
WorkingDirectory=${MG_INST}/webserverextensions/bin
ExecStart=${MG_INST}/webserverextensions/bin/mgdevhttpserver -r ${MG_INST}/webserverextensions/www -w ${MG_INST}/webserverextensions/www/webconfig.ini -m ${MG_INST}/share/gis/coordsys/ -b ${dev_http_server_bind} -p ${dev_http_server_port}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        else
            remove_systemd_service mgdevhttpserver-mapguide
        fi

        systemctl daemon-reload || echo "[config]: WARNING - systemctl daemon-reload failed"
        services_to_enable=
        if [ "$WITH_SERVER" = "1" ]; then services_to_enable="$services_to_enable mapguide.service"; fi
        if [ "$WITH_WEBTIER" = "1" ]; then services_to_enable="$services_to_enable apache-mapguide.service"; fi
        if [ "$HAVE_TOMCAT" = "1" ]; then services_to_enable="$services_to_enable tomcat-mapguide.service"; fi
        if [ "$HAVE_DEV_HTTP_SERVER" = "1" ]; then services_to_enable="$services_to_enable mgdevhttpserver-mapguide.service"; fi
        if [ -n "$services_to_enable" ]; then
            systemctl enable $services_to_enable || echo "[config]: WARNING - could not enable:$services_to_enable"
        fi
    else
        echo "[config]: Registering SysV services"
        mkdir -p /etc/init.d
        if [ "$WITH_SERVER" = "1" ]; then
            ln -sf ${MG_INST}/server/bin/mapguidectl /etc/init.d/mapguide
            register_sysv_service mapguide 35 65
        else
            remove_sysv_service mapguide
        fi
        if [ "$WITH_WEBTIER" = "1" ]; then
            # apachectl is a control script, not an init script: it carries no LSB/chkconfig header, so
            # update-rc.d and chkconfig cannot register a symlink to it. Wrap it in one that does.
            cat << EOF > /etc/init.d/apache-mapguide
#!/bin/sh
### BEGIN INIT INFO
# Provides:          apache-mapguide
# Required-Start:    \$network \$remote_fs
# Required-Stop:     \$network \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Apache HTTP Server for MapGuide
### END INIT INFO
# chkconfig: 345 30 70
# description: Apache HTTP Server for MapGuide
# processname: httpd

exec "${MG_INST}/webserverextensions/apache2/bin/apachectl" "\$@"
EOF
            chmod +x /etc/init.d/apache-mapguide
            register_sysv_service apache-mapguide 30 70
        else
            remove_sysv_service apache-mapguide
        fi
        if [ "$HAVE_DEV_HTTP_SERVER" = "1" ]; then
            cat << EOF > /etc/init.d/mgdevhttpserver-mapguide
#!/bin/sh
### BEGIN INIT INFO
# Provides:          mgdevhttpserver-mapguide
# Required-Start:    \$network \$remote_fs
# Required-Stop:     \$network \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: MapGuide development HTTP server
### END INIT INFO
# chkconfig: 345 30 70
# description: MapGuide development HTTP server
# processname: mgdevhttpserver

PIDFILE=/var/run/mgdevhttpserver-mapguide.pid
start()
{
    if [ -f "\$PIDFILE" ] && kill -0 "\$(cat "\$PIDFILE")" 2>/dev/null; then
        echo "mgdevhttpserver already running"
        return 0
    fi
    cd "${MG_INST}/webserverextensions/bin" || return 1
    ./mgdevhttpserver -r "${MG_INST}/webserverextensions/www" -w "${MG_INST}/webserverextensions/www/webconfig.ini" -m "${MG_INST}/share/gis/coordsys/" -b ${dev_http_server_bind} -p ${dev_http_server_port} > /var/log/mgdevhttpserver-mapguide.log 2>&1 &
    echo \$! > "\$PIDFILE"
}
stop()
{
    if [ -f "\$PIDFILE" ]; then
        kill "\$(cat "\$PIDFILE")" 2>/dev/null || true
        rm -f "\$PIDFILE"
    fi
}
case "\$1" in
 start) start ;;
 stop) stop ;;
 restart) stop; start ;;
 *) echo "Usage: \$0 {start|stop|restart}"; exit 1 ;;
esac
EOF
            chmod +x /etc/init.d/mgdevhttpserver-mapguide
            register_sysv_service mgdevhttpserver-mapguide 30 70
        else
            remove_sysv_service mgdevhttpserver-mapguide
        fi
        if [ "$HAVE_TOMCAT" = "0" ]; then
            remove_sysv_service tomcat-mapguide
        fi
    fi
    
    if [ "$WITH_WEBTIER" = "1" ]; then
        if [ "$NO_HTTPD_START" = "1" ];
        then
            echo "[install]: Skipping httpd auto-start as --no-httpd-start specified"
        elif ! services_install_enabled; then
            echo "[install]: Skipping httpd auto-start as --no-service-install specified"
        else
            echo "[install]: Starting httpd"
            start_service apache-mapguide
        fi
    else
        echo "[install]: Skipping httpd start as the web tier is not installed"
    fi
    if [ "$WITH_SERVER" = "1" ];
    then
        # Packages are loaded before the daemon starts, which is what lets mgserver loadpackage own
        # the ports for its one-shot server process.
        load_packages
        if [ "$NO_MGSERVER_START" = "1" ];
        then
            echo "[install]: Skipping mgserver auto-start as --no-mgserver-start specified"
        elif ! services_install_enabled; then
            echo "[install]: Skipping mgserver auto-start as --no-service-install specified"
        else
            echo "[install]: Starting mgserver"
            start_service mapguide
        fi
    else
        echo "[install]: Skipping mgserver start as the server is not installed"
    fi
    if [ "$HAVE_DEV_HTTP_SERVER" = "1" ]; then
        if ! services_install_enabled; then
            echo "[install]: Skipping MgDevHttpServer auto-start as --no-service-install specified"
        else
            echo "[install]: Starting MgDevHttpServer"
            start_service mgdevhttpserver-mapguide
        fi
    fi
    if [ "$HAVE_TOMCAT" = "0" ];
    then
        echo "[install]: Skipping tomcat auto-start"
    else
        if services_install_enabled; then
            echo "[install]: Tomcat service script"
            cat << EOF > /etc/init.d/tomcat-mapguide
#!/bin/bash
# 
# tomcat
#
### BEGIN INIT INFO
# Provides:          tomcat-mapguide
# Required-Start:    \$network \$remote_fs
# Required-Stop:     \$network \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Tomcat servlet engine for MapGuide
### END INIT INFO
# chkconfig: 345 30 70
# description: Start up the Tomcat servlet engine.
# processname: tomcat

RETVAL=\$?
CATALINA_HOME="${MG_INST}/webserverextensions/tomcat"

case "\$1" in
 start)
        if [ -f \$CATALINA_HOME/bin/startup.sh ];
          then
    echo \$"Starting Tomcat"
            \$CATALINA_HOME/bin/startup.sh
        fi
;;
 stop)
        if [ -f \$CATALINA_HOME/bin/shutdown.sh ];
          then
    echo \$"Stopping Tomcat"
            \$CATALINA_HOME/bin/shutdown.sh
        fi
;;
 *)
 echo \$"Usage: \$0 {start|stop}"
exit 1
;;
esac

exit \$RETVAL
EOF
            chmod +x /etc/init.d/tomcat-mapguide
            if ! have_systemd; then
                register_sysv_service tomcat-mapguide 30 70
            fi
        else
            echo "[install]: Skipping tomcat service script as --no-service-install specified"
        fi
        if [ "$NO_TOMCAT_START" = "1" ];
        then
            echo "[install]: Skipping tomcat auto-start as --no-tomcat-start specified"
        elif ! services_install_enabled; then
            echo "[install]: Skipping tomcat auto-start as --no-service-install specified"
        elif have_systemd; then
            if [ -f /etc/systemd/system/tomcat-mapguide.service ]; then
                echo "[install]: Starting tomcat"
                systemctl start tomcat-mapguide.service
            else
                echo "[install]: WARNING - tomcat-mapguide.service not found"
            fi
        elif [ -e /etc/init.d/tomcat-mapguide ]; then
            # FIXME: Tomcat doesn't want to start from within this 
            # script (ps -A does not show a running java process afterwards) 
            # but starts fine without problems afterwards???
            echo "You can start tomcat by running: "
            echo "/etc/init.d/tomcat-mapguide start"
        else
            echo "[install]: WARNING - tomcat-mapguide service entry not found"
        fi
    fi
    echo "DONE!"
}

main
