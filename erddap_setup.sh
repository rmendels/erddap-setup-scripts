#!/usr/bin/env bash
#
# erddap_setup.sh -- install ERDDAP(TM) natively on a Linux server or VM
#
# Installs, all at their latest releases:
#   * Eclipse Temurin (Adoptium) Java JDK 25   (required by ERDDAP v2.29.0+)
#   * Apache Tomcat 11.x                        (same major version as the official
#                                                ERDDAP Docker image)
#   * ERDDAP WAR from github.com/ERDDAP/erddap/releases/latest
#   * ERDDAP default content (setup.xml, datasets.xml) from ERDDAP/erddapContent
# and then:
#   * asks a few questions and writes a FIRST PASS of setup.xml
#   * writes setenv.sh, server.xml and context.xml following the ERDDAP docs
#   * creates bigParentDirectory, a 'tomcat' system user and a systemd service
#
# Safe to re-run: an existing setup.xml / datasets.xml is never overwritten
# without asking, and re-running upgrades Java, Tomcat and ERDDAP in place.
#
# Usage:  sudo ./erddap_setup.sh [options]
#   -y, --yes              accept every default, ask nothing (see "Answers" below)
#   --erddap-version TAG   install a specific ERDDAP release (e.g. v2.31.4)
#                          instead of the latest one
#   --skip-setup-xml       leave setup.xml as the default sample file, which
#                          you then edit by hand (same as answering 'n' to
#                          "Fill in setup.xml from your answers?")
#   --no-service           do not create / start the systemd service
#   -h, --help             show this help
#
# Answers can be supplied ahead of time as environment variables, which is
# handy for a GCP startup script or other automation, e.g.
#   sudo ERDDAP_HOST=erddap.example.org ERDDAP_adminEmail=me@example.org \
#        ./erddap_setup.sh -y
# Any variable named ERDDAP_<setup.xml tag> (ERDDAP_baseUrl, ERDDAP_adminEmail,
# ERDDAP_emailSmtpHost, ...) is used as the answer for that tag.
# Other overrides: INSTALL_DIR, TOMCAT_USER, BIG_PARENT_DIR, ERDDAP_MEMORY_MB,
# DEPLOY_MODE (1|2|3, see the questions), FILL_SETUP_XML (yes|no),
# TOMCAT_MAJOR, JAVA_MAJOR.

set -Eeuo pipefail

# ----------------------------------------------------------------------------
# Configuration (override with environment variables)
# ----------------------------------------------------------------------------
INSTALL_DIR="${INSTALL_DIR:-/usr/local}"
TOMCAT_USER="${TOMCAT_USER:-tomcat}"
JAVA_MAJOR="${JAVA_MAJOR:-25}"
TOMCAT_MAJOR="${TOMCAT_MAJOR:-11}"
JAVA_DIR="${INSTALL_DIR}/java_erddap"          # symlink -> actual JDK dir
TOMCAT_DIR="${INSTALL_DIR}/tomcat_erddap"      # symlink -> actual Tomcat dir
SERVICE_NAME="erddap"

ASSUME_YES=0
DO_SETUP_XML=1
DO_SERVICE=1
ERDDAP_TAG="${ERDDAP_TAG:-latest}"

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 99; }
# Report unexpected failures once. Exit code 99 means "already reported", so a
# failure inside a ( subshell ) or $( ) is not reported a second time.
on_err() {
    local rc=$?
    if [[ $rc -eq 99 ]]; then exit 99; fi
    die "command failed (line $1): $2"
}
trap 'on_err ${LINENO} "${BASH_COMMAND}"' ERR

