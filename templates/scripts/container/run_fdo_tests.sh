#!/bin/bash

TEST_FDOCORE=1
TEST_SDF=1
TEST_SQLITE=1
TEST_OGR=1
TEST_GDAL=1
TEST_SHP=1
TEST_WMS=0
TEST_WFS=0
TEST_ODBC=
TEST_ODBC_SQLSERVER=0
TEST_ODBC_ACCESS=0
TEST_MYSQL=
TEST_POSTGIS=
TEST_SQLSERVER=
TEST_SQLSERVER_PERF=0
TEST_ORACLE=0
TEST_LOG_PATH=$(pwd)
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ODBC_SQLSERVER_INIT="$SCRIPT_DIR/test_init/OdbcSqlServerInit.txt"
ODBC_ACCESS_LSAN_SUPP="$SCRIPT_DIR/lsan/odbc-mdbtools.supp"
# Optional service lists for the WfsServiceTests/WmsServiceTests fixtures. They ship
# comments-only, so those fixtures report SKIPPED until a list names a service. The
# paths are passed to the suite as-is (no copy into the build tree), so they resolve
# both in the build container (/tmp/work/scripts) and in the env_test* one-shots
# (/scripts).
WFS_SERVICES_FILE="$SCRIPT_DIR/WfsServices.txt"
WMS_SERVICES_FILE="$SCRIPT_DIR/WmsServices.txt"

TEST_SUITE_NAME=
TEST_SUITE_START=$SECONDS
TEST_FAILURE_COUNT=0
FDO_BUILD_DIR=
SCRIPT_START=$SECONDS

check_for_errors()
{
  # $ 1 is the return code
  # $ 2 is text to display on failure.
  # $ 3 is whether to count the failure towards the script's exit status.
  # $ 4 is the suite's log file (optional; it tells a LeakSanitizer report apart from a test failure).
  if [ "${1}" -ne "0" ] && [ -n "${4}" ] && log_is_successful "${4}" && log_has_leak_report "${4}"; then
    # Every test passed, so all LeakSanitizer did was make the binary exit non-zero to draw
    # attention to its report. Say so, but do not fail the suite: the report is the point of
    # these instrumented Debug builds, and a run that only reports leaks is still a passing run.
    echo "  >> Test Suite ($TEST_SUITE_NAME) passed! (elapsed $(format_elapsed $((SECONDS - TEST_SUITE_START))))"
    echo "  >>   LeakSanitizer reported leaks: $(log_leak_summary "${4}") - see ${4}"
    echo "  >>   (exit code ${1} is the leak report, not a test failure)"
    return
  fi
  if [ "${1}" -ne "0" ]; then
    echo "  >> ERROR # ${1} : ${2}"
    if [ "${3}" -ne "0" ]; then
      # make our script exit with the right error code.
      #exit ${1}
      FAIL_COUNT=${1}
      TEST_FAILURE_COUNT=$((TEST_FAILURE_COUNT + FAIL_COUNT))
      echo "  >> Test Suite ($TEST_SUITE_NAME) has $FAIL_COUNT test failures (elapsed $(format_elapsed $((SECONDS - TEST_SUITE_START))))"
    fi
  else
    echo "  >> Test Suite ($TEST_SUITE_NAME) passed! (elapsed $(format_elapsed $((SECONDS - TEST_SUITE_START))))"
    if [ -n "${4}" ] && log_has_leak_report "${4}"; then
      echo "  >>   LeakSanitizer reported leaks: $(log_leak_summary "${4}") - see ${4}"
    fi
  fi
}

# Does the suite's log show a passing run? CppUnit prints "OK (<n>)" (or "OK (<n> tests)") when
# every test passed, and a "Failures !!!" block instead when they did not.
log_is_successful()
{
  [ -f "${1}" ] && grep -qE '(^|[[:space:]])OK \(' "${1}"
}

# Did LeakSanitizer report leaks in the suite's log? Its report always ends with a SUMMARY line.
log_has_leak_report()
{
  [ -f "${1}" ] && grep -qE '^SUMMARY: [A-Za-z]+Sanitizer: .*leaked' "${1}"
}

# The leak totals from the suite's LeakSanitizer report, e.g. "220980 byte(s) leaked in 2418 allocation(s)."
log_leak_summary()
{
  sed -n 's/^SUMMARY: [A-Za-z]*Sanitizer: //p' "${1}" 2> /dev/null | head -1
}

format_elapsed()
{
  # Formats a number of seconds (parameter 1) as a human readable duration
  local secs="${1}"

  if [ "$secs" -ge 3600 ]; then
    echo "$((secs / 3600))h $(((secs % 3600) / 60))m $((secs % 60))s"
  elif [ "$secs" -ge 60 ]; then
    echo "$((secs / 60))m $((secs % 60))s"
  else
    echo "${secs}s"
  fi
}

