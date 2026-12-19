#!/usr/bin/env bash
# BCT Enterprise — one-time privileged provisioning for 209.59.180.42.
#
# Run ONCE as root from the Liquid Web console (or an authorised admin shell).
# It is idempotent and does not touch existing websites, UTOFPOST, existing
# SSH configuration, the firewall, or any other service.
#
# What it does:
#   1. Creates the dedicated non-root account bctenterprise (no sudo).
#   2. Authorises the BCT deployment public key for that account only.
#   3. Creates isolated directories and the protected production environment.
#   4. Enables lingering so the account can run its own web/worker services.
#   5. Creates a read-only GitHub deploy key for the production account and
#      prints its public half to register on the repository.
#   6. Installs a root-owned HTTPS helper and a systemd path unit that applies
#      a Cloudflare Origin certificate and enables the nginx site as soon as
#      valid certificate files are placed in the account's protected staging
#      directory. No further root console session is needed for HTTPS.
#   7. Accepts an optional origin certificate and key already present at
#      /root/bct-origin.pem and /root/bct-origin.key, or through the
#      BCT_ORIGIN_CERT and BCT_ORIGIN_KEY environment variables, so certificate
#      installation can be part of the same single privileged action.
set -euo pipefail

ACCOUNT=bctenterprise
ACCOUNT_HOME=/home/bctenterprise
DEPLOY_PORT=3210
DOMAIN=bestcoffeetraders.com
CERT_DIR=/etc/ssl/bct-enterprise
NGINX_CONF=/etc/nginx/conf.d/bestcoffeetraders.conf
NGINX_TEMPLATE=/usr/local/share/bct/bestcoffeetraders.conf
HTTPS_HELPER=/usr/local/sbin/bct-apply-https
STAGE_DIR="$ACCOUNT_HOME/etc/tls"
DEPLOY_PUBKEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDS/W4NOoOiexb617wEAn5oDrU9tPDwprJk9RfCZoMWw BCT-LiquidWeb-Production'

[[ $EUID -eq 0 ]] || { echo "Run this provisioning script as root." >&2; exit 1; }

echo "== BCT Enterprise server provisioning =="

# --- Prerequisites -----------------------------------------------------------
command -v nginx >/dev/null || { echo "nginx is not installed; install it before provisioning." >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl is required for certificate validation." >&2; exit 1; }
command -v systemctl >/dev/null || { echo "systemd is required for the HTTPS automation units." >&2; exit 1; }

if ! command -v node >/dev/null || [[ "$(node -v | sed 's/^v//' | cut -d. -f1)" -lt 22 ]]; then
  echo "Node.js 22 is missing; installing it from the official NodeSource repository."
  if command -v curl >/dev/null && command -v apt-get >/dev/null; then
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
    DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
  else
    echo "Cannot install Node.js 22 automatically. Install it and re-run this script." >&2
    exit 1
  fi
fi
echo "node: $(node -v)"
NODE_BIN="$(command -v node)"
if [[ "$NODE_BIN" != "/usr/bin/node" && ! -e /usr/bin/node ]]; then
  ln -s "$NODE_BIN" /usr/bin/node
fi

# Refuse to overwrite another site's nginx configuration for the same domain.
existing="$(grep -RIl --include='*.conf' -E "server_name[^;]*${DOMAIN}" /etc/nginx 2>/dev/null | grep -v "$NGINX_CONF" || true)"
if [[ -n "$existing" ]]; then
  echo "An existing nginx configuration already serves ${DOMAIN}:" >&2
  echo "$existing" >&2
  echo "Refusing to modify it. Stop and review before continuing." >&2
  exit 1
fi

# --- Account -----------------------------------------------------------------
if ! id "$ACCOUNT" >/dev/null 2>&1; then
  useradd --create-home --home-dir "$ACCOUNT_HOME" --shell /bin/bash "$ACCOUNT"
  echo "created account $ACCOUNT"
else
  echo "account $ACCOUNT already exists"
fi
passwd -l "$ACCOUNT" >/dev/null 2>&1 || true
ACCOUNT_UID="$(id -u "$ACCOUNT")"

# --- Port check (allow BCT's own service, reject unrelated listeners) --------
if command -v ss >/dev/null; then
  listeners="$( {
    ss -ltnpH 2>/dev/null || ss -ltnp 2>/dev/null | tail -n +2
  } | awk -v p=":${DEPLOY_PORT}" '$4 ~ (p "$") { print }' || true)"
  if [[ -n "$listeners" ]]; then
    owned_by_bct=1
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      pids="$(grep -oE 'pid=[0-9]+' <<<"$line" | cut -d= -f2 | sort -u || true)"
      if [[ -z "$pids" ]]; then
        owned_by_bct=0
        break
      fi
      for pid in $pids; do
        if [[ ! -r "/proc/$pid/status" || ! -r "/proc/$pid/cmdline" ]]; then
          owned_by_bct=0
          break
        fi
        proc_uid="$(awk '/^Uid:/{print $2}' "/proc/$pid/status" 2>/dev/null || true)"
        proc_cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
        proc_cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
        if [[ "$proc_uid" != "$ACCOUNT_UID" || "$proc_cwd" != "$ACCOUNT_HOME/app" || "$proc_cmd" != *"src/server.js"* ]]; then
          owned_by_bct=0
          break
        fi
      done
      [[ "$owned_by_bct" = 1 ]] || break
    done <<< "$listeners"
    if [[ "$owned_by_bct" != 1 ]]; then
      echo "Port ${DEPLOY_PORT} is already in use by a process that is not the BCT Enterprise service. Refusing to continue." >&2
      echo "$listeners" >&2
      exit 1
    fi
    echo "Port ${DEPLOY_PORT} is already used by the BCT Enterprise service; continuing safely."
  fi