usage() { sed -n '2,/^set -Eeuo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0; }

# true if we can really talk to a terminal (also works under curl ... | bash)
have_tty() { { : </dev/tty; } 2>/dev/null; }

# ask VAR "Question" "default" [secret]
#   If VAR is already set in the environment it is used as-is.
#   With -y (or no terminal available) the default is used.
#   Reads from /dev/tty so the script also works when piped (curl ... | bash).
ask() {
    local __var=$1 __q=$2 __def=${3:-} __secret=${4:-} __ans=""
    if [[ -n "${!__var+x}" ]]; then return 0; fi
    if [[ $ASSUME_YES -eq 1 ]] || ! have_tty; then
        printf -v "$__var" '%s' "$__def"; return 0
    fi
    if [[ -n "$__secret" ]]; then
        read -r -s -p "    ${__q} [hidden${__def:+, Enter keeps default}]: " __ans </dev/tty; echo
    else
        read -r -p "    ${__q} [${__def}]: " __ans </dev/tty
    fi
    printf -v "$__var" '%s' "${__ans:-$__def}"
}


# ask_required VAR "Question" "placeholder"
#   Like ask, but ERDDAP refuses to start while setup values still hold the
#   sample placeholders, so keep asking until we get a real answer. Without a
#   terminal (-y) the placeholder is used and listed in the final warning.
MISSING=()
ask_required() {
    local __var=$1 __q=$2 __ph=$3 __ans=""
    if [[ -n "${!__var+x}" ]]; then return 0; fi
    if [[ $ASSUME_YES -eq 1 ]] || ! have_tty; then
        printf -v "$__var" '%s' "$__ph"; MISSING+=("${__var#ERDDAP_}"); return 0
    fi
    while :; do
        read -r -p "    ${__q} (required): " __ans </dev/tty
        [[ -n "$__ans" && "$__ans" != "$__ph" ]] && break
        echo "    -> ERDDAP will not start with an empty or sample value; please enter one."
    done
    printf -v "$__var" '%s' "$__ans"
}

confirm() {  # confirm "Question" default(y|n)
    local ans
    if [[ $ASSUME_YES -eq 1 ]] || ! have_tty; then [[ "$2" == y ]]; return; fi
    read -r -p "    $1 [$( [[ $2 == y ]] && echo Y/n || echo y/N )]: " ans </dev/tty
    ans=${ans:-$2}
    [[ "$ans" =~ ^[Yy] ]]
}

download() {  # download URL DEST
    info "Downloading $1"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$2" "$1" \
        || die "download failed: $1"
}

first_dir_in_tar() { ( set +o pipefail; tar -tzf "$1" | head -1 | cut -d/ -f1 ); }

# Is this machine a Google Compute Engine VM?  (metadata server answers)
gce_metadata() {
    curl -fs --max-time 2 -H "Metadata-Flavor: Google" \
        "http://metadata.google.internal/computeMetadata/v1/$1" 2>/dev/null
}

# ----------------------------------------------------------------------------
# Arguments and pre-flight checks
# ----------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case $1 in
        -y|--yes)          ASSUME_YES=1 ;;
        --erddap-version)  ERDDAP_TAG=${2:?--erddap-version needs a tag}; shift ;;
        --skip-setup-xml)  DO_SETUP_XML=0 ;;
        --no-service)      DO_SERVICE=0 ;;
        -h|--help)         usage ;;
        *)                 die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

[[ $EUID -eq 0 ]] || die "please run as root, e.g.:  sudo $0 $*"
[[ "$(uname -s)" == Linux ]] || die "this script is for Linux only"

case $(uname -m) in
    x86_64|amd64)  ARCH=x64 ;;
    aarch64|arm64) ARCH=aarch64 ;;
    *) die "unsupported CPU architecture: $(uname -m)" ;;
esac

WORK=$(mktemp -d /tmp/erddap_setup.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

echo "=== ERDDAP(TM) installation script ==="

# ----------------------------------------------------------------------------
# Step 1: OS packages
# ----------------------------------------------------------------------------
log "Step 1: Installing required OS packages"
if   command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates tar gzip unzip python3 tcsh \
        fontconfig fonts-dejavu-core
elif command -v dnf >/dev/null; then
    dnf install -y -q curl ca-certificates tar gzip unzip python3 tcsh \
        fontconfig dejavu-sans-fonts dejavu-sans-mono-fonts dejavu-serif-fonts
elif command -v yum >/dev/null; then
    yum install -y -q curl ca-certificates tar gzip unzip python3 tcsh \
        fontconfig dejavu-sans-fonts dejavu-sans-mono-fonts dejavu-serif-fonts
elif command -v zypper >/dev/null; then
    zypper --non-interactive install curl ca-certificates tar gzip unzip python3 \
        tcsh fontconfig dejavu-fonts
elif command -v pacman >/dev/null; then
    pacman -Sy --noconfirm --needed curl ca-certificates tar gzip unzip python \
        tcsh fontconfig ttf-dejavu
else
    die "no supported package manager found; install curl, tar, unzip, python3, csh/tcsh, fontconfig and DejaVu fonts by hand"
fi
info "csh (needed by some ERDDAP scripts), fontconfig and DejaVu fonts are installed"

# ----------------------------------------------------------------------------
# Step 2: Questions (asked up front so the rest runs unattended)
# ----------------------------------------------------------------------------
log "Step 2: A few questions (press Enter to accept the [default])"

ON_GCE=0
DEFAULT_HOST=$(hostname -f 2>/dev/null || hostname)
if GCE_IP=$(gce_metadata "instance/network-interfaces/0/access-configs/0/external-ip"); then
    ON_GCE=1
    [[ -n "$GCE_IP" ]] && DEFAULT_HOST=$GCE_IP
    info "Detected a Google Compute Engine VM (external IP: ${GCE_IP:-none})"
fi

TOTAL_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
DEFAULT_MEM_MB=$(( TOTAL_MB / 2 )); (( DEFAULT_MEM_MB < 1024 )) && DEFAULT_MEM_MB=1024
ask ERDDAP_MEMORY_MB "Java heap for ERDDAP in MB (this machine has ${TOTAL_MB} MB; docs say <= 1/2)" "$DEFAULT_MEM_MB"

cat <<'EOF'

    How will users reach this ERDDAP?
      1) Directly on port 8080 over plain HTTP (testing / internal use)
      2) Through a reverse proxy ON THIS MACHINE (nginx, Apache, Caddy) doing HTTPS
      3) Through a cloud load balancer doing HTTPS (e.g. a GCP HTTPS Load Balancer)
