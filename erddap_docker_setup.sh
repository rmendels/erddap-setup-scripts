#!/usr/bin/env bash
#
# erddap_docker_setup.sh -- run the official ERDDAP(TM) Docker image
#                            (erddap/erddap on Docker Hub) on a Linux server or VM
#
# What it does:
#   * installs Docker Engine + the compose plugin if they are missing (asks first)
#   * finds the latest ERDDAP release and pins the matching image tag
#   * asks the questions needed for the ERDDAP_* environment variables that the
#     image uses in place of setup.xml, and writes them to erddap.env
#   * creates a project directory (default /opt/erddap) containing
#       docker-compose.yml   how the container(s) run
#       erddap.env           your ERDDAP settings (mode 600, may hold a password)
#       content/             ERDDAP content dir: datasets.xml (your datasets,
#                            starts with the samples), setup.xml, images/
#       erddapData/          bigParentDirectory: cache, logs, flags
#       data/                put your data files here; seen as /datasets in ERDDAP
#   * optionally adds a Caddy container that gets an HTTPS certificate from
#     Let's Encrypt automatically
#   * starts everything and waits until ERDDAP answers
#
# The container is identical on-prem and on GCP. What differs is around it:
# firewall rules, DNS name / static IP, and who terminates HTTPS (Caddy here,
# your own proxy, or a cloud load balancer). The questions cover those cases.
#
# Re-running the script upgrades to the newest ERDDAP image and keeps your
# settings and data.
#
# Usage:  sudo ./erddap_docker_setup.sh [options]
#   -y, --yes              accept every default, ask nothing
#   --erddap-version TAG   use a specific image tag (e.g. v2.31.4) instead of
#                          the latest release
#   --dir DIR              project directory (default /opt/erddap)
#   --no-start             write the files but do not start the containers
#   -h, --help             show this help
#
# Answers can be given ahead of time as environment variables, e.g.
#   sudo ERDDAP_HOST=erddap.example.org DEPLOY_MODE=2 \
#        ERDDAP_adminEmail=me@example.org ./erddap_docker_setup.sh -y
# Any ERDDAP_<setup.xml tag> variable (ERDDAP_baseUrl, ERDDAP_emailSmtpHost, ...)
# is used as the answer for that setting. Also: ERDDAP_MEMORY_MB, HTTP_PORT.

set -Eeuo pipefail

IMAGE_REPO="erddap/erddap"
ERDDAP_TAG="${ERDDAP_TAG:-latest-release}"
PROJECT_DIR="${PROJECT_DIR:-}"
ASSUME_YES=0
DO_START=1

# ----------------------------------------------------------------------------
# Helpers (same conventions as erddap_setup.sh)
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

ask() {  # ask VAR "Question" "default" [secret]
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

gce_metadata() {
    curl -fs --max-time 2 -H "Metadata-Flavor: Google" \
        "http://metadata.google.internal/computeMetadata/v1/$1" 2>/dev/null
}

# Host ports currently published by this project's own containers. Those are
# fine to "reuse": compose frees them when it recreates the containers.
our_ports() {
    local c
    for c in erddap erddap-caddy; do docker port "$c" 2>/dev/null || true; done \
        | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p' | sort -u | tr '\n' ' '
}

# port_owner PORT -> prints who is listening on that TCP port (empty if free).
# Always succeeds, so it is safe to call under set -e.
port_owner() {
    local p=$1 out=""
    case " $(our_ports)" in *" $p "*) return 0 ;; esac
    if command -v ss >/dev/null; then
        out=$(ss -Hltnp "sport = :${p}" 2>/dev/null) || true
        [[ -z "$out" ]] && return 0
        # e.g. users:(("java",pid=1234,fd=45)) -> "java (pid 1234)"
        out=$(sed -n 's/.*users:(("\([^"]*\)",pid=\([0-9]*\).*/\1 (pid \2)/p' <<<"$out" | head -1) || true
        echo "${out:-an unknown program}"
    else
        (exec 3<>"/dev/tcp/127.0.0.1/${p}") 2>/dev/null && echo "an unknown program"
        return 0
    fi
}