fi

# --- Directories -------------------------------------------------------------
install -d -m 0755 -o "$ACCOUNT" -g "$ACCOUNT" "$ACCOUNT_HOME"
install -d -m 0700 -o "$ACCOUNT" -g "$ACCOUNT" "$ACCOUNT_HOME/.ssh"
install -d -m 0755 -o "$ACCOUNT" -g "$ACCOUNT" "$ACCOUNT_HOME/app" "$ACCOUNT_HOME/etc" "$ACCOUNT_HOME/var"
install -d -m 0700 -o "$ACCOUNT" -g "$ACCOUNT" "$ACCOUNT_HOME/var/lib/bct" "$STAGE_DIR"
install -d -m 0750 -o "$ACCOUNT" -g "$ACCOUNT" "$ACCOUNT_HOME/var/backups" "$ACCOUNT_HOME/var/log"

# --- Deployment public key ---------------------------------------------------
AUTH_KEYS="$ACCOUNT_HOME/.ssh/authorized_keys"
touch "$AUTH_KEYS"
if ! grep -qF "$DEPLOY_PUBKEY" "$AUTH_KEYS"; then
  printf '%s\n' "$DEPLOY_PUBKEY" >> "$AUTH_KEYS"
fi
chmod 0600 "$AUTH_KEYS"
chown "$ACCOUNT:$ACCOUNT" "$AUTH_KEYS"
echo "authorised the BCT deployment key for $ACCOUNT"

# --- Production environment file --------------------------------------------
ENV_FILE="$ACCOUNT_HOME/etc/production.env"
if [[ ! -f "$ENV_FILE" ]]; then
  SECRET="$(openssl rand -hex 32)"
  umask 077
  cat > "$ENV_FILE" <<EOF
NODE_ENV=production
HOST=127.0.0.1
PORT=${DEPLOY_PORT}
PUBLIC_BASE_URL=https://${DOMAIN}
CANONICAL_HOST=${DOMAIN}
DATABASE_PATH=${ACCOUNT_HOME}/var/lib/bct/bct-production.db
UPLOAD_DIR=${ACCOUNT_HOME}/var/lib/bct/uploads
MAIL_SANDBOX_DIR=${ACCOUNT_HOME}/var/lib/bct/outbox
APP_SECRET=${SECRET}
COOKIE_SECURE=true
SESSION_TTL_HOURS=12
MAX_UPLOAD_BYTES=10485760
WORKER_INTERVAL_MS=5000
RATE_LIMIT=on
EOF
  chown "$ACCOUNT:$ACCOUNT" "$ENV_FILE"
  chmod 0600 "$ENV_FILE"
  echo "created protected production environment (mode 600)"
