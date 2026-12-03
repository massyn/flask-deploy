#!/usr/bin/env bash
# deploy.sh — self-contained Flask/Gunicorn/Nginx deployment
# Ubuntu/Debian and Amazon Linux 2023. Idempotent — safe to re-run against the same slug.
set -eo pipefail

# ============================================================
# Argument parsing
# ============================================================

SLUG=""
DOMAIN=""
REPO=""
SOURCE=""
PASS=""
CLOUDFLARE=false
DRY_RUN=false
SSL=false
ENV_FILE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") --slug <slug> --domain <domain> (--source <archive> | --repo <url>) [options]

Required:
  --slug      App identifier (used for all directory and service naming)
  --domain    Nginx server_name value(s), space-separated

App code (exactly one):
  --source    Path to a .tar.gz of the app (e.g. from git archive); deleted once unpacked
  --repo      Git repository URL to clone

Optional:
  --password    Enable HTTP basic auth (username: admin, password: <value>)
  --cloudflare  Block non-Cloudflare traffic using live IP ranges
  --ssl         Enable HTTPS — uses /data/<slug>/public.pem and /data/<slug>/private.pem (auto-generated if absent)
  --env         Path to a .env file; moved (not copied) into the app directory
  --dry-run     Validate the repository only; no server changes

EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --slug)       SLUG="$2";       shift 2 ;;
        --domain)     DOMAIN="$2";     shift 2 ;;
        --repo)       REPO="$2";       shift 2 ;;
        --source)     SOURCE="$2";     shift 2 ;;
        --password)   PASS="$2";       shift 2 ;;
        --cloudflare) CLOUDFLARE=true; shift ;;
        --ssl)        SSL=true;        shift ;;
        --env)        ENV_FILE="$2";   shift 2 ;;
        --dry-run)    DRY_RUN=true;    shift ;;
        -h|--help)    usage ;;
        *) echo "Unknown option: $1"; usage ;;
    esac
done

[[ -z "$SLUG"   ]] && { echo "Error: --slug is required";   usage; }
[[ -z "$DOMAIN" ]] && { echo "Error: --domain is required"; usage; }
[[ -z "$REPO" && -z "$SOURCE" || -n "$REPO" && -n "$SOURCE" ]] && { echo "Error: pass exactly one of --source or --repo"; usage; }
[[ -n "$SOURCE" && ! -f "$SOURCE" ]] && { echo "Error: --source archive not found: ${SOURCE}"; exit 1; }
[[ -n "$ENV_FILE" && ! -f "$ENV_FILE" ]] && { echo "Error: --env file not found: ${ENV_FILE}"; exit 1; }

APP_DIR="/opt/${SLUG}"
DATA_DIR="/data/${SLUG}"
LOG_DIR="/var/log/${SLUG}"
VENV="${APP_DIR}/.venv"

# ============================================================
# Dry-run mode — validate repo, no server changes
# ============================================================