start_suite()
{
  # $ 1 is the suite name to display and report against
  TEST_SUITE_NAME="${1}"
  TEST_SUITE_START=$SECONDS
  echo "Running suite: $TEST_SUITE_NAME"
}

while [ $# -gt 0 ]; do    # Until you run out of parameters...
    case "$1" in
        --fdo-build-dir)
            FDO_BUILD_DIR="$2"
            shift
            ;;
        --log-path)
            TEST_LOG_PATH="$2"
            shift
            ;;
        --with-wms)
            TEST_WMS=1
            ;;
        --with-wfs)
            TEST_WFS=1
            ;;
        --wfs-services-file)
            WFS_SERVICES_FILE="$2"
            shift
            ;;
        --wms-services-file)
            WMS_SERVICES_FILE="$2"
            shift
            ;;
        --with-odbc-init)
            TEST_ODBC="$2"
            shift
            ;;
        --with-odbc-sqlserver)
            TEST_ODBC_SQLSERVER=1
            # Takes an optional init file; the shipped OdbcSqlServerInit.txt is the default so
            # that the bare flag keeps working.
            if [ $# -gt 1 ] && [ "${2#-}" == "$2" ];
            then
                ODBC_SQLSERVER_INIT="$2"
                shift
            fi
            ;;
        --with-odbc-access)
            TEST_ODBC_ACCESS=1
            ;;
        --with-mysql-init)
            TEST_MYSQL="$2"
            shift
            ;;
        --with-postgis-init)
            TEST_POSTGIS="$2"
            shift
            ;;
        --with-sqlserver-init)
            TEST_SQLSERVER="$2"
            shift
            ;;
        --with-sqlserver-perf)
            TEST_SQLSERVER_PERF=1
            ;;
        --with-oracle)
            TEST_ORACLE=1
            ;;
        --with-fdocore)
            TEST_FDOCORE=1
            ;;
        --with-sdf)
            TEST_SDF=1
            ;;
        --with-sqlite)
            TEST_SQLITE=1
            ;;
        --with-ogr)
            TEST_OGR=1
            ;;
        --with-gdal)
            TEST_GDAL=1
            ;;
        --with-shp)
            TEST_SHP=1
            ;;
        --without-fdocore)
            TEST_FDOCORE=0
            ;;
        --without-sdf)
            TEST_SDF=0
            ;;
        --without-sqlite)
            TEST_SQLITE=0
            ;;
        --without-ogr)
            TEST_OGR=0
            ;;
        --without-gdal)
            TEST_GDAL=0
            ;;
        --without-shp)
            TEST_SHP=0
            ;;
        --no-default-suites)
            TEST_FDOCORE=0
            TEST_SDF=0
            TEST_SQLITE=0
            TEST_OGR=0
            TEST_GDAL=0
            TEST_SHP=0
            ;;
        --help)
            echo "Usage: $0 (options)"
            echo "Options:"
            echo "  --fdo-build-dir [FDO build dir]"
            echo "  --log-path [Unit Test log path]"
            echo "  --with-wms [Run WMS Tests]"
            echo "  --with-wfs [Run WFS Tests]"
            echo "  --wms-services-file [service list for WmsServiceTests]"
            echo "                     (default: templates/scripts/container/WmsServices.txt, comments-only)"
            echo "  --wfs-services-file [service list for WfsServiceTests]"
            echo "                     (default: templates/scripts/container/WfsServices.txt, comments-only)"
            echo "  --with-oracle [Run Oracle Tests]"
            echo "  --with-odbc-init [Run ODBC Tests against provided init file]"
            echo "  --with-odbc-sqlserver [init file] [Run the ODBC provider's SQL Server suite (OdbcSqlServerTests)]"
            echo "                        (default init file: test_init/OdbcSqlServerInit.txt)"
            echo "  --with-odbc-access [Run the ODBC provider's Access suite (OdbcAccessTests) via mdb-tools]"
            echo "                     (applies templates/scripts/container/lsan/odbc-mdbtools.supp)"
            echo "  --with-mysql-init [Run MySQL Tests against provided init file]"
            echo "  --with-postgis-init [Run PostGIS Tests against provided init file]"
            echo "  --with-sqlserver-init [Run SQL Server Spatial Tests against provided init file]"
            echo "  --with-sqlserver-perf [Set FDO_SQS_PERF=1 for the SQL Server Spatial suite]"
            echo "  --with-fdocore [Run the FDO Core suite]"
            echo "  --with-sdf [Run the SDF suite]"
            echo "  --with-sqlite [Run the SQLite suite]"
            echo "  --with-ogr [Run the OGR suite]"
            echo "  --with-gdal [Run the GDAL suite]"
            echo "  --with-shp [Run the SHP suite]"
            echo "  --without-fdocore [Skip the FDO Core suite]"
            echo "  --without-sdf [Skip the SDF suite]"
            echo "  --without-sqlite [Skip the SQLite suite]"
            echo "  --without-ogr [Skip the OGR suite]"
            echo "  --without-gdal [Skip the GDAL suite]"
            echo "  --without-shp [Skip the SHP suite]"
            echo "  --no-default-suites [Skip the FDO Core, SDF, SQLite, OGR, GDAL and SHP suites]"
            echo "  --help [Display usage]"
            exit
            ;;
    esac
    shift   # Check next set of parameters.