else
  chown "$ACCOUNT:$ACCOUNT" "$ENV_FILE"
  chmod 0600 "$ENV_FILE"
  echo "kept existing production environment"
fi
umask 022

# --- Lingering: lets the account run its own services -----------------------
loginctl enable-linger "$ACCOUNT"
echo "enabled lingering for $ACCOUNT"

# --- Read-only GitHub deploy key --------------------------------------------
GITHUB_KEY="$ACCOUNT_HOME/.ssh/bct_github_ro"
if [[ ! -f "$GITHUB_KEY" ]]; then
  runuser -u "$ACCOUNT" -- ssh-keygen -q -t ed25519 -N '' -C "bct-enterprise-production@209.59.180.42" -f "$GITHUB_KEY"
fi
runuser -u "$ACCOUNT" -- bash -c "ssh-keyscan -t ed25519 github.com > $ACCOUNT_HOME/.ssh/known_hosts 2>/dev/null && chmod 600 $ACCOUNT_HOME/.ssh/known_hosts"
cat > "$ACCOUNT_HOME/.ssh/config" <<EOF
Host github.com
  HostName github.com
  User git
  IdentityFile $GITHUB_KEY
  IdentitiesOnly yes
EOF
chown "$ACCOUNT:$ACCOUNT" "$ACCOUNT_HOME/.ssh/config"
chmod 0600 "$ACCOUNT_HOME/.ssh/config"

# --- Certificate directory + reviewed nginx template -------------------------
install -d -m 0700 -o root -g root "$CERT_DIR"
install -d -m 0755 -o root -g root "$(dirname "$NGINX_TEMPLATE")"
cat > "$NGINX_TEMPLATE" <<'EOF'
upstream bct_enterprise_web {
    server 127.0.0.1:3210;
    keepalive 16;
}

limit_req_zone $binary_remote_addr zone=bct_public:10m rate=20r/s;
limit_req_zone $binary_remote_addr zone=bct_auth:10m rate=5r/m;