EOF
ask DEPLOY_MODE "Choose 1, 2 or 3" 1
[[ "$DEPLOY_MODE" =~ ^[123]$ ]] || die "DEPLOY_MODE must be 1, 2 or 3"
ask ERDDAP_HOST "Public host name users will type (DNS name preferred over an IP)" "$DEFAULT_HOST"

if [[ $DEPLOY_MODE == 1 ]]; then
    DEF_BASEURL="http://${ERDDAP_HOST}:8080"
    DEF_HTTPSURL=""
else
    # The ERDDAP docs: to encourage https, make baseUrl the same as baseHttpsUrl
    DEF_BASEURL="https://${ERDDAP_HOST}"
    DEF_HTTPSURL="https://${ERDDAP_HOST}"
fi

ask BIG_PARENT_DIR "bigParentDirectory (cache, logs, flags; lots of disk; outside Tomcat)" "/erddapData/"
[[ "$BIG_PARENT_DIR" == */ ]] || BIG_PARENT_DIR="${BIG_PARENT_DIR}/"

if [[ $DO_SETUP_XML -eq 1 ]]; then
    cat <<'EOF'

    setup.xml holds this server's settings (URLs, administrator contact, email).
    The script can fill in the required ones from about 20 more questions, or
    leave the default sample setup.xml for you to edit by hand.
    ERDDAP will NOT start until the sample values are replaced either way.
EOF
    case "${FILL_SETUP_XML:-}" in
        [Yy]*) ;;
        [Nn]*) DO_SETUP_XML=0 ;;
        *)     confirm "Fill in setup.xml from your answers?" y || DO_SETUP_XML=0 ;;
    esac
fi

if [[ $DO_SETUP_XML -eq 1 ]]; then
    echo
    info "--- setup.xml: server URLs ---"
    ask ERDDAP_baseUrl      "baseUrl"      "$DEF_BASEURL"
    ask ERDDAP_baseHttpsUrl "baseHttpsUrl (blank if no https)" "$DEF_HTTPSURL"
    info "--- setup.xml: administrator contact (shown publicly in metadata) ---"
    ask_required ERDDAP_adminIndividualName "Your name"                "Your Name"
    ask ERDDAP_adminPosition "Your position"            "ERDDAP administrator"
    ask_required ERDDAP_adminEmail   "Your email"               "your.email@example.org"
    ask_required ERDDAP_adminPhone   "Phone"                    "+1 999-999-9999"
    ask_required ERDDAP_adminInstitution "Institution"              "Your Institution"
    ask_required ERDDAP_adminInstitutionUrl "Institution URL"          "https://www.example.org"
    ask_required ERDDAP_adminAddress "Street address"           "123 Main St."
    ask_required ERDDAP_adminCity    "City"                     "Some Town"
    ask_required ERDDAP_adminStateOrProvince "State / province"         "CA"
    ask_required ERDDAP_adminPostalCode "Postal code"              "99999"
    ask ERDDAP_adminCountry "Country"                  "USA"
    info "--- setup.xml: email (status reports, errors, subscriptions) ---"
    ask ERDDAP_emailEverythingTo     "Send ALL reports and errors to" "$ERDDAP_adminEmail"
    ask ERDDAP_emailDailyReportsTo   "Send daily reports to (blank = none)" "$ERDDAP_adminEmail"
    info "Leave the SMTP host blank to turn ERDDAP email off for now (you can set it later)."
    info "Note: GCP blocks outbound port 25; use 587 (e.g. smtp.gmail.com) or a relay service."
    ask ERDDAP_emailSmtpHost "SMTP host" ""
    if [[ -n "$ERDDAP_emailSmtpHost" ]]; then
        ask ERDDAP_emailSmtpPort     "SMTP port"                "587"
        ask ERDDAP_emailFromAddress  "From address"             "$ERDDAP_adminEmail"
        ask ERDDAP_emailUserName     "SMTP user name"           "$ERDDAP_emailFromAddress"
        ask ERDDAP_emailPassword     "SMTP password (stored in setup.xml, readable only by ${TOMCAT_USER})" "" secret
        DEF_PROPS=""; [[ "$ERDDAP_emailSmtpPort" == 587 ]] && DEF_PROPS="mail.smtp.starttls.enable|true"
        ask ERDDAP_emailProperties   "Extra mail properties (prop|value|...)" "$DEF_PROPS"
    else
        ERDDAP_emailSmtpPort=""; ERDDAP_emailFromAddress="${ERDDAP_adminEmail}"
        ERDDAP_emailUserName=""; ERDDAP_emailPassword=""; ERDDAP_emailProperties=""
    fi
    ERDDAP_bigParentDirectory="$BIG_PARENT_DIR"
    ERDDAP_fontFamily="${ERDDAP_fontFamily:-DejaVu Sans}"
    ERDDAP_flagKeyKey="${ERDDAP_flagKeyKey:-$(cat /proc/sys/kernel/random/uuid)}"