# Stop with clear advice if a port ERDDAP needs is taken (ERROR) or just warn.
check_ports() {  # check_ports die|warn
    local p owner busy=()
    local need=("$HTTP_PORT")
    if [[ $DEPLOY_MODE == 2 ]]; then need+=(80 443); fi
    for p in "${need[@]}"; do
        owner=$(port_owner "$p")
        if [[ -n "$owner" ]]; then
            warn "port ${p} on this machine is already in use by ${owner}"
            busy+=("$p")
        fi
    done
    [[ ${#busy[@]} -eq 0 ]] && return 0
    cat >&2 <<EOF
    ERDDAP cannot start while another program holds port(s) ${busy[*]}. Either:
      * stop that program. If it is java, it is probably a Tomcat/ERDDAP
        installed with erddap_setup.sh:   sudo systemctl disable --now erddap
        If it is docker-proxy, another container has it:   docker ps
        Then start ERDDAP with:   cd ${PROJECT_DIR} && docker compose up -d
      * or re-run this script, answer 'n' to "Keep the existing settings?"
        and choose a free port.
    To see every listening port:   sudo ss -ltnp
EOF
    if [[ $1 == die ]]; then die "port(s) ${busy[*]} already in use"; fi
}

# ----------------------------------------------------------------------------
# Arguments and pre-flight checks
# ----------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case $1 in
        -y|--yes)          ASSUME_YES=1 ;;
        --erddap-version)  ERDDAP_TAG=${2:?--erddap-version needs a tag}; shift ;;
        --dir)             PROJECT_DIR=${2:?--dir needs a directory}; shift ;;
        --no-start)        DO_START=0 ;;
        -h|--help)         usage ;;
        *)                 die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

[[ $EUID -eq 0 ]] || die "please run as root, e.g.:  sudo $0 $*"
[[ "$(uname -s)" == Linux ]] || die "this script is for Linux hosts (on a Mac/Windows desktop use Docker Desktop and docker-compose.yml by hand)"
command -v curl >/dev/null || die "curl is required"

OS_ID=$(. /etc/os-release 2>/dev/null && echo "${ID:-unknown}")
if [[ -z "$PROJECT_DIR" ]]; then
    # Container-Optimized OS (GCP) has a read-only /opt; /var is writable there
    if [[ "$OS_ID" == cos ]]; then PROJECT_DIR=/var/lib/erddap; else PROJECT_DIR=/opt/erddap; fi
fi

echo "=== ERDDAP(TM) Docker setup ==="

# ----------------------------------------------------------------------------
# Step 1: Docker Engine and compose
# ----------------------------------------------------------------------------
log "Step 1: Checking Docker"
if ! command -v docker >/dev/null; then
    warn "Docker is not installed."
    [[ "$OS_ID" == cos ]] && die "Container-Optimized OS should already have Docker"
    if confirm "Install Docker Engine + compose plugin with Docker's official script (https://get.docker.com)?" y; then
        curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
        sh /tmp/get-docker.sh
        rm -f /tmp/get-docker.sh
    else
        die "install Docker (https://docs.docker.com/engine/install/) and re-run"
    fi
fi
if ! docker info >/dev/null 2>&1; then
    command -v systemctl >/dev/null && systemctl enable --now docker 2>/dev/null || true
    docker info >/dev/null 2>&1 || die "the Docker daemon is not running"
fi
COMPOSE=0
if docker compose version >/dev/null 2>&1; then
    COMPOSE=1
    info "$(docker --version); $(docker compose version)"
else
    info "$(docker --version); compose plugin NOT available (will use plain 'docker run')"
fi

# ----------------------------------------------------------------------------
# Step 2: Which image
# ----------------------------------------------------------------------------
log "Step 2: Choosing the ERDDAP image"
if [[ "$ERDDAP_TAG" == latest-release ]]; then
    ERDDAP_TAG=$(curl -fsSL https://api.github.com/repos/ERDDAP/erddap/releases/latest \
                 | grep -m1 '"tag_name"' | cut -d'"' -f4) || true
    if [[ -z "$ERDDAP_TAG" ]]; then
        warn "could not ask GitHub for the latest release; using the 'latest' image tag"
        ERDDAP_TAG=latest
    fi
