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
#   6. Installs a root-owned HTTPS helper and a single-trigger systemd path
#      unit. The service account stages certificate files and creates
#      /home/bctenterprise/etc/tls/certificate.ready. The trigger is consumed
#      after processing, so invalid files cannot cause a restart loop.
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
HELPER_STATE_DIR=/var/lib/bct-https
STAGE_DIR="$ACCOUNT_HOME/etc/tls"
DEPLOY_PUBKEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDS/W4NOoOiexb617wEAn5oDrU9tPDwprJk9RfCZoMWw BCT-LiquidWeb-Production'

[[ $EUID -eq 0 ]] || { echo "Run this provisioning script as root." >&2; exit 1; }

echo "== BCT Enterprise server provisioning =="

# --- Prerequisites -----------------------------------------------------------
command -v nginx >/dev/null || { echo "nginx is not installed; install it before provisioning." >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl is required for certificate validation." >&2; exit 1; }
command -v systemctl >/dev/null || { echo "systemd is required for the HTTPS automation units." >&2; exit 1; }

if ! command -v python3 >/dev/null; then
  echo "python3 is missing; installing it from the system package manager."
  if command -v apt-get >/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y python3
  else
    echo "python3 is required for the HTTPS helper. Install it and re-run this script." >&2
    exit 1
  fi
fi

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
install -d -m 0700 -o root -g root "$HELPER_STATE_DIR"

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
# The service account can only write certificate files and one ready trigger
# in its own staging directory. This root helper opens that directory and its
# files without following symbolic links, rejects hard links, validates the
# files in a root-only work directory, and never writes into the service
# account's directory. It consumes the ready trigger after every run. No sudo
# access is granted.
cat > "$HTTPS_HELPER" <<'HELPER'
#!/usr/bin/env python3
"""Root-owned BCT Enterprise HTTPS certificate installer.

Reads origin.pem and origin.key from the service account staging directory
only when certificate.ready is present, validates them in a root-only work
directory, installs them atomically, tests nginx, reloads when active, and
restores the previous working files on test or reload failure. The ready
trigger is consumed after every processing attempt.
"""
import hashlib
import os
import pwd
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time

ACCOUNT = "bctenterprise"
TRIGGER = "certificate.ready"
DOMAINS = ("bestcoffeetraders.com", "www.bestcoffeetraders.com")
TEST_ROOT = os.environ.get("BCT_HTTPS_TEST_ROOT", "").rstrip("/")
TEST_MODE = bool(TEST_ROOT)


def rpath(*parts):
    suffix = "/" + "/".join(parts)
    return (TEST_ROOT + suffix) if TEST_MODE else suffix


HOME_DIR = rpath("home", ACCOUNT)
STAGE_DIR = rpath("home", ACCOUNT, "etc", "tls")
STATE_DIR = rpath("var", "lib", "bct-https")
STATUS_FILE = os.path.join(STATE_DIR, "status")
CERT_DIR = rpath("etc", "ssl", "bct-enterprise")
CERT_FILE = os.path.join(CERT_DIR, "origin.pem")
KEY_FILE = os.path.join(CERT_DIR, "origin.key")
NGINX_DIR = rpath("etc", "nginx", "conf.d")
NGINX_CONF = os.path.join(NGINX_DIR, "bestcoffeetraders.conf")
TEMPLATE = rpath("usr", "local", "share", "bct", "bestcoffeetraders.conf")

ROOT_UID = os.geteuid()
if TEST_MODE:
    ACCOUNT_UID = int(os.environ.get("BCT_HTTPS_TEST_ACCOUNT_UID", str(os.geteuid())))
    NGINX_BIN = os.environ.get("BCT_HTTPS_NGINX", "nginx")
    SYSTEMCTL_BIN = os.environ.get("BCT_HTTPS_SYSTEMCTL", "systemctl")
else:
    ACCOUNT_UID = pwd.getpwnam(ACCOUNT).pw_uid
    NGINX_BIN = "/usr/sbin/nginx" if os.path.exists("/usr/sbin/nginx") else (shutil.which("nginx") or "nginx")
    SYSTEMCTL_BIN = "/bin/systemctl" if os.path.exists("/bin/systemctl") else (shutil.which("systemctl") or "systemctl")
OPENSSL_BIN = os.environ.get("BCT_HTTPS_OPENSSL") or shutil.which("openssl") or "/usr/bin/openssl"


class HelperError(Exception):
    pass


def write_all(fd, data):
    view = memoryview(data)
    total = 0
    while total < len(view):
        written = os.write(fd, view[total:])
        if written <= 0:
            raise OSError("short write")
        total += written


def write_status(message):
    tmp = None
    try:
        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        st = os.lstat(STATE_DIR)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode) or st.st_uid != ROOT_UID:
            raise RuntimeError("state directory is not root-controlled")
        tmp = os.path.join(STATE_DIR, ".status.%d.%s" % (os.getpid(), secrets.token_hex(4)))
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o644)
        try:
            line = "%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), message)
            write_all(fd, line.encode("utf-8", "replace"))
            os.fsync(fd)
            os.fchmod(fd, 0o644)
        finally:
            os.close(fd)
        os.replace(tmp, STATUS_FILE)
        tmp = None
    except Exception as exc:
        print("bct-apply-https: cannot write status: %s" % exc, file=sys.stderr)
    finally:
        if tmp is not None:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def open_stage_chain():
    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    home_fd = os.open(HOME_DIR, flags)
    etc_fd = None
    tls_fd = None
    try:
        etc_fd = os.open("etc", flags, dir_fd=home_fd)
        tls_fd = os.open("tls", flags, dir_fd=etc_fd)
        st = os.fstat(tls_fd)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != ACCOUNT_UID:
            raise HelperError("staging directory is not owned by the service account")
        return home_fd, etc_fd, tls_fd
    except Exception:
        for fd in (tls_fd, etc_fd, home_fd):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
        raise