server {
    listen 80;
    listen [::]:80;
    server_name bestcoffeetraders.com www.bestcoffeetraders.com;

    location /.well-known/acme-challenge/ {
        root /var/www/bct-certbot;
    }

    location / {
        return 301 https://bestcoffeetraders.com$request_uri;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name bestcoffeetraders.com;

    ssl_certificate     /etc/ssl/bct-enterprise/origin.pem;
    ssl_certificate_key /etc/ssl/bct-enterprise/origin.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:BCTSSL:10m;
    ssl_session_timeout 1d;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;

    client_max_body_size 12m;
    client_body_timeout 60s;

    location /api/auth/ {
        limit_req zone=bct_auth burst=10 nodelay;
        proxy_pass http://bct_enterprise_web;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header Connection "";
    }

    location / {
        limit_req zone=bct_public burst=40 nodelay;
        proxy_pass http://bct_enterprise_web;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header Connection "";
        proxy_read_timeout 60s;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name www.bestcoffeetraders.com;

    ssl_certificate     /etc/ssl/bct-enterprise/origin.pem;
    ssl_certificate_key /etc/ssl/bct-enterprise/origin.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    return 301 https://bestcoffeetraders.com$request_uri;
}
EOF
chown root:root "$NGINX_TEMPLATE"
chmod 0644 "$NGINX_TEMPLATE"

# --- Root-owned HTTPS apply helper -------------------------------------------
# The service account can only place certificate files in its own staging
# directory. This root helper validates them strictly (valid PEM, matching key,
# correct domain names, not expired) and only then installs them and enables
# the BCT nginx site. No general sudo access is granted.
cat > "$HTTPS_HELPER" <<'HELPER'
#!/usr/bin/env bash
set -euo pipefail

ACCOUNT=bctenterprise
STAGE=/home/bctenterprise/etc/tls
CERT_DIR=/etc/ssl/bct-enterprise
NGINX_CONF=/etc/nginx/conf.d/bestcoffeetraders.conf
TEMPLATE=/usr/local/share/bct/bestcoffeetraders.conf
STATUS="$STAGE/status.txt"

write_status() {
  local text="$1"
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$text" > "$STATUS.tmp" 2>/dev/null || true
  chown "$ACCOUNT:$ACCOUNT" "$STATUS.tmp" 2>/dev/null || true
  chmod 0644 "$STATUS.tmp" 2>/dev/null || true
  mv -f "$STATUS.tmp" "$STATUS" 2>/dev/null || true
}

[[ $EUID -eq 0 ]] || { echo "bct-apply-https must run as root" >&2; exit 1; }
[[ -d "$STAGE" ]] || { echo "missing staging directory $STAGE" >&2; exit 1; }

if [[ ! -s "$STAGE/origin.pem" || ! -s "$STAGE/origin.key" ]]; then
  write_status "waiting: certificate files are not present in $STAGE"
  exit 0
fi

for f in "$STAGE/origin.pem" "$STAGE/origin.key"; do
  if [[ -L "$f" ]]; then
    write_status "failed: symbolic links are not accepted for $f"
    echo "refusing symbolic link: $f" >&2
    exit 1
  fi
done

if ! openssl x509 -in "$STAGE/origin.pem" -noout >/dev/null 2>&1; then
  write_status "failed: origin.pem is not a valid PEM certificate"
  echo "invalid certificate" >&2
  exit 1
fi
if ! openssl pkey -in "$STAGE/origin.key" -noout >/dev/null 2>&1; then
  write_status "failed: origin.key is not a valid private key"
  echo "invalid private key" >&2
  exit 1
fi

cert_pub="$(openssl x509 -in "$STAGE/origin.pem" -pubkey -noout 2>/dev/null | sha256sum | awk '{print $1}')"
key_pub="$(openssl pkey -in "$STAGE/origin.key" -pubout 2>/dev/null | sha256sum | awk '{print $1}')"
if [[ -z "$cert_pub" || "$cert_pub" != "$key_pub" ]]; then
  write_status "failed: certificate and private key do not match"
  echo "certificate and private key do not match" >&2
  exit 1
fi

if ! openssl x509 -in "$STAGE/origin.pem" -noout -checkend 86400 >/dev/null 2>&1; then
  write_status "failed: certificate is expired or expires within 24 hours"
  echo "certificate expired or near expiry" >&2
  exit 1
fi

cert_text="$(openssl x509 -in "$STAGE/origin.pem" -noout -text 2>/dev/null)"
if ! grep -Eq 'DNS:bestcoffeetraders\.com([,[:space:]]|$)' <<<"$cert_text" \
  || ! grep -Eq 'DNS:www\.bestcoffeetraders\.com([,[:space:]]|$)' <<<"$cert_text"; then
  write_status "failed: certificate must cover bestcoffeetraders.com and www.bestcoffeetraders.com"
  echo "certificate does not cover both required host names" >&2
  exit 1
fi

backup="$(mktemp -d)"
had_conf=0; had_cert=0; had_key=0
[[ -f "$NGINX_CONF" ]] && { cp -p "$NGINX_CONF" "$backup/conf"; had_conf=1; }
[[ -f "$CERT_DIR/origin.pem" ]] && { cp -p "$CERT_DIR/origin.pem" "$backup/cert"; had_cert=1; }
[[ -f "$CERT_DIR/origin.key" ]] && { cp -p "$CERT_DIR/origin.key" "$backup/key"; had_key=1; }

rollback_files() {
  if [[ "$had_conf" = 1 ]]; then cp -p "$backup/conf" "$NGINX_CONF"; else rm -f "$NGINX_CONF"; fi
  if [[ "$had_cert" = 1 ]]; then cp -p "$backup/cert" "$CERT_DIR/origin.pem"; else rm -f "$CERT_DIR/origin.pem"; fi
  if [[ "$had_key" = 1 ]]; then cp -p "$backup/key" "$CERT_DIR/origin.key"; else rm -f "$CERT_DIR/origin.key"; fi
}

apply_cleanup() {
  local status=$?
  trap - ERR
  set +e
  rollback_files
  rm -rf "$backup"
  write_status "failed: nginx configuration test failed; previous files restored"
  echo "nginx configuration test failed; previous files restored" >&2
  exit "$status"
}

install -d -m 0700 -o root -g root "$CERT_DIR"
install -d -m 0755 -o "$ACCOUNT" -g "$ACCOUNT" /var/www/bct-certbot 2>/dev/null || true
trap apply_cleanup ERR
install -m 0644 -o root -g root "$STAGE/origin.pem" "$CERT_DIR/origin.pem"
install -m 0600 -o root -g root "$STAGE/origin.key" "$CERT_DIR/origin.key"
install -m 0644 -o root -g root "$TEMPLATE" "$NGINX_CONF"
nginx -t
trap - ERR
rm -rf "$backup"

if systemctl is-active --quiet nginx; then
  systemctl reload nginx
  write_status "applied: certificate installed and nginx reloaded"
  echo "HTTPS site enabled and nginx reloaded"
else
  write_status "applied: certificate installed and tested; nginx is not running"
  echo "certificate installed and tested; nginx is not running, so it was not started" >&2
fi
HELPER
chown root:root "$HTTPS_HELPER"
chmod 0750 "$HTTPS_HELPER"

cat > /etc/systemd/system/bct-https-apply.service <<'EOF'
[Unit]
Description=Install the BCT Enterprise origin certificate and enable the nginx site
After=network-online.target
ConditionPathExists=/home/bctenterprise/etc/tls/origin.pem
ConditionPathExists=/home/bctenterprise/etc/tls/origin.key

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bct-apply-https
EOF

cat > /etc/systemd/system/bct-https-apply.path <<'EOF'
[Unit]
Description=Watch for BCT Enterprise origin certificate files

[Path]
PathChanged=/home/bctenterprise/etc/tls
PathExists=/home/bctenterprise/etc/tls/origin.pem
PathExists=/home/bctenterprise/etc/tls/origin.key
Unit=bct-https-apply.service

[Install]
WantedBy=paths.target
EOF
chmod 0644 /etc/systemd/system/bct-https-apply.service /etc/systemd/system/bct-https-apply.path
systemctl daemon-reload
echo "installed HTTPS automation units (bct-https-apply)"

# --- Optional certificate supplied with the same owner action ----------------
stage_certificate() {
  local cert="$1" key="$2"
  install -m 0600 -o "$ACCOUNT" -g "$ACCOUNT" "$cert" "$STAGE_DIR/origin.pem"
  install -m 0600 -o "$ACCOUNT" -g "$ACCOUNT" "$key" "$STAGE_DIR/origin.key"
  echo "staged origin certificate and key for $DOMAIN"
}

if [[ -n "${BCT_ORIGIN_CERT:-}" || -n "${BCT_ORIGIN_KEY:-}" ]]; then
  if [[ -z "${BCT_ORIGIN_CERT:-}" || -z "${BCT_ORIGIN_KEY:-}" ]]; then
    echo "Set both BCT_ORIGIN_CERT and BCT_ORIGIN_KEY, or neither." >&2
    exit 1
  fi
  [[ -s "$BCT_ORIGIN_CERT" && -s "$BCT_ORIGIN_KEY" ]] || { echo "Origin certificate or key path is missing or empty." >&2; exit 1; }
  stage_certificate "$BCT_ORIGIN_CERT" "$BCT_ORIGIN_KEY"
elif [[ -s /root/bct-origin.pem && -s /root/bct-origin.key ]]; then
  stage_certificate /root/bct-origin.pem /root/bct-origin.key
fi

if [[ -s "$STAGE_DIR/origin.pem" && -s "$STAGE_DIR/origin.key" ]]; then
  "$HTTPS_HELPER"
else
  echo "Cloudflare Origin certificate not present yet. HTTPS automation is installed."
  echo "Stage origin.pem and origin.key in $STAGE_DIR and systemd applies them automatically;"
  echo "no further root console session is needed."
fi

systemctl enable --now bct-https-apply.path

echo
echo "Provisioning complete."
echo "Register this read-only deploy key on GitHub (drcwiseman/bct-enterprise):"
echo "BCT_GITHUB_DEPLOY_PUBKEY=$(cat "$GITHUB_KEY.pub")"