fi

# ----------------------------------------------------------------------------
# Step 3: tomcat user
# ----------------------------------------------------------------------------
log "Step 3: Creating the '${TOMCAT_USER}' system user"
if id "$TOMCAT_USER" &>/dev/null; then
    info "user ${TOMCAT_USER} already exists"
else
    NOLOGIN=$(command -v nologin || echo /bin/false)
    useradd --system --user-group --no-create-home --home-dir "$TOMCAT_DIR" \
        --shell "$NOLOGIN" "$TOMCAT_USER"
    info "created user ${TOMCAT_USER}"
fi

# Stop a running ERDDAP before swapping files underneath it
if [[ -d /run/systemd/system ]] && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    log "Stopping the running ${SERVICE_NAME} service for the upgrade"
    systemctl stop "$SERVICE_NAME"
fi

# ----------------------------------------------------------------------------
# Step 4: Java (latest Temurin JDK ${JAVA_MAJOR}, checksum verified)
# ----------------------------------------------------------------------------
log "Step 4: Installing the latest Temurin Java ${JAVA_MAJOR} JDK"
ADOPTIUM_API="https://api.adoptium.net/v3/assets/latest/${JAVA_MAJOR}/hotspot?architecture=${ARCH}&image_type=jdk&os=linux&vendor=eclipse"
curl -fsSL "$ADOPTIUM_API" -o "$WORK/java.json" || die "cannot reach the Adoptium API"
read -r JAVA_URL JAVA_SHA JAVA_REL < <(python3 -c '
import json,sys
a=json.load(open(sys.argv[1]))[0]
p=a["binary"]["package"]
print(p["link"], p["checksum"], a["release_name"])' "$WORK/java.json")
info "latest release: ${JAVA_REL}"
download "$JAVA_URL" "$WORK/java.tar.gz"
echo "${JAVA_SHA}  $WORK/java.tar.gz" | sha256sum -c --quiet - || die "Java checksum mismatch"
JAVA_TOP=$(first_dir_in_tar "$WORK/java.tar.gz")
if [[ -d "${INSTALL_DIR}/${JAVA_TOP}" ]]; then
    info "${INSTALL_DIR}/${JAVA_TOP} already present"
else
    tar -xzf "$WORK/java.tar.gz" -C "$INSTALL_DIR"
fi
ln -sfn "${INSTALL_DIR}/${JAVA_TOP}" "$JAVA_DIR"
"$JAVA_DIR/bin/java" -version 2>&1 | head -1 | sed 's/^/    /'

# ----------------------------------------------------------------------------
# Step 5: Tomcat (latest ${TOMCAT_MAJOR}.x, checksum verified)
# ----------------------------------------------------------------------------
log "Step 5: Installing the latest Apache Tomcat ${TOMCAT_MAJOR}"
TOMCAT_BASE="https://dlcdn.apache.org/tomcat/tomcat-${TOMCAT_MAJOR}"
TOMCAT_VERSION=$(curl -fsSL "${TOMCAT_BASE}/" | grep -oE "v${TOMCAT_MAJOR}\.[0-9]+\.[0-9]+/" \
                 | tr -d 'v/' | sort -V | tail -1) || true
[[ -n "$TOMCAT_VERSION" ]] || die "could not determine the latest Tomcat ${TOMCAT_MAJOR} version from ${TOMCAT_BASE}/"
info "latest release: ${TOMCAT_VERSION}"
TOMCAT_TGZ="apache-tomcat-${TOMCAT_VERSION}.tar.gz"
download "${TOMCAT_BASE}/v${TOMCAT_VERSION}/bin/${TOMCAT_TGZ}"        "$WORK/${TOMCAT_TGZ}"
download "${TOMCAT_BASE}/v${TOMCAT_VERSION}/bin/${TOMCAT_TGZ}.sha512" "$WORK/${TOMCAT_TGZ}.sha512"
( cd "$WORK" && echo "$(awk '{print $1}' "${TOMCAT_TGZ}.sha512")  ${TOMCAT_TGZ}" | sha512sum -c --quiet - ) \
    || die "Tomcat checksum mismatch"

TOMCAT_REAL="${INSTALL_DIR}/apache-tomcat-${TOMCAT_VERSION}"
OLD_TOMCAT=""
[[ -L "$TOMCAT_DIR" ]] && OLD_TOMCAT=$(readlink -f "$TOMCAT_DIR")
if [[ -d "$TOMCAT_REAL" ]]; then
    info "${TOMCAT_REAL} already present (re-using it)"
else
    tar -xzf "$WORK/${TOMCAT_TGZ}" -C "$INSTALL_DIR"
    # Remove Tomcat's sample/admin apps: not needed and a security risk
    rm -rf "${TOMCAT_REAL}/webapps/"{docs,examples,manager,host-manager,ROOT}
    # Send visitors of http(s)://host/ to /erddap
    mkdir -p "${TOMCAT_REAL}/webapps/ROOT"
    echo '<% response.sendRedirect("/erddap/index.html"); %>' > "${TOMCAT_REAL}/webapps/ROOT/index.jsp"
    # Upgrading?  Carry the ERDDAP content directory over from the old Tomcat
    if [[ -n "$OLD_TOMCAT" && "$OLD_TOMCAT" != "$TOMCAT_REAL" && -d "${OLD_TOMCAT}/content" ]]; then
        info "copying content/ from ${OLD_TOMCAT}"
        cp -a "${OLD_TOMCAT}/content" "${TOMCAT_REAL}/"
    fi
fi
ln -sfn "$TOMCAT_REAL" "$TOMCAT_DIR"
[[ -n "$OLD_TOMCAT" && "$OLD_TOMCAT" != "$TOMCAT_REAL" ]] && \
    info "old Tomcat left at ${OLD_TOMCAT}; delete it once the new one works"

# ----------------------------------------------------------------------------
# Step 6: ERDDAP WAR
# ----------------------------------------------------------------------------
log "Step 6: Installing the ERDDAP WAR (${ERDDAP_TAG})"
if [[ "$ERDDAP_TAG" == latest ]]; then
    GH_API="https://api.github.com/repos/ERDDAP/erddap/releases/latest"
else
    GH_API="https://api.github.com/repos/ERDDAP/erddap/releases/tags/${ERDDAP_TAG}"
fi
curl -fsSL "$GH_API" -o "$WORK/erddap.json" || die "cannot reach ${GH_API} (GitHub rate limit?)"
read -r ERDDAP_TAG_FOUND ERDDAP_WAR_URL < <(python3 -c '
import json,sys,re
r=json.load(open(sys.argv[1]))
wars=[a["browser_download_url"] for a in r.get("assets",[])
      if re.search(r"\.war$", a["name"], re.I)]
print(r.get("tag_name","?"), wars[0] if wars else "")' "$WORK/erddap.json")
[[ -n "$ERDDAP_WAR_URL" ]] || die "no .war file found in ERDDAP release ${ERDDAP_TAG_FOUND}"
info "ERDDAP release: ${ERDDAP_TAG_FOUND}"
download "$ERDDAP_WAR_URL" "$WORK/erddap.war"
unzip -tq "$WORK/erddap.war" >/dev/null || die "downloaded WAR is corrupt"
rm -rf "${TOMCAT_DIR}/webapps/erddap"          # force Tomcat to unpack the new WAR
install -m 0644 "$WORK/erddap.war" "${TOMCAT_DIR}/webapps/erddap.war"

# ----------------------------------------------------------------------------
# Step 7: ERDDAP content (setup.xml, datasets.xml, images) -- never clobbered
# ----------------------------------------------------------------------------
log "Step 7: ERDDAP content directory"
CONTENT="${TOMCAT_DIR}/content/erddap"
if [[ -f "${CONTENT}/setup.xml" ]]; then
    info "${CONTENT}/setup.xml already exists -- keeping existing content"
else
    CONTENT_URL=$(curl -fsSL "https://api.github.com/repos/ERDDAP/erddapContent/releases/latest" \
        | python3 -c 'import json,sys; r=json.load(sys.stdin); print(next(a["browser_download_url"] for a in r["assets"] if a["name"].endswith(".zip")))') \
        || die "could not find the latest erddapContent.zip"
    download "$CONTENT_URL" "$WORK/erddapContent.zip"
    unzip -q "$WORK/erddapContent.zip" -d "$WORK/content_zip"
    SRC=$(find "$WORK/content_zip" -type f -name setup.xml -path '*erddap*' | head -1)
    [[ -n "$SRC" ]] || die "setup.xml not found inside erddapContent.zip"
    mkdir -p "$CONTENT"
    cp -a "$(dirname "$SRC")/." "$CONTENT/"
    info "installed default content to ${CONTENT}"
fi

# ----------------------------------------------------------------------------
# Step 8: First-pass setup.xml
# ----------------------------------------------------------------------------
if [[ $DO_SETUP_XML -eq 1 ]]; then
    log "Step 8: Writing your answers into setup.xml"
    WRITE_SETUP=1
    if ! grep -q 'CHANGE THIS TO YOUR FAVORITE QUOTE' "${CONTENT}/setup.xml"; then
        warn "${CONTENT}/setup.xml looks already customized."
        confirm "Overwrite those settings with your answers? (a backup is kept)" n || WRITE_SETUP=0
    fi
    if [[ $WRITE_SETUP -eq 1 ]]; then
        cp -p "${CONTENT}/setup.xml" "${CONTENT}/setup.xml.$(date +%Y%m%d%H%M%S).bak"
        # Hand each value to Python through the environment (no quoting problems)
        SETUP_ENV=()
        for tag in bigParentDirectory baseUrl baseHttpsUrl \
                   emailEverythingTo emailDailyReportsTo emailFromAddress emailUserName \
                   emailPassword emailProperties emailSmtpHost emailSmtpPort \
                   adminInstitution adminInstitutionUrl adminIndividualName adminPosition \
                   adminPhone adminAddress adminCity adminStateOrProvince adminPostalCode \
                   adminCountry adminEmail fontFamily flagKeyKey; do
            v="ERDDAP_${tag}"
            SETUP_ENV+=("SETUPXML_${tag}=${!v-}")
        done
        env "${SETUP_ENV[@]}" python3 - "${CONTENT}/setup.xml" <<'PY'
import os, re, sys
from xml.sax.saxutils import escape
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
# Split so that XML comments are separate pieces; only edit the non-comment pieces
parts = re.split(r"(<!--.*?-->)", text, flags=re.S)

def set_tag(tag, value):
    pat = re.compile(r"<%s>.*?</%s>" % (tag, tag), re.S)
    new = "<%s>%s</%s>" % (tag, escape(value), tag)
    for i, p in enumerate(parts):
        if not p.startswith("<!--") and pat.search(p):
            parts[i] = pat.sub(lambda m: new, p, count=1)
            return
    # Tag only exists commented out (e.g. emailDailyReportsTo): add it at the end
    for i in range(len(parts) - 1, -1, -1):
        if "</erddapSetup>" in parts[i] and not parts[i].startswith("<!--"):
            parts[i] = parts[i].replace("</erddapSetup>", new + "\n\n</erddapSetup>", 1)
            return
    print("    WARNING: could not set <%s>" % tag)

for key, value in sorted(os.environ.items()):
    if key.startswith("SETUPXML_"):
        set_tag(key[len("SETUPXML_"):], value)
open(path, "w", encoding="utf-8").write("".join(parts))
print("    setup.xml updated")
PY
    fi
else
    log "Step 8: Leaving setup.xml for you to edit by hand"
fi
# Is setup.xml still the untouched sample?  Then ERDDAP cannot start yet.
SETUP_IS_SAMPLE=0
grep -q '<adminInstitution>Your Institution</adminInstitution>' "${CONTENT}/setup.xml" && SETUP_IS_SAMPLE=1

# ----------------------------------------------------------------------------
# Step 9: bigParentDirectory
# ----------------------------------------------------------------------------
log "Step 9: Creating bigParentDirectory ${BIG_PARENT_DIR}"
mkdir -p "$BIG_PARENT_DIR"
chown -R "${TOMCAT_USER}:${TOMCAT_USER}" "$BIG_PARENT_DIR"
chmod -R u+rwX,g+rwX,o-rwx "$BIG_PARENT_DIR"

# ----------------------------------------------------------------------------
# Step 10: Tomcat configuration
# ----------------------------------------------------------------------------
log "Step 10: Configuring Tomcat (setenv.sh, server.xml, context.xml)"

cat > "${TOMCAT_DIR}/bin/setenv.sh" <<EOF
# Written by erddap_setup.sh -- Tomcat environment for ERDDAP
umask 0007
export JAVA_HOME=${JAVA_DIR}
export CATALINA_HOME=${TOMCAT_DIR}
export TOMCAT_HOME=${TOMCAT_DIR}
# Heap: keep -Xms equal to -Xmx and at most ~1/2 of physical memory (ERDDAP docs)
export JAVA_OPTS="-server -Djava.awt.headless=true -Xms${ERDDAP_MEMORY_MB}M -Xmx${ERDDAP_MEMORY_MB}M -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=${BIG_PARENT_DIR}"
# Secrets may also be supplied here instead of in setup.xml, e.g.
# export ERDDAP_emailPassword='...'
EOF

# Who may send X-Forwarded-* headers that Tomcat will trust
PROXIES='127\.\d{1,3}\.\d{1,3}\.\d{1,3}|10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.\d{1,3}\.\d{1,3}|0:0:0:0:0:0:0:1|::1'
LISTEN_ADDR="0.0.0.0"
case $DEPLOY_MODE in
    2) LISTEN_ADDR="127.0.0.1" ;;   # only the local proxy talks to Tomcat
    3) PROXIES="${PROXIES}|35\.191\.\d{1,3}\.\d{1,3}|130\.211\.[0-3]\.\d{1,3}" ;;  # GCP LB / health checks