def read_staged(dir_fd, name, max_size):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(name, flags, dir_fd=dir_fd)
    except OSError as exc:
        raise HelperError("cannot open %s safely: %s" % (name, exc.strerror))
    try:
        st1 = os.fstat(fd)
        if not stat.S_ISREG(st1.st_mode):
            raise HelperError("%s is not a regular file" % name)
        if st1.st_uid != ACCOUNT_UID:
            raise HelperError("%s is not owned by the service account" % name)
        if st1.st_nlink != 1:
            raise HelperError("%s has more than one hard link" % name)
        if st1.st_size <= 0 or st1.st_size > max_size:
            raise HelperError("%s has an invalid size" % name)
        chunks = []
        total = 0
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            total += len(chunk)
            if total > max_size:
                raise HelperError("%s is too large" % name)
            chunks.append(chunk)
        st2 = os.fstat(fd)
        if (st1.st_dev, st1.st_ino, st1.st_size, st1.st_mtime_ns, st1.st_ctime_ns) != (
            st2.st_dev, st2.st_ino, st2.st_size, st2.st_mtime_ns, st2.st_ctime_ns
        ):
            raise HelperError("%s changed while it was being read" % name)
        if total != st1.st_size:
            raise HelperError("%s was not read completely" % name)
        return b"".join(chunks)
    finally:
        os.close(fd)


def run_tool(args, timeout=90):
    env = dict(os.environ)
    if not TEST_MODE:
        env["PATH"] = "/usr/sbin:/usr/bin:/sbin:/bin"
    try:
        return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, env=env)
    except FileNotFoundError:
        raise HelperError("required command not found: %s" % args[0])
    except subprocess.TimeoutExpired:
        raise HelperError("command timed out: %s" % args[0])


def summarize(result):
    text = (result.stderr or result.stdout or b"").decode("utf-8", "replace").strip()
    text = " ".join(text.split())
    return text[-400:] if text else "exit status %d" % result.returncode


def write_root_file(path, data, mode):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), mode)
    try:
        write_all(fd, data)
        os.fsync(fd)
        os.fchmod(fd, mode)
        if ROOT_UID == 0:
            os.fchown(fd, 0, 0)
    finally:
        os.close(fd)


def validate_cert(cert_path, key_path):
    res = run_tool([OPENSSL_BIN, "x509", "-in", cert_path, "-noout"])
    if res.returncode != 0:
        raise HelperError("origin.pem is not a valid PEM certificate")
    res = run_tool([OPENSSL_BIN, "pkey", "-in", key_path, "-noout"])
    if res.returncode != 0:
        raise HelperError("origin.key is not a valid private key")
    cert_pub = run_tool([OPENSSL_BIN, "x509", "-in", cert_path, "-pubkey", "-noout"])
    key_pub = run_tool([OPENSSL_BIN, "pkey", "-in", key_path, "-pubout"])
    if cert_pub.returncode != 0 or key_pub.returncode != 0:
        raise HelperError("cannot derive the certificate or key public value")
    if hashlib.sha256(cert_pub.stdout).digest() != hashlib.sha256(key_pub.stdout).digest():
        raise HelperError("certificate and private key do not match")
    res = run_tool([OPENSSL_BIN, "x509", "-in", cert_path, "-noout", "-checkend", "86400"])
    if res.returncode != 0:
        raise HelperError("certificate is expired or expires within 24 hours")
    res = run_tool([OPENSSL_BIN, "x509", "-in", cert_path, "-noout", "-text"])
    if res.returncode != 0:
        raise HelperError("cannot read certificate text")
    text = res.stdout.decode("utf-8", "replace")
    for domain in DOMAINS:
        if not re.search(r"DNS:" + re.escape(domain) + r"(?:[,\s]|$)", text):
            raise HelperError("certificate does not cover %s" % domain)