if [[ "$DRY_RUN" == "true" ]]; then
    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT

    if [[ -n "$SOURCE" ]]; then
        echo "Unpacking ${SOURCE} for validation..."
        if ! tar -xzf "$SOURCE" -C "$TMP"; then
            echo "[✗] Failed to unpack archive: ${SOURCE}"
            exit 1
        fi
    else
        echo "Cloning ${REPO} for validation..."
        if ! git clone --quiet "$REPO" "$TMP" 2>/dev/null; then
            echo "[✗] Failed to clone repository: ${REPO}"
            echo "    If this is a private repo, check GitHub → Settings → Actions → General"
            echo "    Workflow permissions must be 'Read and write permissions' or at minimum 'Read repository contents'."
            exit 1
        fi
    fi

    FAIL=false

    if [[ -f "${TMP}/run.py" ]]; then
        echo "[✓] run.py found"
    else
        echo "[✗] run.py missing"
        FAIL=true
    fi

    if [[ -f "${TMP}/requirements.txt" ]]; then
        echo "[✓] requirements.txt found"
    else
        echo "[✗] requirements.txt missing"
        FAIL=true
    fi

    if [[ -f "${TMP}/requirements.txt" ]] && grep -qi "^gunicorn" "${TMP}/requirements.txt"; then
        echo "[✓] gunicorn in requirements.txt"
    else
        echo "[✗] gunicorn not found in requirements.txt"
        FAIL=true
    fi

    if [[ -f "${TMP}/run.py" ]] && grep -qE "(^|\s)app\s*=\s*Flask" "${TMP}/run.py"; then
        echo "[✓] app object found in run.py"
    else
        echo "[✗] app object not found in run.py"
        FAIL=true
    fi

    if [[ ! -f "${TMP}/.env" ]]; then
        echo "[!] .env missing"
    else
        DB=$(grep -i "^DATABASE_URL" "${TMP}/.env" | cut -d= -f2- || true)
        if [[ -n "$DB" && "$DB" != *"/data/${SLUG}/"* ]]; then
            echo "[!] DATABASE_URL not pointing to /data/${SLUG}/ — if your db gets hosed on redeploy, you had fair warning"
        fi
    fi

    if [[ "$SSL" == "true" ]]; then
        if [[ -f "/data/${SLUG}/public.pem" && -f "/data/${SLUG}/private.pem" ]]; then
            echo "[✓] /data/${SLUG}/public.pem found"
            echo "[✓] /data/${SLUG}/private.pem found"
        else
            echo "[!] SSL certs missing — would auto-generate self-signed cert at:"
            echo "    /data/${SLUG}/public.pem"
            echo "    /data/${SLUG}/private.pem"
            echo "    Replace with a real cert (Let's Encrypt / Cloudflare origin) before going to production."
        fi
    fi

    if [[ -n "$ENV_FILE" ]]; then
        echo "[i] --env specified: ${ENV_FILE} would be moved to ${APP_DIR}/.env (skipped in dry-run)"
    fi

    if [[ "$FAIL" == "true" ]]; then
        exit 1
    fi

    echo "[✓] All checks passed"
    exit 0
fi

# ============================================================
# Prerequisites
# ============================================================

# Everything that differs between operating systems is set here; the rest of
# the script only uses these values.
[[ -f /etc/os-release ]] || { echo "Error: /etc/os-release not found — cannot detect the OS."; exit 1; }
. /etc/os-release

case " ${ID} ${ID_LIKE:-} " in
    *" debian "*|*" ubuntu "*)
        PKG_INSTALL="apt-get install -y -q"
        PYTHON=python3
        # Debian splits venv support out of python3; installed only if ensurepip is missing.
        PYTHON_PKGS="python$(python3 -c 'import sys; print("{}.{}".format(*sys.version_info[:2]))')-venv"
        HTPASSWD_PKG=apache2-utils
        SVC_USER=www-data
        NGINX_CONF_DIR=/etc/nginx/sites-available
        NGINX_ENABLED_DIR=/etc/nginx/sites-enabled
        ;;
    *" amzn "*)
        [[ "${VERSION_ID}" == "2023" ]] || { echo "Error: Amazon Linux ${VERSION_ID} is not supported — Amazon Linux 2023 required."; exit 1; }
        PKG_INSTALL="dnf install -y -q"
        # The system python3 on AL2023 is 3.9; apps need a newer one alongside it.
        PYTHON=python3.12
        PYTHON_PKGS="python3.12 python3.12-pip"
        HTPASSWD_PKG=httpd-tools
        SVC_USER=nginx
        # AL2023's nginx.conf includes conf.d/*.conf directly; there is no sites-enabled.
        NGINX_CONF_DIR=/etc/nginx/conf.d
        NGINX_ENABLED_DIR=""
        ;;
    *)
        echo "Error: unsupported OS '${PRETTY_NAME:-$ID}' — Ubuntu/Debian or Amazon Linux 2023 required."
        exit 1
        ;;