done

# Warn about missing init files up front, so a mistyped path is not silently skipped
[ -n "$TEST_ODBC" ] && [ ! -f "$TEST_ODBC" ] && echo "WARNING: ODBC init file not found: $TEST_ODBC (suite will be skipped)"
[ -n "$TEST_POSTGIS" ] && [ ! -f "$TEST_POSTGIS" ] && echo "WARNING: PostGIS init file not found: $TEST_POSTGIS (suite will be skipped)"
[ -n "$TEST_MYSQL" ] && [ ! -f "$TEST_MYSQL" ] && echo "WARNING: MySQL init file not found: $TEST_MYSQL (suite will be skipped)"
[ -n "$TEST_SQLSERVER" ] && [ ! -f "$TEST_SQLSERVER" ] && echo "WARNING: SQL Server Spatial init file not found: $TEST_SQLSERVER (suite will be skipped)"
[ "$TEST_ODBC_SQLSERVER" == "1" ] && [ ! -f "$ODBC_SQLSERVER_INIT" ] && echo "WARNING: ODBC SQL Server init file not found: $ODBC_SQLSERVER_INIT (suite will fail)"
[ "$TEST_ODBC_ACCESS" == "1" ] && [ ! -f "$ODBC_ACCESS_LSAN_SUPP" ] && echo "WARNING: mdb-tools leak suppressions not found: $ODBC_ACCESS_LSAN_SUPP (mdbtools' own leaks will be reported)"
# A missing service list is not an error: the fixture skips. Warn anyway, so a mistyped
# override path is not mistaken for a list that simply names no services.
[ ! -f "$WFS_SERVICES_FILE" ] && echo "WARNING: WFS service list not found: $WFS_SERVICES_FILE (WfsServiceTests will report SKIPPED)"
[ ! -f "$WMS_SERVICES_FILE" ] && echo "WARNING: WMS service list not found: $WMS_SERVICES_FILE (WmsServiceTests will report SKIPPED)"