def ensure_root_dir(path, mode):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        os.mkdir(path, mode)
        os.chmod(path, mode)
        st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        raise HelperError("unsafe directory: %s" % path)
    if st.st_uid != ROOT_UID:
        raise HelperError("directory is not root-owned: %s" % path)


def read_root_file(path, max_size):
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise HelperError("unsafe file: %s" % path)
    if st.st_uid != ROOT_UID:
        raise HelperError("file is not root-owned: %s" % path)
    if st.st_size <= 0 or st.st_size > max_size:
        raise HelperError("file has an invalid size: %s" % path)
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        chunks = []
        total = 0
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            total += len(chunk)
            if total > max_size:
                raise HelperError("file is too large: %s" % path)
            chunks.append(chunk)
        st2 = os.fstat(fd)
        if (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns) != (
            st2.st_dev, st2.st_ino, st2.st_size, st2.st_mtime_ns
        ):
            raise HelperError("file changed while reading: %s" % path)
        return b"".join(chunks)
    finally:
        os.close(fd)


def read_optional_root_file(path, max_size):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise HelperError("unsafe existing file: %s" % path)
    data = read_root_file(path, max_size)
    return (data, stat.S_IMODE(st.st_mode))


def atomic_install(path, data, mode):
    directory = os.path.dirname(path)
    base = os.path.basename(path)
    dir_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    dir_fd = os.open(directory, dir_flags)
    tmp = ".%s.tmp.%d.%s" % (base, os.getpid(), secrets.token_hex(4))
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), mode, dir_fd=dir_fd)
        try:
            write_all(fd, data)
            os.fsync(fd)
            os.fchmod(fd, mode)
            if ROOT_UID == 0:
                os.fchown(fd, 0, 0)
        finally:
            os.close(fd)
        os.replace(tmp, base, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        tmp = None
    finally:
        if tmp is not None:
            try:
                os.unlink(tmp, dir_fd=dir_fd)
            except OSError:
                pass
        os.close(dir_fd)


def restore_files(old_cert, old_key, old_conf):
    for path, old in ((NGINX_CONF, old_conf), (KEY_FILE, old_key), (CERT_FILE, old_cert)):
        if old is None:
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
        else:
            atomic_install(path, old[0], old[1])


def main():
    if not TEST_MODE and os.geteuid() != 0:
        print("bct-apply-https must run as root", file=sys.stderr)
        return 1
    home_fd = etc_fd = tls_fd = None
    work = None
    try:
        try:
            home_fd, etc_fd, tls_fd = open_stage_chain()
        except FileNotFoundError:
            write_status("idle: staging directory is not present")
            return 0
        try:
            trigger_stat = os.stat(TRIGGER, dir_fd=tls_fd, follow_symlinks=False)
        except FileNotFoundError:
            write_status("idle: no certificate-ready trigger")
            return 0
        if not stat.S_ISREG(trigger_stat.st_mode):
            raise HelperError("certificate-ready trigger is not a regular file")

        cert_data = read_staged(tls_fd, "origin.pem", 1024 * 1024)
        key_data = read_staged(tls_fd, "origin.key", 128 * 1024)

        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        state_stat = os.lstat(STATE_DIR)
        if stat.S_ISLNK(state_stat.st_mode) or not stat.S_ISDIR(state_stat.st_mode) or state_stat.st_uid != ROOT_UID:
            raise HelperError("state directory is not root-controlled")
        work = tempfile.mkdtemp(prefix="work-", dir=STATE_DIR)
        os.chmod(work, 0o700)
        cert_path = os.path.join(work, "origin.pem")
        key_path = os.path.join(work, "origin.key")
        write_root_file(cert_path, cert_data, 0o600)
        write_root_file(key_path, key_data, 0o600)
        validate_cert(cert_path, key_path)

        template = read_root_file(TEMPLATE, 1024 * 1024)
        ensure_root_dir(CERT_DIR, 0o700)
        ensure_root_dir(NGINX_DIR, 0o755)
        old_cert = read_optional_root_file(CERT_FILE, 1024 * 1024)
        old_key = read_optional_root_file(KEY_FILE, 128 * 1024)
        old_conf = read_optional_root_file(NGINX_CONF, 1024 * 1024)

        active = False
        reload_attempted = False
        try:
            atomic_install(CERT_FILE, cert_data, 0o644)
            atomic_install(KEY_FILE, key_data, 0o600)
            atomic_install(NGINX_CONF, template, 0o644)
            test_result = run_tool([NGINX_BIN, "-t"])
            if test_result.returncode != 0:
                raise HelperError("nginx configuration test failed: %s" % summarize(test_result))
            active = run_tool([SYSTEMCTL_BIN, "is-active", "--quiet", "nginx"]).returncode == 0
            if active:
                reload_attempted = True
                reload_result = run_tool([SYSTEMCTL_BIN, "reload", "nginx"])
                if reload_result.returncode != 0:
                    raise HelperError("nginx reload failed: %s" % summarize(reload_result))
                write_status("applied: certificate installed and nginx reloaded")
            else:
                write_status("applied: certificate installed and tested; nginx is not running")
            return 0
        except Exception as exc:
            try:
                restore_files(old_cert, old_key, old_conf)
                restored_test = run_tool([NGINX_BIN, "-t"])
                if restored_test.returncode != 0:
                    print("bct-apply-https: warning: restored configuration failed nginx test", file=sys.stderr)
                if active and reload_attempted:
                    run_tool([SYSTEMCTL_BIN, "reload", "nginx"])
            except Exception as restore_exc:
                raise HelperError("%s; previous configuration restore failed: %s" % (exc, restore_exc))
            if isinstance(exc, HelperError):
                raise
            raise HelperError(str(exc))
    except HelperError as exc:
        write_status("failed: %s" % exc)
        print("bct-apply-https: %s" % exc, file=sys.stderr)
        return 1
    except Exception as exc:
        write_status("failed: unexpected error: %s" % exc)
        print("bct-apply-https: unexpected error: %s" % exc, file=sys.stderr)
        return 1
    finally:
        if tls_fd is not None:
            try:
                os.unlink(TRIGGER, dir_fd=tls_fd)
            except FileNotFoundError:
                pass
            except OSError as exc:
                print("bct-apply-https: cannot consume trigger: %s" % exc, file=sys.stderr)
        for fd in (tls_fd, etc_fd, home_fd):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
        if work is not None:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
HELPER
chown root:root "$HTTPS_HELPER"
chmod 0750 "$HTTPS_HELPER"

cat > /etc/systemd/system/bct-https-apply.service <<'EOF'
[Unit]
Description=Apply the BCT Enterprise origin certificate and enable the nginx site
After=network-online.target
ConditionPathExists=/home/bctenterprise/etc/tls/certificate.ready

[Service]
Type=oneshot
Environment=PATH=/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/sbin/bct-apply-https
TimeoutStartSec=120
Restart=no
EOF

cat > /etc/systemd/system/bct-https-apply.path <<'EOF'
[Unit]
Description=Watch for the BCT Enterprise certificate-ready trigger

[Path]
PathExists=/home/bctenterprise/etc/tls/certificate.ready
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
  : > "$STAGE_DIR/certificate.ready"
  chown "$ACCOUNT:$ACCOUNT" "$STAGE_DIR/certificate.ready"
  chmod 0600 "$STAGE_DIR/certificate.ready"
fi

HTTPS_RESULT=0
if [[ -e "$STAGE_DIR/certificate.ready" ]]; then
  "$HTTPS_HELPER" || HTTPS_RESULT=$?
fi
systemctl enable --now bct-https-apply.path

if [[ "$HTTPS_RESULT" -ne 0 ]]; then
  echo "The supplied origin certificate was rejected. See /var/lib/bct-https/status." >&2
  exit "$HTTPS_RESULT"
fi

if [[ ! -s "$CERT_DIR/origin.pem" ]]; then
  echo "Cloudflare Origin certificate not installed yet. HTTPS automation is active."
  echo "Stage origin.pem and origin.key in $STAGE_DIR as $ACCOUNT, then create the trigger:"
  echo "  touch $STAGE_DIR/certificate.ready"
  echo "Systemd applies them automatically; no further root console session is needed."
fi

echo
echo "Provisioning complete."
echo "Register this read-only deploy key on GitHub (drcwiseman/bct-enterprise):"
echo "BCT_GITHUB_DEPLOY_PUBKEY=$(cat "$GITHUB_KEY.pub")"