esac

SLUG_CONF="${NGINX_CONF_DIR}/${SLUG}.conf"

if ! command -v nginx &>/dev/null; then
    echo "Installing nginx..."
    sudo $PKG_INSTALL nginx
fi
sudo systemctl enable nginx
sudo systemctl start nginx 2>/dev/null || true

if ! command -v "$PYTHON" &>/dev/null || ! "$PYTHON" -c "import ensurepip" 2>/dev/null; then
    echo "Installing ${PYTHON_PKGS}..."
    sudo $PKG_INSTALL $PYTHON_PKGS
fi

if [[ -n "$PASS" ]] && ! command -v htpasswd &>/dev/null; then
    echo "Installing ${HTPASSWD_PKG}..."
    sudo $PKG_INSTALL "$HTPASSWD_PKG"
fi

# ============================================================
# Port assignment
# ============================================================

PORT=""

# Reuse the existing port for this slug if already deployed
if [[ -f "$SLUG_CONF" ]]; then
    PORT=$(grep -oP 'proxy_pass\s+http://127\.0\.0\.1:\K[0-9]+' "$SLUG_CONF" 2>/dev/null | head -1 || true)
fi

# Assign a new port by finding the highest already in use
if [[ -z "$PORT" ]]; then
    HIGHEST=4999
    while IFS= read -r -d '' conf; do
        p=$(grep -oP 'proxy_pass\s+http://127\.0\.0\.1:\K[0-9]+' "$conf" 2>/dev/null | head -1 || true)
        if [[ -n "$p" ]] && (( p > HIGHEST )); then
            HIGHEST=$p
        fi
    done < <(find "$NGINX_CONF_DIR" -name '*.conf' -print0 2>/dev/null)
    PORT=$(( HIGHEST + 1 ))
fi

echo "Port: ${PORT} (internal, localhost only)"

# ============================================================
# Directories
# ============================================================

sudo mkdir -p "$DATA_DIR" "$LOG_DIR"
sudo chown -R "${SVC_USER}:${SVC_USER}" "$DATA_DIR" "$LOG_DIR"

# ============================================================
# App code: unpack --source, or git clone / pull --repo
# ============================================================

if [[ -n "$SOURCE" ]]; then
    echo "Unpacking ${SOURCE}..."
    STAGE=$(mktemp -d)
    if ! tar -xzf "$SOURCE" -C "$STAGE"; then
        rm -rf "$STAGE"
        echo "[✗] Failed to unpack archive: ${SOURCE}"
        exit 1
    fi
    sudo mkdir -p "$APP_DIR"
    # Replace the app files but keep .venv and .env (this also clears out an earlier git clone).
    sudo find "$APP_DIR" -mindepth 1 -maxdepth 1 ! -name .venv ! -name .env -exec rm -rf {} +
    sudo cp -a "${STAGE}/." "${APP_DIR}/"
    rm -rf "$STAGE"
    sudo rm -f "$SOURCE"
elif [[ -d "${APP_DIR}/.git" ]]; then
    echo "Pulling latest changes..."
    # Fetch from --repo, not the clone's saved origin, so a rotated token takes effect.
    if ! sudo git -c safe.directory="$APP_DIR" -C "$APP_DIR" fetch --quiet "$REPO"; then
        echo "[✗] Failed to fetch from repository"
        echo "    If this is a private repo, check the token in --repo is valid and can read the repository."
        exit 1
    fi
    sudo git -c safe.directory="$APP_DIR" -C "$APP_DIR" reset --hard FETCH_HEAD
else
    [[ -d "$APP_DIR" ]] && sudo rm -rf "$APP_DIR"
    echo "Cloning repository..."
    if ! sudo git clone --quiet "$REPO" "$APP_DIR"; then
        echo "[✗] Failed to clone repository: ${REPO}"
        echo "    If this is a private repo, check GitHub → Settings → Actions → General"
        echo "    Workflow permissions must be 'Read and write permissions' or at minimum 'Read repository contents'."
        exit 1
    fi