# Bail out early if nothing is selected, otherwise the run would silently do nothing
SELECTED_SUITES=0
[ "$TEST_FDOCORE" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_SDF" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_SQLITE" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_OGR" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_WMS" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_WFS" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_GDAL" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_SHP" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_ORACLE" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ -f "$TEST_ODBC" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_ODBC_SQLSERVER" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ "$TEST_ODBC_ACCESS" == "1" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ -f "$TEST_POSTGIS" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ -f "$TEST_MYSQL" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))
[ -f "$TEST_SQLSERVER" ] && SELECTED_SUITES=$((SELECTED_SUITES + 1))

if [ "$SELECTED_SUITES" -eq 0 ]; then
    echo "ERROR: No test suites selected, nothing to run."
    echo "The FDO Core, SDF, SQLite, OGR, GDAL and SHP suites run by default; add a --with-* flag for an optional suite, or drop the --without-*/--no-default-suites flags."
    exit 1
fi

echo "FDO build dir: $FDO_BUILD_DIR"
echo "Log path is: $TEST_LOG_PATH"
if [ ! -d "$TEST_LOG_PATH" ]; then
    mkdir -p $TEST_LOG_PATH
fi
cd $FDO_BUILD_DIR || exit

# Without this the NLS message catalogues are not found and every localized message falls back to
# its raw symbol name (e.g. FDOSM_220) instead of its English text, which breaks the message
# assertions in the provider suites. The host wrappers (env_test.sh/env_test_thin.sh) pass this in
# when they run us, but a hand-run inside an interactive container has nobody to do it, so default
# it to the catalogues in the build tree.
if [ -z "$NLSPATH" ]; then
    NLSPATH="$(pwd)/nls/linux/en_US/%N"
    export NLSPATH
    NLSPATH_DEFAULTED=1
    if [ ! -d "$(pwd)/nls/linux/en_US" ]; then
        echo "WARNING: $(pwd)/nls/linux/en_US does not exist, localized messages will not resolve"
    fi
fi

echo "NLSPATH: $NLSPATH${NLSPATH_DEFAULTED:+ (defaulted by this script)}"

# Some suites (GDAL, SHP) just cannot be run from their built location, so they need FDO to be at its
# installed location
# A generic tree links thirdparty libraries installed under /usr/local, which build_thin.sh now
# persists on the host. A tree built before that (or one whose prefix was deleted) cannot link until
# the full build repopulates it.
zlib_lib=$(sed -n 's/^ZLIB_LIBRARY_RELEASE:FILEPATH=//p' CMakeCache.txt 2>/dev/null)
case "$zlib_lib" in
    /usr/local/*)
        if [ ! -f "$zlib_lib" ]; then
            echo "FATAL: this FDO tree links the generic thirdparty prefix under /usr/local, but it is empty"
            echo "Run the full generic build once to populate it, then retry:"
            echo "    ./build_thin.sh --target fdo --distro generic --cpu x64"
            exit 1
        fi
        ;;
esac
"$SCRIPT_DIR/ensure_ninja.sh" || exit 1
INSTALL_START=$SECONDS
cmake --build . --target install
echo "FDO install completed in $(format_elapsed $((SECONDS - INSTALL_START)))"

# The SHP suite's locale test round-trips values through locale-specific encodings, so every locale
# it switches to with setlocale() has to exist: en_US.iso88591, en_US.utf8, fr_FR.iso88591 and
# ja_JP.eucjp. Debian's locale-gen spells the ISO-8859-1 variants without a codeset suffix (en_US,
# fr_FR), and only ja_JP.EUC-JP used to be generated, which left the fr_FR.iso88591 case -- the only
# one using a non-ASCII value -- failing.
#
# locale-gen is Debian/Ubuntu-only. The RHEL-family generator is localedef, but glibc-common does
# not install the locale sources it needs: the compiled locales (and the sources, when present) come
# from the glibc-langpack-<lang> packages. So detect localedef, install the langpacks for anything
# still missing, and only run localedef when it actually has source data to work from.
shp_locale_available()
{
    locale -a 2>/dev/null | grep -qix "$1"
}

# setlocale() falls back from a codeset-suffixed name to the base name, which is why the suite's
# en_US.iso88591 request works with only en_US installed. Treat the base locale as covering it so
# the check does not demand a variant the langpack deliberately does not ship (there is no
# en_US.iso88591 or fr_FR.iso88591 in the Rocky langpacks; the base locale is ISO-8859-1).
shp_locale_covered()
{
    case "$1" in
        en_US.iso88591) shp_locale_available en_US || shp_locale_available en_US.iso88591 ;;
        fr_FR.iso88591) shp_locale_available fr_FR || shp_locale_available fr_FR.iso88591 ;;
        ja_JP.eucjp)    shp_locale_available ja_JP || shp_locale_available ja_JP.eucjp ;;
        *)              shp_locale_available "$1" ;;
    esac
}

shp_missing_locales()
{
    missing=
    for loc in en_US.iso88591 en_US.utf8 fr_FR.iso88591 ja_JP.eucjp; do
        shp_locale_covered "$loc" || missing="$missing $loc"
    done
    echo "$missing"
}

shp_generate_locales()
{
    if command -v locale-gen >/dev/null 2>&1; then
        locale-gen en_US en_US.UTF-8 fr_FR ja_JP.EUC-JP
        update-locale
    elif command -v localedef >/dev/null 2>&1 \
         && [ -d /usr/share/i18n/locales ] \
         && [ -n "$(ls -A /usr/share/i18n/locales 2>/dev/null)" ]; then
        # Only when the sources are actually installed; Rocky's glibc-common leaves that directory
        # empty and the data lives in the glibc-langpack-<lang> packages instead.
        # Use the exact names the suite asks for, so a langpack that spells a codeset differently
        # (ja_JP.eucJP, fr_FR.ISO-8859-1) still leaves a locale setlocale() can find.
        localedef -i en_US -f ISO-8859-1 en_US.iso88591 2>/dev/null || true
        localedef -i en_US -f UTF-8 en_US.utf8 2>/dev/null || true
        localedef -i fr_FR -f ISO-8859-1 fr_FR.iso88591 2>/dev/null || true
        localedef -i ja_JP -f EUC-JP ja_JP.eucjp 2>/dev/null || true
    fi
}

shp_install_locale_packages()
{
    # The RHEL-family equivalent of Debian's `locales` package. Only the languages still missing
    # are installed; a failure (for example no network) is reported by the warning below rather
    # than aborting the run.
    pkgs=
    if ! shp_locale_covered en_US.iso88591 || ! shp_locale_covered en_US.utf8; then
        pkgs="$pkgs glibc-langpack-en"
    fi
    shp_locale_covered fr_FR.iso88591 || pkgs="$pkgs glibc-langpack-fr"
    shp_locale_covered ja_JP.eucjp || pkgs="$pkgs glibc-langpack-ja"
    [ -z "$pkgs" ] && return 0
    echo "Installing locale data for the SHP suite:$pkgs"
    if command -v dnf >/dev/null 2>&1; then
        dnf install -y $pkgs >/dev/null 2>&1 || true
    elif command -v microdnf >/dev/null 2>&1; then
        microdnf install -y $pkgs >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        yum install -y $pkgs >/dev/null 2>&1 || true
    fi
}

if [ -n "$(shp_missing_locales)" ]; then
    shp_generate_locales
    if [ -n "$(shp_missing_locales)" ]; then
        # localedef could not run (no source data): install the langpacks and try again.
        shp_install_locale_packages
        shp_generate_locales
    fi
fi
for loc in en_US.iso88591 en_US.utf8 fr_FR.iso88591 ja_JP.eucjp; do
    shp_locale_covered "$loc" || echo "WARNING: locale $loc is not available; the SHP locale tests will fail (install the matching glibc-langpack-* package)"
done

# FDO's narrow (char) ODBC path emits UTF-8, and unixODBC converts that narrow SQL to wide using
# LC_CTYPE. A C program starts in the "C" locale no matter what the environment says, so the suites
# call setlocale() themselves (Thirdparty/cppunit/HostApp/TestMain.cpp) -- but that only helps if the
# environment asks for a UTF-8 LC_CTYPE. In the "C" locale the driver reads the UTF-8 bytes as
# Latin-1, so a non-ASCII name in a statement literal matches nothing and the statement silently
# returns no rows; that is how the SQL Server provider's schema-attribute lookups failed. Only
# LC_CTYPE is defaulted: LC_NUMERIC and LC_COLLATE stay in the "C" locale the suites expect.
if [ -z "$LC_CTYPE" ] && [ -z "$LC_ALL" ]; then
    LC_CTYPE=C.UTF-8
    export LC_CTYPE
    LC_CTYPE_DEFAULTED=1
fi

echo "LC_CTYPE: $LC_CTYPE${LC_CTYPE_DEFAULTED:+ (defaulted by this script)}"

echo "Starting unit tests"

if [ "$TEST_FDOCORE" == "1" ];
then
    pushd Fdo/UnitTest >& /dev/null
    start_suite "FDO Core"
    ./UnitTest >& $TEST_LOG_PATH/Fdo_unit_test_log.txt
    check_for_errors $? "Fdo unit test returned an error, please check $TEST_LOG_PATH/Fdo_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/Fdo_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_SDF" == "1" ];
then
    pushd Providers/SDF/Src/UnitTest >& /dev/null
    start_suite "SDF"
    ./UnitTest >& $TEST_LOG_PATH/Sdf_unit_test_log.txt
    check_for_errors $? "Sdf unit test returned an error, please check $TEST_LOG_PATH/Sdf_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/Sdf_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_SQLITE" == "1" ];
then
    pushd Providers/SQLite/Src/UnitTest >& /dev/null
    start_suite "SQLite"
    ./UnitTest >& $TEST_LOG_PATH/SQLite_unit_test_log.txt
    check_for_errors $? "SQLite unit test returned an error, please check $TEST_LOG_PATH/SQLite_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/SQLite_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_OGR" == "1" ];
then
    pushd Providers/OGR/Src/UnitTest >& /dev/null
    start_suite "OGR"
    ./UnitTest >& $TEST_LOG_PATH/OGR_unit_test_log.txt
    check_for_errors $? "OGR unit test returned an error, please check $TEST_LOG_PATH/OGR_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/OGR_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_WMS" == "1" ];
then
    pushd Providers/WMS/Src/UnitTest >& /dev/null
    start_suite "WMS"
    # WmsServiceTests reads the "servicesfile" variable UnitTest.cpp exports from this
    # argument; every other WMS fixture still runs and still uses its own endpoints.
    ./UnitTest "servicesfile=$WMS_SERVICES_FILE" >& $TEST_LOG_PATH/Wms_unit_test_log.txt
    check_for_errors $? "Wms unit test returned an error, please check $TEST_LOG_PATH/Wms_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/Wms_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_WFS" == "1" ];
then
    pushd Providers/WFS/Src/UnitTest >& /dev/null
    start_suite "WFS"
    # WfsServiceTests reads the "servicesfile" variable UnitTest.cpp exports from this
    # argument; every other WFS fixture still runs and still uses its own endpoints.
    ./UnitTest "servicesfile=$WFS_SERVICES_FILE" >& $TEST_LOG_PATH/Wfs_unit_test_log.txt
    check_for_errors $? "Wfs unit test returned an error, please check $TEST_LOG_PATH/Wfs_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/Wfs_unit_test_log.txt"
    popd >& /dev/null
fi

# The GenericRdbms provider suites load their provider through the FDO registry. Putting the install
# on LD_LIBRARY_PATH also selects the installed libFDO -- it wins over the test binary's DT_RUNPATH --
# so these suites run the installed core against the installed providers.xml, whose entries are bare
# library names ("libMySQLProvider.so") that dlopen() resolves through this same path. This has to be
# exported before the first of them: with it set only for the GDAL/SHP suites further down, MySQL
# failed all 221 of its fixtures with "Cannot open libMySQLProvider.so". The SQL Server Spatial suite
# below overrides it to empty because it has to run the provider in the build tree; that suite finds
# its own registry in the test binary's directory (FdoRegistryUtility::GetFileName() probes next to
# the executable, not the working directory).
# Discover the install rather than pinning its version: a baseline bump renames /usr/local/fdo-<ver>.
FDO_INSTALL=$(ls -d /usr/local/fdo-[0-9]* 2>/dev/null | sort -V | tail -1)
if [ -n "$FDO_INSTALL" ]; then
    export LD_LIBRARY_PATH="${FDO_INSTALL}/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

if [ -f "$TEST_ODBC" ];
then
    pushd Providers/GenericRdbms/Src/UnitTest >& /dev/null
    start_suite "ODBC"
    ./UnitTestOdbc initfiletest=$TEST_ODBC >& $TEST_LOG_PATH/Odbc_unit_test_log.txt
    check_for_errors $? "Odbc unit test returned an error, please check $TEST_LOG_PATH/Odbc_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/Odbc_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_ODBC_SQLSERVER" == "1" ];
then
    pushd Providers/GenericRdbms/Src/UnitTest >& /dev/null
    start_suite "ODBC SQL Server"
    # The registry name restricts the run to the SQL Server fixtures; the other
    # Odbc* suites need the Windows-only Access/Excel/dBase/Text drivers, and
    # each would be run against this init file otherwise.
    ./UnitTestOdbc initfiletest=$ODBC_SQLSERVER_INIT OdbcSqlServerTests >& $TEST_LOG_PATH/OdbcSqlServer_unit_test_log.txt
    check_for_errors $? "Odbc SQL Server unit test returned an error, please check $TEST_LOG_PATH/OdbcSqlServer_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/OdbcSqlServer_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_ODBC_ACCESS" == "1" ];
then
    pushd Providers/GenericRdbms/Src/UnitTest >& /dev/null
    start_suite "ODBC Access"
    # mdb-tools needs no DSN: the fixtures build a DRIVER={MDBTools};DBQ=...
    # connection string from the executable's directory, where MSTest.mdb is staged.
    #
    # The driver leaks a glib object per evaluated WHERE expression (see the suppressions
    # file). Matching that stack needs LSan's accurate unwinder, because glib ships no
    # unwind tables; the suite runs in about a second, so the cost is irrelevant here.
    ASAN_OPTIONS="${ASAN_OPTIONS:+${ASAN_OPTIONS}:}fast_unwind_on_malloc=0" \
    LSAN_OPTIONS="${LSAN_OPTIONS:+${LSAN_OPTIONS}:}suppressions=$ODBC_ACCESS_LSAN_SUPP" \
        ./UnitTestOdbc OdbcAccessTests >& $TEST_LOG_PATH/OdbcAccess_unit_test_log.txt
    check_for_errors $? "Odbc Access unit test returned an error, please check $TEST_LOG_PATH/OdbcAccess_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/OdbcAccess_unit_test_log.txt"
    popd >& /dev/null
fi

if [ -f "$TEST_POSTGIS" ];
then
    pushd Providers/GenericRdbms/Src/UnitTest >& /dev/null
    start_suite "PostGIS"
    ./UnitTestPostGis initfiletest=$TEST_POSTGIS >& $TEST_LOG_PATH/PostGis_unit_test_log.txt
    check_for_errors $? "PostGis unit test returned an error, please check $TEST_LOG_PATH/PostGis_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/PostGis_unit_test_log.txt"
    popd >& /dev/null
fi

if [ -f "$TEST_MYSQL" ];
then
    pushd Providers/GenericRdbms/Src/UnitTest >& /dev/null
    start_suite "MySQL"
    ./UnitTestMySql initfiletest=$TEST_MYSQL >& $TEST_LOG_PATH/MySql_unit_test_log.txt
    check_for_errors $? "MySql unit test returned an error, please check $TEST_LOG_PATH/MySql_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/MySql_unit_test_log.txt"
    popd >& /dev/null
fi

if [ -f "$TEST_SQLSERVER" ];
then
    pushd Providers/GenericRdbms/Src/UnitTest >& /dev/null
    start_suite "SQL Server Spatial"
    # The provider reads its coordinate system catalogue and MetaSchema scripts from the "com"
    # sub-directory of its own library, exactly like the MySQL and PostGIS providers, so no
    # environment is needed to locate them. This suite must run against the provider in the build
    # tree, because that is the one the fixture catalogue is staged beside (see the SQL Server
    # Spatial CMakeLists): the test WKTs the master files expect are not in the shipped one. An
    # inherited LD_LIBRARY_PATH pointing at the install would load the installed provider instead,
    # so clear it for this run; the binary's RUNPATH already resolves everything.
    if [ "$TEST_SQLSERVER_PERF" == "1" ]; then
        # FDO_SQS_PERF=1 opts the provider in to the round-trip reductions
        # (memoized SQLDescribeParam() and the cached database object catalog).
        # Any other value, including unset, keeps the original behaviour, so the
        # flag is off unless --with-sqlserver-perf asks for it.
        LD_LIBRARY_PATH= FDO_SQS_PERF=1 ./UnitTestSQLServerSpatial initfiletest=$TEST_SQLSERVER >& $TEST_LOG_PATH/SqlServerSpatial_unit_test_log.txt
    else
        LD_LIBRARY_PATH= ./UnitTestSQLServerSpatial initfiletest=$TEST_SQLSERVER >& $TEST_LOG_PATH/SqlServerSpatial_unit_test_log.txt
    fi
    check_for_errors $? "SqlServerSpatial unit test returned an error, please check $TEST_LOG_PATH/SqlServerSpatial_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/SqlServerSpatial_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_ORACLE" == "1" ];
then
    # The King Oracle provider is linked against the Oracle Instant Client under sdks/, and the
    # build baked that absolute container path into the provider's RUNPATH (ORACLE_LIBRARY_CLNTSH
    # in the CMake cache is what it was configured with). A RUNPATH only resolves an object's own
    # dependencies, so libclntsh.so.12.1's dependencies (libmql1, libipc1, libnnz12, libons -- all
    # sitting next to it in the same directory) still have to be found on LD_LIBRARY_PATH.
    # Without it the suite does not even start: "libmql1.so: cannot open shared object file".
    oracle_lib_dir=$(sed -n 's/^ORACLE_LIBRARY_CLNTSH:FILEPATH=//p' CMakeCache.txt 2> /dev/null)
    oracle_lib_dir=${oracle_lib_dir%/*}
    if [ -z "$oracle_lib_dir" ] || [ ! -d "$oracle_lib_dir" ]; then
        echo "  >> WARNING: Oracle Instant Client not found (ORACLE_LIBRARY_CLNTSH in CMakeCache.txt points at '$oracle_lib_dir'), the suite will fail to load libclntsh"
    fi
    # OCI needs libaio, which the develop images install (`libaio1` on ubuntu, `libaio` on the
    # RHEL-family generic image); install it when it is missing, as the suite may be running in an
    # image built before that dependency was added.
    if ! ldconfig -p 2> /dev/null | grep -q 'libaio\.so\.1'; then
        echo "  >> libaio.so.1 is missing (the Oracle Instant Client needs it); installing it"
        if command -v dnf >/dev/null 2>&1; then
            dnf install -y libaio >/dev/null 2>&1 || true
        elif command -v microdnf >/dev/null 2>&1; then
            microdnf install -y libaio >/dev/null 2>&1 || true
        elif command -v yum >/dev/null 2>&1; then
            yum install -y libaio >/dev/null 2>&1 || true
        elif command -v apt-get >/dev/null 2>&1; then
            apt-get update >/dev/null 2>&1 || true
            apt-get install -y libaio1 >/dev/null 2>&1 || true
        fi
    fi
    if ! ldconfig -p 2> /dev/null | grep -q 'libaio\.so\.1'; then
        echo "  >> WARNING: libaio.so.1 is not installed in this image, the Oracle client cannot load without it (apt-get install -y libaio1, or dnf install -y libaio on RHEL/Fedora/Rocky)"
    fi
    # The suite opens connections both from a full connection string (KG_DEFAULT_ORA_CONNECTION) and
    # from a username/password/service triplet (KG_ORA_*), and the King Oracle README in the FDO
    # sources documents that all of them have to be set together. Point them at the Oracle XE the
    # dbs compose stack publishes on the host, the same way the PostGIS and MySQL init files reach
    # theirs, and leave anything already exported alone so another instance can still be targeted.
    fdo_src_dir=$(sed -n 's/^CMAKE_HOME_DIRECTORY:INTERNAL=//p' CMakeCache.txt 2> /dev/null)
    KG_ORA_SERVICE=${KG_ORA_SERVICE:-"//host.docker.internal:1521/xe"}
    KG_ORA_USERNAME=${KG_ORA_USERNAME:-"fdounittest"}
    if [ -z "$KG_ORA_PASSWORD" ]; then
        # The credentials the suite expects are the ones its own fixture creates, so read the password
        # out of ora_init.sql rather than keeping a copy of it here.
        ora_init_sql="$fdo_src_dir/Providers/KingOracle/src/KgOraUnitTest/ora_init.sql"
        KG_ORA_PASSWORD=$(grep -oE 'IDENTIFIED BY[[:space:]]+[^;"[:space:]]+' "$ora_init_sql" 2> /dev/null | head -1 | awk '{print $NF}')
    fi
    export KG_ORA_SERVICE
    export KG_ORA_USERNAME
    if [ -n "$KG_ORA_PASSWORD" ]; then
        export KG_ORA_PASSWORD
        KG_DEFAULT_ORA_CONNECTION="Username=$KG_ORA_USERNAME;Password=$KG_ORA_PASSWORD;Service=$KG_ORA_SERVICE;OracleSchema=$KG_ORA_USERNAME"
        export KG_DEFAULT_ORA_CONNECTION
    else
        echo "  >> WARNING: no Oracle password found in $ora_init_sql, the suite will fall back to its built-in defaults (which point at localhost)"
    fi
    echo "  >> Oracle instance: $KG_ORA_SERVICE as $KG_ORA_USERNAME"
    ora_hostport=${KG_ORA_SERVICE#//}
    ora_hostport=${ora_hostport%%/*}
    ora_host=${ora_hostport%%:*}
    ora_port=${ora_hostport##*:}
    case "$ora_port" in
        ''|*[!0-9]*)
            ;;
        *)
            if command -v timeout > /dev/null 2>&1 && ! timeout 2 bash -c "exec 3<>/dev/tcp/$ora_host/$ora_port" 2> /dev/null; then
                echo "  >> WARNING: nothing is listening on $ora_hostport (is the dbs compose stack up?)"
            fi
            ;;
    esac
    pushd Providers/KingOracle/src/KgOraUnitTest >& /dev/null
    start_suite "King Oracle"
    LD_LIBRARY_PATH="$oracle_lib_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ./KgOraUnitTest >& $TEST_LOG_PATH/Oracle_unit_test_log.txt
    check_for_errors $? "Oracle unit test returned an error, please check $TEST_LOG_PATH/Oracle_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/Oracle_unit_test_log.txt"
    popd >& /dev/null
fi

# GDAL and SHP also need FDO installed at the default location, which the export above has already
# put on the path.

if [ "$TEST_GDAL" == "1" ];
then
    pushd Providers/GDAL/Src/UnitTest >& /dev/null
    [ -f providers.xml ] && rm providers.xml # Having this local copy sadly doesn't work, so remove it
    start_suite "GDAL"
    ./UnitTest >& $TEST_LOG_PATH/GDAL_unit_test_log.txt
    check_for_errors $? "GDAL unit test returned an error, please check $TEST_LOG_PATH/GDAL_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/GDAL_unit_test_log.txt"
    popd >& /dev/null
fi

if [ "$TEST_SHP" == "1" ];
then
    # This suite creates filesets under TestData and opens them with IDF_CREATE_NEW (which fails if
    # the file is already there), so it is sensitive to whatever an earlier run left behind.
    # TestData/clean (shipped with the FDO sources) only removes *Generated.*, *.idx, schema.xml and
    # Testing/, leaving e.g. TestingSC/, InsertTest_default_values/ and the sidecars some tests create
    # inside the shipped data directories. Restoring the whole tree from the sources this build was
    # configured against instead always starts the suite in the state a fresh build has.
    fdo_src_dir=$(sed -n 's/^CMAKE_HOME_DIRECTORY:INTERNAL=//p' CMakeCache.txt 2> /dev/null)
    pushd Providers/SHP/Src/UnitTest >& /dev/null
    [ -f providers.xml ] && rm providers.xml # Having this local copy sadly doesn't work, so remove it
    if [ -n "$fdo_src_dir" ] && [ -d "$fdo_src_dir/Providers/SHP/TestData" ]; then
        rm -rf ../../TestData
        cp -a "$fdo_src_dir/Providers/SHP/TestData" ../../
    else
        echo "WARNING: unable to locate the SHP TestData sources (see $fdo_src_dir), falling back to TestData/clean"
        [ -f ../../TestData/clean ] && sh ../../TestData/clean
    fi
    start_suite "SHP"
    ./UnitTest >& $TEST_LOG_PATH/Shp_unit_test_log.txt
    check_for_errors $? "Shp unit test returned an error, please check $TEST_LOG_PATH/Shp_unit_test_log.txt for more information" "0" "$TEST_LOG_PATH/Shp_unit_test_log.txt"
    popd >& /dev/null
fi

echo "End unit tests..."
echo "Total elapsed time: $(format_elapsed $((SECONDS - SCRIPT_START)))"

if [ "$TEST_FAILURE_COUNT" -ne "0" ];
then
    echo "$TEST_FAILURE_COUNT tests failed in total"
    exit $TEST_FAILURE_COUNT
fi