fi
IMAGE="${IMAGE_REPO}:${ERDDAP_TAG}"
info "pulling ${IMAGE}"
if ! docker pull -q "$IMAGE" >/dev/null; then
    warn "${IMAGE} not found on Docker Hub; falling back to ${IMAGE_REPO}:latest"
    IMAGE="${IMAGE_REPO}:latest"
    docker pull -q "$IMAGE" >/dev/null || die "cannot pull ${IMAGE}"
fi
info "using ${IMAGE}"

# ----------------------------------------------------------------------------
# Step 3: Questions -> erddap.env
# ----------------------------------------------------------------------------
mkdir -p "$PROJECT_DIR"
ENV_FILE="${PROJECT_DIR}/erddap.env"
SETTINGS_FILE="${PROJECT_DIR}/.setup_answers"   # non-secret answers kept for re-runs

REUSE=0
if [[ -f "$ENV_FILE" && -f "$SETTINGS_FILE" ]]; then
    log "Step 3: Found existing settings in ${PROJECT_DIR}"
    if confirm "Keep the existing settings (just upgrade/restart)?" y; then
        REUSE=1
        # shellcheck disable=SC1090
        . "$SETTINGS_FILE"
    fi
fi

if [[ $REUSE -eq 0 ]]; then
    log "Step 3: A few questions (press Enter to accept the [default])"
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
      1) Directly on an HTTP port (testing / internal use)
      2) HTTPS on this machine via a Caddy container (automatic Let's Encrypt
         certificate; needs a DNS name pointing here and ports 80+443 open)
      3) HTTPS handled elsewhere: a cloud load balancer (e.g. GCP) or a
         reverse proxy you already run