fi

# ============================================================
# .env injection
# ============================================================

if [[ -n "$ENV_FILE" ]]; then
    sudo mv "$ENV_FILE" "${APP_DIR}/.env"
    sudo chmod 600 "${APP_DIR}/.env"
    echo ".env injected (source deleted): ${ENV_FILE}"
fi

# ============================================================
# Python venv and dependencies
# ============================================================

# Apps deployed before the move to .venv/ still hold venv/; drop it, the environment is rebuilt below.
[[ -d "${APP_DIR}/venv" ]] && sudo rm -rf "${APP_DIR}/venv"

if [[ ! -f "${VENV}/bin/pip" ]]; then
    [[ -d "$VENV" ]] && sudo rm -rf "$VENV"
    sudo "$PYTHON" -m venv "$VENV"
fi

sudo "${VENV}/bin/pip" install --quiet --upgrade pip
sudo "${VENV}/bin/pip" install --quiet -r "${APP_DIR}/requirements.txt"

# Allow the service user to read and execute the app directory
sudo chown -R "${SVC_USER}:${SVC_USER}" "$APP_DIR"

# ============================================================
# HTTP basic auth
# ============================================================

if [[ -n "$PASS" ]]; then
    sudo mkdir -p /etc/nginx/.htpasswd
    printf '%s' "$PASS" | sudo htpasswd -ci /etc/nginx/.htpasswd/"${SLUG}" admin
fi

# ============================================================
# Cloudflare IP allowlist
# ============================================================

CF_CONF=/etc/nginx/cloudflare-allow.conf

if [[ "$CLOUDFLARE" == "true" ]]; then
    {
        echo "# Cloudflare IPs — generated $(date -u)"
        curl -sf https://www.cloudflare.com/ips-v4 | sed 's/^/allow /; s/$/;/'
        curl -sf https://www.cloudflare.com/ips-v6 | sed 's/^/allow /; s/$/;/'
        echo "deny all;"
    } | sudo tee "$CF_CONF" > /dev/null
    echo "Cloudflare IP allowlist updated."
fi

# ============================================================
# Gunicorn config
# ============================================================

sudo tee "${APP_DIR}/gunicorn_config.py" > /dev/null <<GUNICORN_CFG
import sys
import os

sys.path.insert(0, os.path.dirname(__file__))

wsgi_app = "run:app"
bind = "127.0.0.1:${PORT}"
workers = 3
worker_class = "sync"
max_requests = 1000
max_requests_jitter = 50
timeout = 30
keepalive = 2
proc_name = "${SLUG}"
daemon = False
preload_app = True
accesslog = "-"
errorlog = "-"
loglevel = "info"
GUNICORN_CFG

# ============================================================
# Systemd service
# ============================================================

sudo tee "/etc/systemd/system/${SLUG}.service" > /dev/null <<SYSTEMD_UNIT
[Unit]
Description=Gunicorn — ${SLUG}
After=network.target

[Service]
User=${SVC_USER}
WorkingDirectory=${APP_DIR}
Environment=PATH=${VENV}/bin
ExecStart=${VENV}/bin/gunicorn -c gunicorn_config.py run:app
Restart=always
RestartSec=5
StandardOutput=append:${LOG_DIR}/access.log
StandardError=append:${LOG_DIR}/error.log

[Install]
WantedBy=multi-user.target
SYSTEMD_UNIT

# ============================================================
# Nginx config
# ============================================================

if [[ "$SSL" == "true" ]]; then
    CERT="/data/${SLUG}/public.pem"
    KEY="/data/${SLUG}/private.pem"
    if [[ ! -f "$CERT" || ! -f "$KEY" ]]; then
        echo "[!] SSL certs not found — generating self-signed certificate..."
        sudo openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
            -keyout "$KEY" \
            -out "$CERT" \
            -subj "/CN=localhost" 2>/dev/null
        sudo chown "${SVC_USER}:${SVC_USER}" "$CERT" "$KEY"
        sudo chmod 640 "$KEY"
        echo "[!] WARNING: Self-signed certificate generated."
        echo "    Replace /data/${SLUG}/public.pem and /data/${SLUG}/private.pem"
        echo "    with a real certificate (Let's Encrypt / Cloudflare origin cert) before going to production."
    fi