esac

[[ -f "${TOMCAT_DIR}/conf/server.xml.orig" ]] || cp -p "${TOMCAT_DIR}/conf/server.xml" "${TOMCAT_DIR}/conf/server.xml.orig"
cat > "${TOMCAT_DIR}/conf/server.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!-- Written by erddap_setup.sh. Tomcat's original is server.xml.orig -->
<Server port="8005" address="127.0.0.1" shutdown="SHUTDOWN">
  <Listener className="org.apache.catalina.startup.VersionLoggerListener" />
  <Listener className="org.apache.catalina.core.JreMemoryLeakPreventionListener" />
  <Listener className="org.apache.catalina.mbeans.GlobalResourcesLifecycleListener" />
  <Listener className="org.apache.catalina.core.ThreadLocalLeakPreventionListener" />

  <Service name="Catalina">
    <!-- connectionTimeout and relaxedQueryChars as recommended for ERDDAP -->
    <Connector port="8080" address="${LISTEN_ADDR}" protocol="HTTP/1.1"
               server="Apache"
               maxThreads="300"
               connectionTimeout="300000"
               maxParameterCount="1000"
               relaxedQueryChars="[]|:&quot;&lt;&gt;" />

    <Engine name="Catalina" defaultHost="localhost">
      <Host name="localhost" appBase="webapps" unpackWARs="true" autoDeploy="false">
        <Valve className="org.apache.catalina.valves.AccessLogValve" directory="logs"
               prefix="localhost_access_log" suffix=".txt"
               pattern="%a %l %u %t &quot;%r&quot; %s %b %D" />
        <!-- hide the Tomcat version on error pages -->
        <Valve className="org.apache.catalina.valves.ErrorReportValve"
               showReport="false" showServerInfo="false" />
        <!-- honour X-Forwarded-For / X-Forwarded-Proto from a trusted proxy or load balancer -->
        <Valve className="org.apache.catalina.valves.RemoteIpValve"
               internalProxies="${PROXIES}"
               remoteIpHeader="X-Forwarded-For" protocolHeader="X-Forwarded-Proto"
               protocolHeaderHttpsValue="https" />
      </Host>
    </Engine>
  </Service>