EOF
    ask DEPLOY_MODE "Choose 1, 2 or 3" 1
    [[ "$DEPLOY_MODE" =~ ^[123]$ ]] || die "DEPLOY_MODE must be 1, 2 or 3"
    if [[ $DEPLOY_MODE == 2 && $COMPOSE -eq 0 ]]; then
        die "option 2 needs the docker compose plugin"
    fi
    ask ERDDAP_HOST "Public host name users will type (a DNS name is required for option 2)" "$DEFAULT_HOST"
    ask HTTP_PORT "Port on this machine for ERDDAP's HTTP (container port 8080)" "8080"
    # Re-ask while the chosen port is taken (only when someone can answer)
    while [[ $ASSUME_YES -eq 0 ]] && have_tty; do
        [[ "$HTTP_PORT" =~ ^[0-9]+$ ]] || { warn "'${HTTP_PORT}' is not a port number"; unset HTTP_PORT; ask HTTP_PORT "Port" "8080"; continue; }
        PORT_USER=$(port_owner "$HTTP_PORT")
        [[ -z "$PORT_USER" ]] && break
        warn "port ${HTTP_PORT} is already in use by ${PORT_USER}"
        [[ "$PORT_USER" == java* ]] && info "(probably Tomcat/ERDDAP from erddap_setup.sh: sudo systemctl disable --now erddap)"
        NEXT_PORT=$(( HTTP_PORT + 1 ))
        unset HTTP_PORT
        ask HTTP_PORT "Choose another port (or stop that program, then keep this one)" "$NEXT_PORT"
    done

    if [[ $DEPLOY_MODE == 1 ]]; then
        if [[ "$HTTP_PORT" == 80 ]]; then DEF_BASEURL="http://${ERDDAP_HOST}"
        else DEF_BASEURL="http://${ERDDAP_HOST}:${HTTP_PORT}"; fi
        DEF_HTTPSURL=""
    else
        DEF_BASEURL="https://${ERDDAP_HOST}"
        DEF_HTTPSURL="https://${ERDDAP_HOST}"
    fi

    echo
    info "--- server URLs ---"
    ask ERDDAP_baseUrl      "baseUrl"      "$DEF_BASEURL"
    ask ERDDAP_baseHttpsUrl "baseHttpsUrl (blank if no https)" "$DEF_HTTPSURL"
    info "--- administrator contact (shown publicly in metadata) ---"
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
    info "--- email (status reports, errors, subscriptions) ---"
    ask ERDDAP_emailEverythingTo     "Send ALL reports and errors to" "$ERDDAP_adminEmail"
    ask ERDDAP_emailDailyReportsTo   "Send daily reports to (blank = none)" "$ERDDAP_adminEmail"
    info "Leave the SMTP host blank to turn ERDDAP email off for now."
    info "Note: GCP blocks outbound port 25; use 587 (e.g. smtp.gmail.com) or a relay service."
    ask ERDDAP_emailSmtpHost "SMTP host" ""
    if [[ -n "$ERDDAP_emailSmtpHost" ]]; then
        ask ERDDAP_emailSmtpPort     "SMTP port"                "587"
        ask ERDDAP_emailFromAddress  "From address"             "$ERDDAP_adminEmail"
        ask ERDDAP_emailUserName     "SMTP user name"           "$ERDDAP_emailFromAddress"
        ask ERDDAP_emailPassword     "SMTP password (stored in ${ENV_FILE}, root-only)" "" secret
        DEF_PROPS=""; [[ "$ERDDAP_emailSmtpPort" == 587 ]] && DEF_PROPS="mail.smtp.starttls.enable|true"
        ask ERDDAP_emailProperties   "Extra mail properties (prop|value|...)" "$DEF_PROPS"
    else
        ERDDAP_emailSmtpPort=""; ERDDAP_emailFromAddress="${ERDDAP_adminEmail}"
        ERDDAP_emailUserName=""; ERDDAP_emailPassword=""; ERDDAP_emailProperties=""
    fi
    ERDDAP_flagKeyKey="${ERDDAP_flagKeyKey:-$(cat /proc/sys/kernel/random/uuid)}"

    [[ "$ERDDAP_emailPassword" == *"'"* ]] && \
        die "passwords containing a single quote (') are not supported by this script; enter it later in ${ENV_FILE}"

    # --- write erddap.env (single-quoted: read literally by compose AND by bash) ---
    umask 077
    {
        echo "# ERDDAP settings, written by erddap_docker_setup.sh on $(date -u +%FT%TZ)"
        echo "# Each ERDDAP_<name> overrides <name> in setup.xml. Edit, then:"
        echo "#   cd ${PROJECT_DIR} && docker compose up -d   (or re-run the setup script)"
        echo "# Values are in single quotes; do not use a single quote inside a value."
        for name in baseUrl baseHttpsUrl \
                    adminIndividualName adminPosition adminEmail adminPhone \
                    adminInstitution adminInstitutionUrl adminAddress adminCity \
                    adminStateOrProvince adminPostalCode adminCountry \
                    emailEverythingTo emailDailyReportsTo emailFromAddress \
                    emailUserName emailPassword emailProperties emailSmtpHost emailSmtpPort \
                    flagKeyKey; do
            v="ERDDAP_${name}"
            val=${!v-}
            val=${val//\'/’}            # apostrophes in names/addresses -> typographic
            printf "ERDDAP_%s='%s'\n" "$name" "$val"
        done
        echo "ERDDAP_bigParentDirectory='/erddapData/'"
        echo "ERDDAP_MEMORY='${ERDDAP_MEMORY_MB}m'"
    } > "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    umask 022

    # non-secret answers needed to regenerate docker-compose.yml on re-runs
    cat > "$SETTINGS_FILE" <<EOF
DEPLOY_MODE='${DEPLOY_MODE}'
ERDDAP_HOST='${ERDDAP_HOST}'
HTTP_PORT='${HTTP_PORT}'
ERDDAP_MEMORY_MB='${ERDDAP_MEMORY_MB}'
ON_GCE='${ON_GCE}'
ERDDAP_baseUrl='${ERDDAP_baseUrl}'
EOF
fi

# ----------------------------------------------------------------------------
# Step 4: Project directory
# ----------------------------------------------------------------------------
log "Step 4: Preparing ${PROJECT_DIR}"
mkdir -p "${PROJECT_DIR}"/{content,erddapData,data}
if [[ ! -f "${PROJECT_DIR}/content/datasets.xml" ]]; then
    # Seed the content dir (setup.xml, datasets.xml, images/) from the image.
    # setup.xml keeps its sample values: the ERDDAP_* variables in erddap.env
    # override them, so you normally never need to edit it.
    CID=$(docker create "$IMAGE")
    docker cp -q "${CID}:/usr/local/tomcat/content/erddap/." "${PROJECT_DIR}/content/"
    docker rm "$CID" >/dev/null
    info "copied the image's content directory (sample datasets.xml) to ${PROJECT_DIR}/content"
fi
# The container runs ERDDAP as uid/gid 1000 (see the image's entrypoint)
chown -R 1000:1000 "${PROJECT_DIR}/erddapData" "${PROJECT_DIR}/content"
chmod 755 "${PROJECT_DIR}/data"

# Container memory limit = heap + room for Java/Tomcat overhead
MEM_LIMIT_MB=$(( ERDDAP_MEMORY_MB + ERDDAP_MEMORY_MB / 4 + 1024 ))

if [[ $DEPLOY_MODE == 1 ]]; then
    PORT_SPEC="${HTTP_PORT}:8080"
else
    # HTTPS is done by Caddy / a load balancer / your proxy. For a load balancer
    # the port must be reachable from outside; otherwise keep it local-only.
    if [[ $DEPLOY_MODE == 2 ]]; then PORT_SPEC="127.0.0.1:${HTTP_PORT}:8080"
    else PORT_SPEC="${HTTP_PORT}:8080"; fi
fi

# ----------------------------------------------------------------------------
# Step 5: docker-compose.yml
# ----------------------------------------------------------------------------
log "Step 5: Writing docker-compose.yml"
COMPOSE_FILE="${PROJECT_DIR}/docker-compose.yml"
[[ -f "$COMPOSE_FILE" ]] && cp -p "$COMPOSE_FILE" "${COMPOSE_FILE}.$(date +%Y%m%d%H%M%S).bak"
cat > "$COMPOSE_FILE" <<EOF
# Written by erddap_docker_setup.sh -- re-running the script regenerates it
# (the previous copy is kept as a .bak). ERDDAP settings live in erddap.env.
name: erddap
services:
  erddap:
    image: ${IMAGE}
    container_name: erddap
    restart: unless-stopped
    env_file: erddap.env
    ports:
      - "${PORT_SPEC}"
    volumes:
      - ./erddapData:/erddapData          # bigParentDirectory (logs: erddapData/logs/log.txt)
      - ./content:/usr/local/tomcat/content/erddap   # datasets.xml, setup.xml, images/
      - ./data:/datasets:ro               # your data files, as /datasets/... in datasets.xml
    mem_limit: ${MEM_LIMIT_MB}m
    healthcheck:
      test: ["CMD", "curl", "-fs", "http://localhost:8080/erddap/index.html"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 180s
EOF
if [[ $DEPLOY_MODE == 2 ]]; then
    cat >> "$COMPOSE_FILE" <<EOF

  caddy:
    image: caddy:2
    container_name: erddap-caddy
    restart: unless-stopped
    command: caddy reverse-proxy --from ${ERDDAP_HOST} --to erddap:8080
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
    volumes:
      - caddy_data:/data                  # certificates
    depends_on:
      - erddap

volumes:
  caddy_data:
EOF
fi

# ----------------------------------------------------------------------------
# Step 6: Start
# ----------------------------------------------------------------------------
if [[ $DO_START -eq 1 ]]; then
    log "Step 6: Starting ERDDAP"
    check_ports die
    if [[ $COMPOSE -eq 1 ]]; then
        ( cd "$PROJECT_DIR" && docker compose pull -q && docker compose up -d --remove-orphans )
    else
        docker rm -f erddap >/dev/null 2>&1 || true
        docker run -d --name erddap --restart unless-stopped \
            --env-file <(set -a; . "$ENV_FILE"; env | grep '^ERDDAP_') \
            -p "$PORT_SPEC" \
            -v "${PROJECT_DIR}/erddapData:/erddapData" \
            -v "${PROJECT_DIR}/content:/usr/local/tomcat/content/erddap" \
            -v "${PROJECT_DIR}/data:/datasets:ro" \
            --memory "${MEM_LIMIT_MB}m" "$IMAGE" >/dev/null
    fi
    info "Waiting for ERDDAP to answer (up to 5 minutes)..."
    UP=0
    [[ ${#MISSING[@]} -gt 0 ]] && info "(skipped: sample values still present, see below)"
    for _ in $( [[ ${#MISSING[@]} -gt 0 ]] || seq 1 60 ); do
        if docker exec erddap curl -fs -o /dev/null http://localhost:8080/erddap/index.html 2>/dev/null; then
            UP=1; info "ERDDAP is up."; break
        fi
        sleep 5
    done
    [[ $UP -eq 1 ]] || warn "ERDDAP did not answer yet. Check: docker logs erddap  and  ${PROJECT_DIR}/erddapData/logs/log.txt"
else
    log "Step 6: Not starting (--no-start)"
    check_ports warn
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
cat <<EOF

=== ERDDAP Docker setup complete ===
  Image:        ${IMAGE}
  Project dir:  ${PROJECT_DIR}
  Settings:     ${ENV_FILE}   (ERDDAP_* overrides of setup.xml)
  Datasets:     ${PROJECT_DIR}/content/datasets.xml
  Data files:   ${PROJECT_DIR}/data   ->  /datasets inside the container
  ERDDAP log:   ${PROJECT_DIR}/erddapData/logs/log.txt
  Public URL:   ${ERDDAP_baseUrl:-http://${ERDDAP_HOST}:${HTTP_PORT}}/erddap/

Everyday commands (run in ${PROJECT_DIR}):
  docker compose ps | logs -f erddap | restart erddap | down
  Upgrade ERDDAP:  re-run this script (it pins the newest release tag)
  New dataset XML: docker exec -it -u 1000 -w /usr/local/tomcat/webapps/erddap/WEB-INF \\
                       erddap bash ./GenerateDatasetsXml.sh
  Reload a dataset without restarting: touch erddapData/flag/<datasetID>

!!! The settings are only a FIRST PASS. Review ${ENV_FILE} by hand
    (any setup.xml setting can be added there as ERDDAP_<name>=...), then
    run: cd ${PROJECT_DIR} && docker compose up -d
!!! datasets.xml contains only the sample datasets; add your own.
EOF

if [[ ${#MISSING[@]} -gt 0 ]]; then
    warn "These settings still hold sample values and ERDDAP will NOT start until"
    warn "you replace them: ${MISSING[*]}"
fi

case $DEPLOY_MODE in
  1) [[ "${ON_GCE:-0}" == 1 ]] && cat <<EOF

On GCP, open port ${HTTP_PORT} with a firewall rule, e.g.
    gcloud compute firewall-rules create allow-erddap-${HTTP_PORT} \\
        --allow=tcp:${HTTP_PORT} --target-tags=erddap --source-ranges=0.0.0.0/0
    gcloud compute instances add-tags <VM_NAME> --tags=erddap --zone=<ZONE>
EOF
     ;;
  2) cat <<EOF

Caddy will fetch a certificate for ${ERDDAP_HOST} once DNS points at this
machine and ports 80 and 443 are open (on GCP: tick "Allow HTTP/HTTPS
traffic" on the VM, and reserve a static external IP).
Check progress with: docker logs erddap-caddy
EOF
     ;;
  3) cat <<EOF

Point your load balancer / proxy at this machine, port ${HTTP_PORT}, plain HTTP.
Use /erddap/index.html as the health check and a timeout of at least 600 s.
On GCP allow the load balancer and its health checks with:
    gcloud compute firewall-rules create allow-erddap-lb \\
        --allow=tcp:${HTTP_PORT} --target-tags=erddap \\
        --source-ranges=130.211.0.0/22,35.191.0.0/16
EOF
     ;;
esac
exit 0