fi

AUTH_DIRECTIVES=""
if [[ -n "$PASS" ]]; then
    AUTH_DIRECTIVES="
        auth_basic \"Restricted\";
        auth_basic_user_file /etc/nginx/.htpasswd/${SLUG};"
fi

CF_DIRECTIVE=""
if [[ "$CLOUDFLARE" == "true" ]]; then
    CF_DIRECTIVE="
        include ${CF_CONF};"
fi

if [[ "$SSL" == "true" ]]; then
    sudo tee "$SLUG_CONF" > /dev/null <<NGINX_CONF
server {
    listen 80;
    server_name ${DOMAIN};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    server_name ${DOMAIN};
    ssl_certificate     /data/${SLUG}/public.pem;
    ssl_certificate_key /data/${SLUG}/private.pem;

    access_log ${LOG_DIR}/nginx.access.log;
    error_log  ${LOG_DIR}/nginx.error.log;

    location / {${CF_DIRECTIVE}${AUTH_DIRECTIVES}
        client_max_body_size 32m;
        proxy_pass         http://127.0.0.1:${PORT};
        proxy_set_header   Host              \$host;
        proxy_set_header   X-Real-IP         \$remote_addr;
        proxy_set_header   X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header   X-Forwarded-Proto \$scheme;
    }
}
NGINX_CONF
else
    sudo tee "$SLUG_CONF" > /dev/null <<NGINX_CONF
server {
    listen 80;
    server_name ${DOMAIN};

    access_log ${LOG_DIR}/nginx.access.log;
    error_log  ${LOG_DIR}/nginx.error.log;

    location / {${CF_DIRECTIVE}${AUTH_DIRECTIVES}
        client_max_body_size 32m;
        proxy_pass         http://127.0.0.1:${PORT};
        proxy_set_header   Host              \$host;
        proxy_set_header   X-Real-IP         \$remote_addr;
        proxy_set_header   X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header   X-Forwarded-Proto \$scheme;
    }
}
NGINX_CONF
fi

if [[ -n "$NGINX_ENABLED_DIR" ]]; then
    sudo ln -sf "$SLUG_CONF" "${NGINX_ENABLED_DIR}/${SLUG}.conf"
fi

# ============================================================
# Start services
# ============================================================

SVC_HOME=$(getent passwd "$SVC_USER" | cut -d: -f6)
sudo mkdir -p "${SVC_HOME}/.gunicorn"
sudo chown "${SVC_USER}:${SVC_USER}" "${SVC_HOME}/.gunicorn"

sudo systemctl daemon-reload
sudo systemctl enable "${SLUG}.service"
sudo systemctl restart "${SLUG}.service"

if sudo nginx -t 2>/dev/null; then
    sudo systemctl reload nginx
else
    echo "[✗] nginx config test failed:"
    sudo nginx -t
    exit 1
fi

if [[ "$SSL" == "true" ]]; then
    SSL_STATUS="enabled (port 443, port 80 redirects)"
else
    SSL_STATUS="disabled (port 80 only)"
fi

echo ""
echo "================================================="
echo "[✓] Deployment complete"
echo "    Slug   : ${SLUG}"
echo "    Domain : ${DOMAIN}"
echo "    Port   : ${PORT} (internal, localhost only)"
echo "    SSL    : ${SSL_STATUS}"
echo "    App    : ${APP_DIR}"
echo "    Data   : ${DATA_DIR}"
echo "    Logs   : ${LOG_DIR}/"
echo "    Status : $(sudo systemctl is-active ${SLUG}.service)"
echo "================================================="