</Server>
EOF

CTX="${TOMCAT_DIR}/conf/context.xml"
[[ -f "${CTX}.orig" ]] || cp -p "$CTX" "${CTX}.orig"
if ! grep -q 'cacheMaxSize' "$CTX"; then
    sed -i 's#</Context>#    <Resources cachingAllowed="true" cacheMaxSize="80000" />\n</Context>#' "$CTX"
fi

# ----------------------------------------------------------------------------
# Step 11: Ownership and permissions (ERDDAP docs: tomcat owns, others get nothing)
# ----------------------------------------------------------------------------
log "Step 11: Setting ownership and permissions"
chown -R "${TOMCAT_USER}:${TOMCAT_USER}" "$TOMCAT_REAL"
chmod -R ug+rwX,o-rwx "$TOMCAT_REAL"
chmod 0750 "${TOMCAT_REAL}"/bin/*.sh
chmod 0600 "${CONTENT}/setup.xml"*      # may contain the email password
# Java stays owned by root (world-readable); tomcat only needs to run it

# ----------------------------------------------------------------------------
# Step 12: systemd service
# ----------------------------------------------------------------------------
STARTED=0
SERVICE_MADE=0
if [[ $DO_SERVICE -eq 1 && -d /run/systemd/system ]]; then
    log "Step 12: Creating and starting the '${SERVICE_NAME}' systemd service"
    cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=ERDDAP (Apache Tomcat)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${TOMCAT_USER}
Group=${TOMCAT_USER}
UMask=0007
Environment=CATALINA_PID=${TOMCAT_DIR}/temp/tomcat.pid
ExecStart=${TOMCAT_DIR}/bin/catalina.sh run
SuccessExitStatus=143
TimeoutStopSec=120
Restart=on-failure
RestartSec=30
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    if [[ $SETUP_IS_SAMPLE -eq 1 || ${#MISSING[@]} -gt 0 ]]; then
        # ERDDAP would refuse to start; enable for boot but wait for the edits
        systemctl enable "$SERVICE_NAME"
        info "Service enabled but NOT started: setup.xml still needs editing (see below)."
    else
        systemctl enable --now "$SERVICE_NAME"
        STARTED=1
    fi
    SERVICE_MADE=1
else
    log "Step 12: Not creating a systemd service"
fi

if [[ $STARTED -eq 1 && ${#MISSING[@]} -eq 0 ]]; then
    info "Waiting for ERDDAP to answer on http://localhost:8080/erddap/ (up to 5 minutes)..."
    for _ in $(seq 1 60); do
        if curl -fs -o /dev/null http://localhost:8080/erddap/index.html; then
            info "ERDDAP is up."; break
        fi
        sleep 5
    done
    curl -fs -o /dev/null http://localhost:8080/erddap/index.html || \
        warn "ERDDAP did not answer yet. Check: journalctl -u ${SERVICE_NAME}, ${TOMCAT_DIR}/logs/catalina.out and ${BIG_PARENT_DIR}logs/log.txt"
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
cat <<EOF

=== ERDDAP installation complete ===
  Java:          ${JAVA_DIR} -> ${INSTALL_DIR}/${JAVA_TOP}
  Tomcat:        ${TOMCAT_DIR} -> ${TOMCAT_REAL}
  ERDDAP:        ${ERDDAP_TAG_FOUND}  (${TOMCAT_DIR}/webapps/erddap.war)
  Content:       ${CONTENT}  (setup.xml, datasets.xml)
  Big parent:    ${BIG_PARENT_DIR}  (ERDDAP log: ${BIG_PARENT_DIR}logs/log.txt)
  Heap:          ${ERDDAP_MEMORY_MB} MB
  Service:       $( [[ $SERVICE_MADE -eq 1 ]] && echo "systemctl {start|stop|restart|status} ${SERVICE_NAME}" \
                    || echo "sudo -u ${TOMCAT_USER} ${TOMCAT_DIR}/bin/startup.sh  (shutdown.sh to stop)" )

  Local test:    curl http://localhost:8080/erddap/index.html
  Public URL:    ${ERDDAP_baseUrl:-http://${ERDDAP_HOST}:8080}/erddap/

!!! setup.xml is only a FIRST PASS. Review it by hand before going public:
      sudo -u ${TOMCAT_USER} \${EDITOR:-vi} ${CONTENT}/setup.xml
    then: systemctl restart ${SERVICE_NAME}
    Things to check: baseUrl/baseHttpsUrl, the admin* contact fields, email
    settings, and the optional settings further down the file.
!!! datasets.xml contains only the sample datasets. Add your own, e.g. with
      cd ${TOMCAT_DIR}/webapps/erddap/WEB-INF && sudo -u ${TOMCAT_USER} ./GenerateDatasetsXml.sh
EOF

if [[ $SETUP_IS_SAMPLE -eq 1 ]]; then
    warn "setup.xml is still the default sample, so ERDDAP will NOT start until you"
    warn "edit ${CONTENT}/setup.xml. At least set:"
    warn "  bigParentDirectory = ${BIG_PARENT_DIR}  (already created by this script)"
    warn "  baseUrl, baseHttpsUrl, every admin* field, the email* fields (or leave"
    warn "  emailSmtpHost empty), flagKeyKey (any long random text) and"
    warn "  fontFamily = DejaVu Sans"
    [[ $SERVICE_MADE -eq 1 ]] && warn "then start ERDDAP with: sudo systemctl start ${SERVICE_NAME}"
elif [[ ${#MISSING[@]} -gt 0 ]]; then
    [[ $SERVICE_MADE -eq 1 ]] && warn "After editing setup.xml start ERDDAP with: sudo systemctl start ${SERVICE_NAME}"
    warn "These settings still hold sample values and ERDDAP will NOT start until"
    warn "you replace them: ${MISSING[*]}"
fi

case $DEPLOY_MODE in
  1) cat <<EOF

Port 8080 must be reachable by your users.
EOF
     if [[ $ON_GCE -eq 1 ]]; then cat <<'EOF'
  On GCP, open it with a firewall rule, e.g.
    gcloud compute firewall-rules create allow-erddap-8080 \
        --allow=tcp:8080 --target-tags=erddap --source-ranges=0.0.0.0/0
    gcloud compute instances add-tags <VM_NAME> --tags=erddap --zone=<ZONE>
EOF
     fi
     ;;
  2) cat <<EOF

Tomcat listens on 127.0.0.1:8080 only. Point your HTTPS reverse proxy at it, e.g.
  Caddy  (/etc/caddy/Caddyfile, gets a Let's Encrypt certificate automatically):
      ${ERDDAP_HOST} {
          reverse_proxy 127.0.0.1:8080
      }
  nginx:  proxy_pass http://127.0.0.1:8080;  plus
          proxy_set_header Host \$host;
          proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto \$scheme;
          proxy_read_timeout 600s;
Open ports 80 and 443 (on GCP: the "Allow HTTP/HTTPS traffic" VM options).
EOF
     ;;
  3) cat <<EOF

Configure the load balancer's backend service to send HTTP to this VM on port
8080 with a health check on /erddap/index.html and a backend timeout of
at least 600 s (long ERDDAP requests). On GCP allow health checks with:
    gcloud compute firewall-rules create allow-erddap-lb \\
        --allow=tcp:8080 --target-tags=erddap \\
        --source-ranges=130.211.0.0/22,35.191.0.0/16
EOF
     ;;
esac
