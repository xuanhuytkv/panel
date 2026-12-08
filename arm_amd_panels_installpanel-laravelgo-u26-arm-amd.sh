#!/usr/bin/env bash
# Mini Hosting Panel Installer for Laravel Go (Ubuntu 26.04 / 26.10 - arm64 / amd64)
# Stack: Go 1.27+ (official go.dev binary), Node.js LTS + npm (for Inertia/Vite frontend),
# Apache2 (Reverse Proxy + WebSockets/Reverb), MySQL 8.x/8.4+, phpMyAdmin, vsftpd,
# systemd app runner (goapp), gocron, overview.php dashboard, and CLI helpers.
set -Eeuo pipefail
umask 022

FTP_USER="ftp192"
FTP_PASS="123456"
MYSQL_ROOT_PASS="m4S8VyVzzrS"
WEB_ROOT="/var/www/html"
GO_APPS_ROOT="/var/www/go-apps"
PASSIVE_MIN="40000"
PASSIVE_MAX="40100"
CRON_DB="/etc/go-hosting/cron.list"
CRON_FILE="/etc/cron.d/go-hosting"
CRON_LOG="/var/log/go-hosting-cron.log"
APP_DB="/etc/go-hosting/apps.list"
GO_INSTALL_DIR="/usr/local/go"
GOPATH_DIR="/usr/local/gopath"
GOMODCACHE_DIR="/usr/local/gopath/pkg/mod"

log(){ printf '\n\033[1;36m[MINI-HOSTING-GO]\033[0m %s\n' "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
trap 'echo "Installation failed at line $LINENO. Check the error above." >&2' ERR

[[ $EUID -eq 0 ]] || die "Run: sudo bash installpanel-laravelgo-u26-arm-amd.sh"
[[ -r /etc/os-release ]] || die "Cannot detect operating system."
source /etc/os-release
[[ "${ID:-}" == ubuntu && ( "${VERSION_ID:-}" == "26.04" || "${VERSION_ID:-}" == "26.10" ) ]] || die "Requires Ubuntu 26.04 or 26.10 (found: ${ID:-unknown} ${VERSION_ID:-unknown})."

# Multi-architecture helper for Ubuntu ARM64 (aarch64) & AMD64 (x86_64)
ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
case "$ARCH" in
  arm64|aarch64)
    ARCH="arm64"
    GNU_TRIPLET="aarch64-linux-gnu"
    GNU_FULL_TRIPLET="aarch64-unknown-linux-gnu"
    OPENSSL_TARGET="linux-aarch64"
    GO_ARCH="arm64"
    RUST_TARGET="aarch64-unknown-linux-gnu"
    ;;
  amd64|x86_64)
    ARCH="amd64"
    GNU_TRIPLET="x86_64-linux-gnu"
    GNU_FULL_TRIPLET="x86_64-unknown-linux-gnu"
    OPENSSL_TARGET="linux-x86_64"
    GO_ARCH="amd64"
    RUST_TARGET="x86_64-unknown-linux-gnu"
    ;;
  *)
    die "Unsupported architecture: ${ARCH}. Supported: arm64 and amd64."
    ;;
esac
MULTIARCH_LIBDIR="/usr/lib/${GNU_TRIPLET}"
if [[ ! -d "$MULTIARCH_LIBDIR" ]] && command -v gcc >/dev/null 2>&1; then
  MULTIARCH_LIBDIR="/usr/lib/$(gcc -dumpmachine 2>/dev/null || echo "${GNU_TRIPLET}")"
fi
export PKG_CONFIG_PATH="${MULTIARCH_LIBDIR}/pkgconfig:/usr/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

export DEBIAN_FRONTEND=noninteractive

log "Updating apt metadata on Ubuntu ${VERSION_ID} (${ARCH})"
apt-get update

log "Installing system build tools, Apache2, MySQL, vsftpd, cron, Node.js & PHP (for phpMyAdmin/overview)"
echo "phpmyadmin phpmyadmin/dbconfig-install boolean false" | debconf-set-selections
echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2" | debconf-set-selections

CORE_PKGS=(
  apache2 mysql-server vsftpd cron logrotate
  php php-mysql php-mbstring php-xml php-curl php-zip php-gd php-intl php-bcmath
  build-essential gcc g++ make pkg-config
  libssl-dev libsqlite3-dev zlib1g-dev
  git curl wget ca-certificates unzip tar jq ripgrep
)
apt-get install -y --no-install-recommends "${CORE_PKGS[@]}"

# Optional packages that may differ between Ubuntu 26.04 and 26.10 (plus Node.js/npm for Inertia frontend)
for opt_pkg in php-fpm phpmyadmin nodejs npm fd-find supervisor; do
  apt-get install -y --no-install-recommends "$opt_pkg" >/dev/null 2>&1 || true
done

log "Installing latest official Go toolchain (>= 1.27 required by Laravel Go) for linux-${ARCH}"
GO_FALLBACK_VER="go1.27.4"
GO_LATEST_VER="$(curl -fsSL --connect-timeout 15 "https://go.dev/VERSION?m=text" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
if [[ ! "$GO_LATEST_VER" =~ ^go[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  GO_LATEST_VER="$GO_FALLBACK_VER"
fi

INSTALLED_GO_VER=""
if [[ -x "${GO_INSTALL_DIR}/bin/go" ]]; then
  INSTALLED_GO_VER="$("${GO_INSTALL_DIR}/bin/go" version 2>/dev/null | awk '{print $3}' || true)"
fi

if [[ "$INSTALLED_GO_VER" != "$GO_LATEST_VER" ]]; then
  GO_TARBALL="${GO_LATEST_VER}.linux-${ARCH}.tar.gz"
  GO_URL="https://go.dev/dl/${GO_TARBALL}"
  TMP_TAR="$(mktemp /tmp/go-XXXXXX.tar.gz)"
  log "Downloading ${GO_URL}"
  if ! curl -fSL --retry 3 --connect-timeout 20 "$GO_URL" -o "$TMP_TAR"; then
    rm -f "$TMP_TAR"
    GO_LATEST_VER="$GO_FALLBACK_VER"
    GO_TARBALL="${GO_LATEST_VER}.linux-${ARCH}.tar.gz"
    GO_URL="https://go.dev/dl/${GO_TARBALL}"
    TMP_TAR="$(mktemp /tmp/go-XXXXXX.tar.gz)"
    log "Retrying fallback ${GO_URL}"
    curl -fSL --retry 3 --connect-timeout 20 "$GO_URL" -o "$TMP_TAR"
  fi
  rm -rf "$GO_INSTALL_DIR"
  tar -C /usr/local -xzf "$TMP_TAR"
  rm -f "$TMP_TAR"
fi

mkdir -p "$GOPATH_DIR" "$GOMODCACHE_DIR" "${GOPATH_DIR}/bin"
chmod -R 0775 "$GOPATH_DIR"

cat > /etc/profile.d/go-hosting.sh <<EOF
export GOROOT="${GO_INSTALL_DIR}"
export GOPATH="${GOPATH_DIR}"
export GOMODCACHE="${GOMODCACHE_DIR}"
export PATH="${GO_INSTALL_DIR}/bin:${GOPATH_DIR}/bin:\$PATH"
EOF
chmod 0644 /etc/profile.d/go-hosting.sh

for bin in go gofmt; do
  if [[ -x "${GO_INSTALL_DIR}/bin/${bin}" ]]; then
    ln -sfn "${GO_INSTALL_DIR}/bin/${bin}" "/usr/local/bin/${bin}"
  fi
done

log "Installing helpful Go CLI tools (air live-reload, goose migrations)"
GOROOT="${GO_INSTALL_DIR}" GOPATH="${GOPATH_DIR}" GOMODCACHE="${GOMODCACHE_DIR}" "${GO_INSTALL_DIR}/bin/go" install github.com/air-verse/air@latest >/dev/null 2>&1 || true
for gbin in "${GOPATH_DIR}/bin/"*; do
  [[ -x "$gbin" ]] && ln -sfn "$gbin" "/usr/local/bin/$(basename "$gbin")"
done

log "Configuring Apache2 Reverse Proxy (HTTP, WebSockets/Reverb, Static Assets + PHP for phpMyAdmin/Overview)"
PHP_VER="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || true)"
a2enmod proxy proxy_http proxy_wstunnel setenvif rewrite headers deflate expires
if [[ -n "$PHP_VER" && -e "/etc/apache2/conf-available/php${PHP_VER}-fpm.conf" ]]; then
  a2enmod proxy_fcgi >/dev/null 2>&1 || true
  a2enconf "php${PHP_VER}-fpm" >/dev/null 2>&1 || true
elif command -v php-cgi >/dev/null 2>&1; then
  a2enmod cgi >/dev/null 2>&1 || true
fi
if [[ -f /etc/apache2/conf-available/phpmyadmin.conf ]]; then
  a2enconf phpmyadmin || true
fi

install -d -m 0755 /etc/apache2/go-sites
cat > /etc/apache2/sites-available/000-default.conf <<'APACHE'
<VirtualHost *:80>
    ServerAdmin webmaster@localhost
    DocumentRoot /var/www/html

    <Directory /var/www/html>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    # Proxy headers for Laravel Go apps (net/http, Inertia, Reverb WebSockets)
    ProxyPreserveHost On
    RequestHeader set X-Forwarded-Proto "http"
    RequestHeader set X-Forwarded-Port "80"

    # Include dynamic app routes managed by goapp
    IncludeOptional /etc/apache2/go-sites/*.conf

    DirectoryIndex index.php index.html
    ErrorLog ${APACHE_LOG_DIR}/error.log
    CustomLog ${APACHE_LOG_DIR}/access.log combined
</VirtualHost>
APACHE

log "Configuring MySQL root password & compatibility"
mkdir -p /run/mysqld /var/log/mysql /var/lib/mysql /var/lib/mysql-files
chown -R mysql:mysql /run/mysqld /var/log/mysql /var/lib/mysql /var/lib/mysql-files
chmod 750 /var/lib/mysql-files
touch /var/log/mysql/error.log
chown mysql:adm /var/log/mysql/error.log 2>/dev/null || chown mysql:mysql /var/log/mysql/error.log
chmod 0640 /var/log/mysql/error.log

if [[ ! -d /var/lib/mysql/mysql ]]; then
  /usr/sbin/mysqld --initialize-insecure --user=mysql --datadir=/var/lib/mysql --log-error=/var/log/mysql/error.log
fi

if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  systemctl enable mysql >/dev/null 2>&1 || true
  systemctl start mysql >/dev/null 2>&1 || true
fi
if ! mysqladmin ping --silent >/dev/null 2>&1; then
  /etc/init.d/mysql start >/dev/null 2>&1 || true
fi

MYSQL_SET_SQL="ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT_PASS}'; FLUSH PRIVILEGES;"
if mysql -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1; then
  mysql -uroot -p"${MYSQL_ROOT_PASS}" -e "${MYSQL_SET_SQL}"
elif mysql --protocol=socket -uroot -e "SELECT 1;" >/dev/null 2>&1; then
  mysql --protocol=socket -uroot -e "${MYSQL_SET_SQL}"
elif [[ -r /etc/mysql/debian.cnf ]] && mysql --defaults-file=/etc/mysql/debian.cnf -e "SELECT 1;" >/dev/null 2>&1; then
  mysql --defaults-file=/etc/mysql/debian.cnf -e "${MYSQL_SET_SQL}"
else
  systemctl stop mysql >/dev/null 2>&1 || /etc/init.d/mysql stop >/dev/null 2>&1 || true
  pkill -TERM mysqld 2>/dev/null || true
  for _ in $(seq 1 20); do pgrep -x mysqld >/dev/null 2>&1 || break; sleep 1; done
  INIT_SQL="$(mktemp /tmp/mysql-init-XXXXXX.sql)"
  printf '%s\n' "${MYSQL_SET_SQL}" > "$INIT_SQL"
  chown mysql:mysql "$INIT_SQL"
  /usr/sbin/mysqld --user=mysql --datadir=/var/lib/mysql --socket=/var/run/mysqld/mysqld.sock --pid-file=/run/mysqld/mysqld-init.pid --log-error=/var/log/mysql/error.log --init-file="$INIT_SQL" >/dev/null 2>&1 &
  INIT_PID=$!
  for _ in $(seq 1 30); do
    mysql --protocol=socket --socket=/var/run/mysqld/mysqld.sock -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1 && break
    kill -0 "$INIT_PID" 2>/dev/null || break
    sleep 1
  done
  mysqladmin --protocol=socket --socket=/var/run/mysqld/mysqld.sock -uroot -p"${MYSQL_ROOT_PASS}" shutdown >/dev/null 2>&1 || true
  kill -TERM "$INIT_PID" 2>/dev/null || true
  rm -f "$INIT_SQL" /run/mysqld/mysqld-init.pid
  systemctl start mysql >/dev/null 2>&1 || /etc/init.d/mysql start >/dev/null 2>&1 || true
fi

mysql -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1 || die "Failed to configure MySQL root password."

log "Creating FTP account (${FTP_USER}) and Laravel Go workspace directories"
install -d -m 2775 "$WEB_ROOT" "$GO_APPS_ROOT"
if ! id "$FTP_USER" >/dev/null 2>&1; then
  useradd -M -d "$GO_APPS_ROOT" -s /usr/sbin/nologin "$FTP_USER"
else
  usermod -d "$GO_APPS_ROOT" "$FTP_USER" || true
fi
echo "${FTP_USER}:${FTP_PASS}" | chpasswd
usermod -aG www-data "$FTP_USER"
grep -qxF /usr/sbin/nologin /etc/shells || echo /usr/sbin/nologin >> /etc/shells

chown -R "${FTP_USER}:www-data" "$WEB_ROOT" "$GO_APPS_ROOT"
chmod 2775 "$WEB_ROOT" "$GO_APPS_ROOT"

log "Configuring vsftpd (chrooted to ${GO_APPS_ROOT}; passive ports ${PASSIVE_MIN}-${PASSIVE_MAX})"
cp -n /etc/vsftpd.conf /etc/vsftpd.conf.pre-mini-hosting 2>/dev/null || true
cat > /etc/vsftpd.conf <<VSFTPD
listen=NO
listen_ipv6=YES
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=002
file_open_mode=0664
dirlist_enable=YES
chroot_local_user=YES
allow_writeable_chroot=YES
local_root=${GO_APPS_ROOT}
userlist_enable=NO
pam_service_name=vsftpd
pasv_enable=YES
pasv_min_port=${PASSIVE_MIN}
pasv_max_port=${PASSIVE_MAX}
xferlog_enable=YES
connect_from_port_20=YES
VSFTPD

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "Allowing HTTP (80), FTP (21), and passive ports (${PASSIVE_MIN}:${PASSIVE_MAX}) in UFW"
  ufw allow 80/tcp >/dev/null || true
  ufw allow 21/tcp >/dev/null || true
  ufw allow "${PASSIVE_MIN}:${PASSIVE_MAX}/tcp" >/dev/null || true
fi

log "Installing Laravel Go Application Manager (goapp) & Cron Manager (gocron)"
install -d -m 0755 /etc/go-hosting /var/log/go-apps
chown -R www-data:www-data /var/log/go-apps
touch "$APP_DB" "$CRON_DB"
chmod 0600 "$APP_DB" "$CRON_DB"
touch "$CRON_LOG"
chown www-data:adm "$CRON_LOG"
chmod 0664 "$CRON_LOG"

cat > /usr/local/bin/goapp <<'GOAPP'
#!/usr/bin/env bash
set -Eeuo pipefail

APPS_ROOT="/var/www/go-apps"
DB="/etc/go-hosting/apps.list"
APACHE_DIR="/etc/apache2/go-sites"
LOG_DIR="/var/log/go-apps"
FTP_USER="ftp192"

export GOROOT="/usr/local/go"
export GOPATH="/usr/local/gopath"
export GOMODCACHE="/usr/local/gopath/pkg/mod"
export PATH="/usr/local/go/bin:/usr/local/gopath/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
cat <<'HELP'
Laravel Go Application Manager
  sudo goapp list
  sudo goapp create <app_name> <port> [route_prefix]
      Example: sudo goapp create demo 8081 /demo
      Example: sudo goapp create mainapp 8080 /
  sudo goapp build <app_name>
  sudo goapp deploy <app_name>       (go build + npm build if package.json exists + restart service)
  sudo goapp start|stop|restart|status <app_name>
  sudo goapp logs <app_name>
  sudo goapp remove <app_name>
HELP
}

[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
valid_name(){ [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]]; }
valid_port(){ [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1024 && $1 <= 65535 )); }

build_app() {
  local name="$1" app_dir="${APPS_ROOT}/${name}"
  mkdir -p "${app_dir}/bin"
  if [[ -f "${app_dir}/package.json" ]] && command -v npm >/dev/null 2>&1; then
    echo "Building frontend assets in ${app_dir}..."
    (cd "$app_dir" && npm install --no-audit --no-fund && npm run build) || true
  fi
  echo "Compiling Go binary in ${app_dir}..."
  (
    cd "$app_dir"
    go mod tidy >/dev/null 2>&1 || true
    CGO_ENABLED=0 go build -ldflags="-s -w" -o "${app_dir}/bin/${name}" .
  )
  chown -R "${FTP_USER}:www-data" "${app_dir}/bin"
  chmod 0775 "${app_dir}/bin/${name}"
}

write_vhost() {
  local name="$1" port="$2" prefix="$3" app_dir="${APPS_ROOT}/${name}"
  local conf="${APACHE_DIR}/${name}.conf"
  if [[ "$prefix" == "/" ]]; then
    cat > "$conf" <<EOF
# Managed by goapp for ${name}
Alias /public "${app_dir}/public"
<Directory "${app_dir}/public">
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
</Directory>

ProxyPass /phpmyadmin !
ProxyPass /overview.php !
ProxyPass /public !
ProxyPass /app ws://127.0.0.1:${port}/app
ProxyPassReverse /app ws://127.0.0.1:${port}/app
ProxyPassMatch ^/([^/]+)/(.*)$ http://127.0.0.1:${port}/\$1/\$2
ProxyPass / http://127.0.0.1:${port}/
ProxyPassReverse / http://127.0.0.1:${port}/
EOF
  else
    prefix="/${prefix#/}"
    prefix="${prefix%/}"
    cat > "$conf" <<EOF
# Managed by goapp for ${name}
Alias ${prefix}/public "${app_dir}/public"
<Directory "${app_dir}/public">
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
</Directory>

ProxyPass ${prefix}/public !
ProxyPass ${prefix}/app ws://127.0.0.1:${port}/app
ProxyPassReverse ${prefix}/app ws://127.0.0.1:${port}/app
ProxyPass ${prefix}/ http://127.0.0.1:${port}/
ProxyPassReverse ${prefix}/ http://127.0.0.1:${port}/
EOF
  fi
}

write_service() {
  local name="$1" port="$2" app_dir="${APPS_ROOT}/${name}"
  cat > "/etc/systemd/system/goapp-${name}.service" <<EOF
[Unit]
Description=Laravel Go App (${name})
After=network.target mysql.service

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=${app_dir}
EnvironmentFile=-${app_dir}/.env
Environment=APP_PORT=${port}
Environment=PORT=${port}
ExecStart=${app_dir}/bin/${name}
Restart=always
RestartSec=3
StandardOutput=append:${LOG_DIR}/${name}.log
StandardError=append:${LOG_DIR}/${name}.log

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

cmd="${1:-}"
case "$cmd" in
list)
  printf '%-16s %-8s %-14s %-12s %s\n' APP PORT PREFIX STATUS PATH
  while IFS='|' read -r name port prefix; do
    [[ -n "${name:-}" ]] || continue
    st="$(systemctl is-active "goapp-${name}.service" 2>/dev/null || echo inactive)"
    printf '%-16s %-8s %-14s %-12s %s\n' "$name" "$port" "$prefix" "$st" "${APPS_ROOT}/${name}"
  done < "$DB"
  ;;
create)
  [[ $# -ge 3 && $# -le 4 ]] || { usage; exit 1; }
  name="$2"; port="$3"; prefix="${4:-/$2}"
  valid_name "$name" || { echo "Invalid app name."; exit 1; }
  valid_port "$port" || { echo "Invalid port (1024-65535)."; exit 1; }
  if awk -F'|' -v n="$name" -v p="$port" '$1==n || $2==p {found=1} END {exit !found}' "$DB"; then
    echo "App name or port already registered."
    exit 1
  fi
  app_dir="${APPS_ROOT}/${name}"
  mkdir -p "${app_dir}/bin" "${app_dir}/public" "${app_dir}/routes" "${app_dir}/handlers" "${app_dir}/models" "${app_dir}/storage/logs"

  if [[ ! -f "${app_dir}/go.mod" ]]; then
    cat > "${app_dir}/go.mod" <<EOF
module ${name}

go 1.27
EOF
  fi

  if [[ ! -f "${app_dir}/main.go" ]]; then
    cat > "${app_dir}/main.go" <<EOF
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
	"runtime"
)

func main() {
	port := os.Getenv("APP_PORT")
	if port == "" {
		port = "${port}"
	}
	addr := "127.0.0.1:" + port

	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprintf(w,
			"<!doctype html><html><head><meta charset='utf-8'><title>${name} - Laravel Go</title></head>"+
				"<body style='font-family:sans-serif;padding:2rem'><h1>Laravel Go App: ${name}</h1>"+
				"<p>Running natively on %s/%s (Go %s, port %s)</p></body></html>",
			runtime.GOOS, runtime.GOARCH, runtime.Version(), port,
		)
	})

	log.Printf("Laravel Go app '${name}' listening on http://%s", addr)
	if err := http.ListenAndServe(addr, mux); err != nil {
		log.Fatal(err)
	}
}
EOF
  fi

  if [[ ! -f "${app_dir}/.env" ]]; then
    cat > "${app_dir}/.env" <<EOF
APP_NAME=${name}
APP_ENV=production
APP_PORT=${port}
DB_CONNECTION=mysql
DB_HOST=127.0.0.1
DB_PORT=3306
DB_DATABASE=${name}
DB_USERNAME=root
DB_PASSWORD=m4S8VyVzzrS
DATABASE_URL=mysql://root:m4S8VyVzzrS@127.0.0.1:3306/${name}
EOF
  fi

  chown -R "${FTP_USER}:www-data" "$app_dir"
  find "$app_dir" -type d -exec chmod 2775 {} +
  find "$app_dir" -type f -exec chmod 0664 {} +

  printf '%s|%s|%s\n' "$name" "$port" "$prefix" >> "$DB"
  write_vhost "$name" "$port" "$prefix"
  write_service "$name" "$port"

  build_app "$name"

  systemctl enable --now "goapp-${name}.service"
  apache2ctl configtest && systemctl reload apache2
  echo "App '${name}' is live at prefix '${prefix}' (backend 127.0.0.1:${port})."
  ;;
build|deploy)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  app_dir="${APPS_ROOT}/${name}"
  [[ -f "${app_dir}/go.mod" ]] || { echo "go.mod not found in ${app_dir}"; exit 1; }
  build_app "$name"
  if [[ "$cmd" == "deploy" ]]; then
    systemctl restart "goapp-${name}.service"
    echo "Deployed & restarted goapp-${name}.service"
  fi
  ;;
start|stop|restart|status)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  systemctl "$cmd" "goapp-${name}.service" --no-pager
  ;;
logs)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  touch "${LOG_DIR}/${name}.log"
  tail -n 100 "${LOG_DIR}/${name}.log"
  ;;
remove)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  systemctl disable --now "goapp-${name}.service" 2>/dev/null || true
  rm -f "/etc/systemd/system/goapp-${name}.service" "${APACHE_DIR}/${name}.conf"
  systemctl daemon-reload
  tmp=$(mktemp)
  awk -F'|' -v n="$name" '$1 != n' "$DB" > "$tmp"
  install -o root -g root -m 0600 "$tmp" "$DB"
  rm -f "$tmp"
  apache2ctl configtest && systemctl reload apache2
  echo "Removed service & Apache route for '${name}' (files kept in ${APPS_ROOT}/${name})."
  ;;
*)
  usage; exit 1
  ;;
esac
GOAPP
chmod 0755 /usr/local/bin/goapp

cat > /usr/local/bin/gocron <<'CRON'
#!/usr/bin/env bash
set -Eeuo pipefail
DB="/etc/go-hosting/cron.list"
CRON_FILE="/etc/cron.d/go-hosting"
LOG="/var/log/go-hosting-cron.log"
ROOT="/var/www/go-apps"

usage() {
cat <<'HELP'
Laravel Go Cron / Scheduler Manager
  sudo gocron list
  sudo gocron add NAME "CRON_EXPRESSION" "/var/www/go-apps/myapp/bin/myapp schedule:run"
  sudo gocron run NAME
  sudo gocron enable NAME
  sudo gocron disable NAME
  sudo gocron delete NAME
  sudo gocron logs
  sudo gocron logs-clear
HELP
}
[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
valid_name(){ [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]]; }
sync_cron() {
  local tmp
  tmp=$(mktemp)
  {
    echo 'SHELL=/bin/bash'
    echo 'PATH=/usr/local/go/bin:/usr/local/gopath/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
    while IFS='|' read -r enabled name schedule cmd; do
      [[ "$enabled" == 1 && -n "$name" ]] || continue
      printf '%s www-data %s >> %s 2>&1\n' "$schedule" "$cmd" "$LOG"
    done < "$DB"
  } > "$tmp"
  chmod 0644 "$tmp"
  install -o root -g root -m 0644 "$tmp" "$CRON_FILE"
  rm -f "$tmp"
  systemctl reload cron 2>/dev/null || systemctl restart cron
}
case "${1:-}" in
list)
  printf '%-8s %-16s %-18s %s\n' STATUS NAME SCHEDULE COMMAND
  while IFS='|' read -r enabled name schedule cmd; do
    [[ -n "${name:-}" ]] || continue
    status=OFF; [[ "$enabled" == 1 ]] && status=ON
    printf '%-8s %-16s %-18s %s\n' "$status" "$name" "$schedule" "$cmd"
  done < "$DB"
  ;;
add)
  [[ $# -eq 4 ]] || { usage; exit 1; }
  name="$2"; schedule="$3"; cmd="$4"
  valid_name "$name" || { echo "Invalid job name."; exit 1; }
  [[ "$cmd" == "$ROOT/"* ]] || { echo "Command must point inside $ROOT."; exit 1; }
  if awk -F'|' -v n="$name" '$2 == n {found=1} END {exit !found}' "$DB"; then
    echo "Job already exists."
    exit 1
  fi
  printf '1|%s|%s|%s\n' "$name" "$schedule" "$cmd" >> "$DB"
  sync_cron
  echo "Added: $name"
  ;;
run)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  cmd=$(awk -F'|' -v n="$name" '$2 == n {print $4; exit}' "$DB")
  [[ -n "${cmd:-}" ]] || { echo "Job not found."; exit 1; }
  echo "Running $name ($cmd) as www-data..."
  su -s /bin/bash www-data -c "$cmd" | tee -a "$LOG"
  ;;
enable|disable|delete)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  tmp=$(mktemp); found=0
  while IFS='|' read -r enabled n schedule cmd; do
    [[ -n "${n:-}" ]] || continue
    if [[ "$n" == "$name" ]]; then
      found=1
      case "$1" in
        enable) enabled=1 ;;
        disable) enabled=0 ;;
        delete) continue ;;
      esac
    fi
    printf '%s|%s|%s|%s\n' "$enabled" "$n" "$schedule" "$cmd" >> "$tmp"
  done < "$DB"
  [[ "$found" == 1 ]] || { rm -f "$tmp"; echo "Job not found."; exit 1; }
  install -o root -g root -m 0600 "$tmp" "$DB"; rm -f "$tmp"
  sync_cron
  echo "$1: $name"
  ;;
logs)
  touch "$LOG"; tail -n 100 "$LOG"
  ;;
logs-clear)
  : > "$LOG"; echo "Cron log cleared."
  ;;
*) usage; exit 1 ;;
esac
CRON
chmod 0750 /usr/local/bin/gocron

cat > /etc/logrotate.d/go-hosting <<'LOGROTATE'
/var/log/go-hosting-cron.log /var/log/go-apps/*.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
LOGROTATE

log "Creating overview.php & CLI mh-status / mh-db / mh-update helpers"
cat > "$WEB_ROOT/overview.php" <<'PHP'
<?php
date_default_timezone_set('Asia/Ho_Chi_Minh');

function readSafe($p) { return is_readable($p) ? trim((string)file_get_contents($p)) : ''; }
function cmd($c) { return trim((string)shell_exec($c . ' 2>/dev/null')); }
function active($s) { return cmd('systemctl is-active ' . escapeshellarg($s)) === 'active'; }
function bytes($n) {
    $u = array('B','KB','MB','GB','TB'); $i = 0;
    while ($n >= 1024 && $i < count($u) - 1) { $n /= 1024; $i++; }
    return number_format($n, 2) . ' ' . $u[$i];
}
function h($s) { return htmlspecialchars((string)$s, ENT_QUOTES, 'UTF-8'); }

$ip = isset($_SERVER['SERVER_ADDR']) ? $_SERVER['SERVER_ADDR'] : cmd("hostname -I | awk '{print \$1}'");
$osRelease = '';
if (is_readable('/etc/os-release')) {
    foreach (file('/etc/os-release', FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $ol) {
        if (strpos($ol, 'PRETTY_NAME=') === 0) {
            $osRelease = trim(substr($ol, 12), " \"");
            break;
        }
    }
}
$goVer = cmd('/usr/local/bin/go version');
$nodeVer = cmd('node -v');

$cpu = readSafe('/proc/cpuinfo');
preg_match('/model name\s*:\s*(.+)/', $cpu, $m1);
preg_match('/Hardware\s*:\s*(.+)/', $cpu, $m2);
$cpuModel = isset($m1[1]) ? $m1[1] : (isset($m2[1]) ? $m2[1] : 'ARM64/x86_64 Virtual CPU');
$cores = (int)cmd('nproc');
$load = function_exists('sys_getloadavg') ? sys_getloadavg() : array(0, 0, 0);

$mem = readSafe('/proc/meminfo');
preg_match('/MemTotal:\s+(\d+)/', $mem, $mt);
preg_match('/MemAvailable:\s+(\d+)/', $mem, $ma);
$total = (isset($mt[1]) ? (float)$mt[1] : 0) * 1024;
$available = (isset($ma[1]) ? (float)$ma[1] : 0) * 1024;
$used = max(0, $total - $available);
$ramPct = $total ? round($used / $total * 100, 1) : 0;

$dt = disk_total_space('/'); $df = disk_free_space('/');
$diskUsed = ($dt !== false && $df !== false) ? $dt - $df : 0;
$diskPct = $dt ? round($diskUsed / $dt * 100, 1) : 0;

$apps = array();
if (is_readable('/etc/go-hosting/apps.list')) {
    foreach (file('/etc/go-hosting/apps.list', FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
        $parts = explode('|', $line);
        if (count($parts) >= 3) {
            $apps[] = array(
                'name' => $parts[0],
                'port' => $parts[1],
                'prefix' => $parts[2],
                'running' => active('goapp-' . $parts[0] . '.service'),
            );
        }
    }
}

$services = array('Apache2 Proxy'=>'apache2','MySQL'=>'mysql','vsftpd'=>'vsftpd','Cron'=>'cron');
function badge($v) { return $v ? '<b class="ok">RUNNING</b>' : '<b class="bad">STOPPED</b>'; }
$labels = array('1m','5m','15m');
?>
<!doctype html><html lang="vi"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Laravel Go Hosting Overview (Ubuntu 26.04 / 26.10)</title><style>
*{box-sizing:border-box}body{margin:0;padding:22px;background:#f1f5f9;color:#1e293b;font:14px Arial,sans-serif}
main{max-width:1050px;margin:auto}.head{background:#0f766e;color:white;padding:22px;border-radius:12px;margin-bottom:16px;display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap}
h1{font-size:23px;margin:0 0 8px}h2{font-size:16px;margin:0 0 12px;padding-bottom:10px;border-bottom:1px solid #e2e8f0}
.btn{background:#0284c7;color:white;border:0;padding:8px 14px;border-radius:8px;cursor:pointer;font-weight:600;text-decoration:none;display:inline-block}
.btn:hover{background:#0369a1}
.grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}.card{background:white;padding:18px;border-radius:10px;margin-bottom:14px;box-shadow:0 2px 8px #00000008}
.row{display:flex;justify-content:space-between;gap:10px;padding:9px 0;border-bottom:1px solid #f1f5f9}.row:last-child{border:0}.val{text-align:right;font-weight:600;overflow-wrap:anywhere}
.ok,.bad{font-size:11px;padding:5px 8px;border-radius:15px}.ok{background:#dcfce7;color:#166534}.bad{background:#fee2e2;color:#991b1b}
.bar{height:7px;background:#e2e8f0;border-radius:9px;overflow:hidden;margin:8px 0}.bar i{display:block;height:100%;background:#0284c7}
table{width:100%;border-collapse:collapse}th,td{padding:9px;text-align:left;border-bottom:1px solid #f1f5f9}
footer{text-align:center;color:#64748b;padding:15px;font-size:12px}@media(max-width:680px){body{padding:12px}.grid{grid-template-columns:1fr}}
</style></head><body><main>
<header class="head">
  <div>
    <h1>Laravel Go Hosting Overview</h1>
    IP: <?php echo h($ip); ?> · <?php echo h($osRelease ? $osRelease : 'Ubuntu 26.x'); ?> · <?php echo h($goVer ? $goVer : 'Go 1.27+'); ?> · <?php echo h(date('d/m/Y H:i:s')); ?>
  </div>
  <div>
    <a class="btn" href="/phpmyadmin/" target="_blank">phpMyAdmin</a>
    <button class="btn" onclick="location.reload()">Refresh</button>
  </div>
</header>

<section class="card"><h2>Laravel Go Applications (<?php echo count($apps); ?>)</h2>
<?php if (empty($apps)): ?>
  <div style="color:#64748b">Chưa có ứng dụng Laravel Go nào được tạo. Chạy <code>sudo goapp create myapp 8081 /myapp</code> hoặc upload source vào <code>/var/www/go-apps/</code>.</div>
<?php else: ?>
  <table>
    <thead><tr><th>App</th><th>Port</th><th>Route</th><th>Status</th></tr></thead>
    <tbody>
    <?php foreach ($apps as $a): ?>
      <tr>
        <td><b><?php echo h($a['name']); ?></b></td>
        <td>127.0.0.1:<?php echo h($a['port']); ?></td>
        <td><a href="<?php echo h($a['prefix']); ?>" target="_blank"><?php echo h($a['prefix']); ?></a></td>
        <td><?php echo badge($a['running']); ?></td>
      </tr>
    <?php endforeach; ?>
    </tbody>
  </table>
<?php endif; ?>
</section>

<div class="grid">
<section class="card"><h2>Go & Frontend Toolchain</h2>
<div class="row"><span>Go</span><b class="val"><?php echo h($goVer ? $goVer : 'N/A'); ?></b></div>
<div class="row"><span>Node.js</span><b class="val"><?php echo h($nodeVer ? $nodeVer : 'Not installed'); ?></b></div>
<div class="row"><span>Apps Root</span><b class="val">/var/www/go-apps</b></div>
<div class="row"><span>Reverse Proxy</span><b class="val">Apache2 (HTTP + WS/Reverb)</b></div>
</section>
<section class="card"><h2>CPU</h2>
<div class="row"><span>Model</span><b class="val"><?php echo h($cpuModel); ?></b></div>
<div class="row"><span>Core count</span><b class="val"><?php echo $cores; ?></b></div>
<?php foreach ($load as $i => $v): ?><div class="row"><span>Load average (<?php echo isset($labels[$i]) ? $labels[$i] : $i; ?>)</span><b class="val"><?php echo h(round($v, 2)); ?></b></div><?php endforeach; ?>
</section>
<section class="card"><h2>RAM</h2>
<div class="row"><span>Total</span><b class="val"><?php echo bytes($total); ?></b></div>
<div class="row"><span>Used</span><b class="val"><?php echo bytes($used); ?></b></div>
<div class="row"><span>Available</span><b class="val"><?php echo bytes($available); ?></b></div>
<div class="row"><span>Usage</span><b class="val"><?php echo $ramPct; ?>%</b></div><div class="bar"><i style="width:<?php echo min(100, $ramPct); ?>%"></i></div>
</section>
<section class="card"><h2>Disk /</h2>
<div class="row"><span>Total</span><b class="val"><?php echo bytes($dt ? (float)$dt : 0); ?></b></div>
<div class="row"><span>Used</span><b class="val"><?php echo bytes((float)$diskUsed); ?></b></div>
<div class="row"><span>Free</span><b class="val"><?php echo bytes($df ? (float)$df : 0); ?></b></div>
<div class="row"><span>Usage</span><b class="val"><?php echo $diskPct; ?>%</b></div><div class="bar"><i style="width:<?php echo min(100, $diskPct); ?>%"></i></div>
</section></div>
<section class="card"><h2>System Services</h2>
<?php foreach ($services as $name => $service): ?><div class="row"><span><?php echo h($name); ?></span><?php echo badge(active($service)); ?></div><?php endforeach; ?>
</section><footer>Mini Hosting · Laravel Go Edition · Ubuntu 26.04 / 26.10 · <?php echo date('Y'); ?></footer>
</main></body></html>
PHP
chown "${FTP_USER}:www-data" "$WEB_ROOT/overview.php"
chmod 0664 "$WEB_ROOT/overview.php"

cat > /usr/local/bin/mh-status <<'MHSTATUS'
#!/usr/bin/env bash
set -Eeuo pipefail
IP="$(hostname -I | awk '{print $1}')"
echo "=== LARAVEL GO HOSTING STATUS (${IP}) ==="
for svc in apache2 mysql vsftpd cron; do
  printf "  %-12s : %s\n" "$svc" "$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
done
echo "  go           : $(/usr/local/bin/go version 2>/dev/null || echo missing)"
echo "  node         : $(node -v 2>/dev/null || echo missing)"
echo "  Apps Root    : /var/www/go-apps"
echo "  Overview URL : http://${IP}/overview.php"
echo "  phpMyAdmin   : http://${IP}/phpmyadmin/"
echo "=== REGISTERED LARAVEL GO APPS ==="
/usr/local/bin/goapp list 2>/dev/null || true
MHSTATUS
chmod 0755 /usr/local/bin/mh-status

cat > /usr/local/bin/mh-db <<'MHDB'
#!/usr/bin/env bash
set -Eeuo pipefail
MYSQL_ROOT_PASS="m4S8VyVzzrS"
usage() {
  echo "Usage:"
  echo "  sudo mh-db create <dbname> <dbuser> <dbpass>"
  echo "  sudo mh-db import <dbname> /path/to/file.sql"
  echo "  sudo mh-db export <dbname> /path/to/backup.sql"
}
[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
cmd="${1:-}"
case "$cmd" in
  create)
    [[ $# -eq 4 ]] || { usage; exit 1; }
    db="$2"; usr="$3"; pw="$4"
    mysql -uroot -p"${MYSQL_ROOT_PASS}" <<SQL
CREATE DATABASE IF NOT EXISTS \`${db}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${usr}'@'localhost' IDENTIFIED BY '${pw}';
CREATE USER IF NOT EXISTS '${usr}'@'127.0.0.1' IDENTIFIED BY '${pw}';
GRANT ALL PRIVILEGES ON \`${db}\`.* TO '${usr}'@'localhost';
GRANT ALL PRIVILEGES ON \`${db}\`.* TO '${usr}'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL
    echo "Database '${db}' and user '${usr}' ready."
    ;;
  import)
    [[ $# -eq 3 && -f "$3" ]] || { usage; exit 1; }
    mysql -uroot -p"${MYSQL_ROOT_PASS}" "$2" < "$3"
    echo "Imported $3 into $2."
    ;;
  export)
    [[ $# -eq 3 ]] || { usage; exit 1; }
    mysqldump -uroot -p"${MYSQL_ROOT_PASS}" "$2" > "$3"
    echo "Exported $2 to $3."
    ;;
  *)
    usage; exit 1
    ;;
esac
MHDB
chmod 0755 /usr/local/bin/mh-db

cat > /usr/local/bin/mh-update <<'MHUPDATE'
#!/usr/bin/env bash
set -Eeuo pipefail

REPO_RAW_BASE="${MH_REPO_RAW_BASE:-https://raw.githubusercontent.com/xuanhuytkv/panel/main}"
SCRIPT_NAME="installpanel-laravelgo-u26-arm-amd.sh"
INSTALL_DIR="/usr/local/src/mini-hosting-go"
TARGET_SCRIPT="${INSTALL_DIR}/${SCRIPT_NAME}"

usage() {
cat <<'HELP'
Mini Hosting Laravel Go - Download / Update / Upgrade Helper (Ubuntu 26.04 / 26.10)
  sudo mh-update download [raw_url]     Download script file to /usr/local/src/mini-hosting-go/
  sudo mh-update update [raw_url]       Pull/download latest script & check syntax
  sudo mh-update upgrade [raw_url]      Download latest script, run installer, & restart services
  sudo mh-update run [raw_url]          Download latest script & execute immediately
  sudo mh-update set-repo <raw_base_url> Save default GitHub raw base URL
HELP
}

[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
mkdir -p "$INSTALL_DIR" /etc/go-hosting
CFG_FILE="/etc/go-hosting/repo.conf"
if [[ -f "$CFG_FILE" ]]; then
  source "$CFG_FILE"
fi

resolve_url() {
  local arg="${1:-}"
  if [[ -n "$arg" ]]; then
    if [[ "$arg" == http://* || "$arg" == https://* ]]; then
      printf '%s\n' "$arg"
    else
      printf '%s/%s\n' "${arg%/}" "$SCRIPT_NAME"
    fi
  else
    printf '%s/%s\n' "${REPO_RAW_BASE%/}" "$SCRIPT_NAME"
  fi
}

download_script() {
  local url="$1" tmp
  tmp="$(mktemp /tmp/mh-go-XXXXXX.sh)"
  echo "Downloading from: ${url}"
  curl -fSL --retry 3 --connect-timeout 15 "$url" -o "$tmp"
  sed -i 's/\r$//' "$tmp"
  head -n 2 "$tmp" | grep -qE '^#!/usr/bin/env bash|^#!/bin/bash' || {
    rm -f "$tmp"
    echo "Downloaded content is not a valid bash script (check GitHub raw URL / branch / visibility)."
    exit 1
  }
  bash -n "$tmp"
  install -o root -g root -m 0755 "$tmp" "$TARGET_SCRIPT"
  ln -sfn "$TARGET_SCRIPT" "/usr/local/bin/${SCRIPT_NAME}"
  rm -f "$tmp"
  echo "Saved & verified: ${TARGET_SCRIPT}"
}

cmd="${1:-}"
case "$cmd" in
  set-repo)
    [[ $# -eq 2 ]] || { usage; exit 1; }
    clean_base="${2%/}"
    clean_base="${clean_base%/${SCRIPT_NAME}}"
    printf 'REPO_RAW_BASE="%s"\n' "$clean_base" > "$CFG_FILE"
    chmod 0600 "$CFG_FILE"
    echo "Saved default repo base: ${clean_base}"
    ;;
  download|update)
    url="$(resolve_url "${2:-}")"
    download_script "$url"
    ;;
  run)
    url="$(resolve_url "${2:-}")"
    download_script "$url"
    bash "$TARGET_SCRIPT"
    ;;
  upgrade)
    url="$(resolve_url "${2:-}")"
    download_script "$url"
    echo "Running installer upgrade..."
    bash "$TARGET_SCRIPT"
    systemctl restart apache2 vsftpd 2>/dev/null || true
    /usr/local/bin/mh-status || true
    ;;
  *)
    usage; exit 1
    ;;
esac
MHUPDATE
chmod 0755 /usr/local/bin/mh-update

log "Enabling and restarting core services"
printf "ServerName localhost\n" > /etc/apache2/conf-available/servername.conf
a2enconf servername >/dev/null
systemctl enable --now mysql apache2 vsftpd cron
apache2ctl configtest
systemctl restart apache2
systemctl restart vsftpd

log "Installation complete"
IP="$(hostname -I | awk '{print $1}')"
cat <<EOF

====================================================
 MINI HOSTING INSTALLED (Laravel Go on Ubuntu 26.04 / 26.10)
====================================================
Architecture : ${ARCH}
Go Version   : $(/usr/local/bin/go version)
Node Version : $(node -v 2>/dev/null || echo N/A)
Overview     : http://${IP}/overview.php
phpMyAdmin   : http://${IP}/phpmyadmin/
Apps Root    : ${GO_APPS_ROOT}

FTP host     : ${IP}
FTP port     : 21
FTP user     : ${FTP_USER}
FTP password : ${FTP_PASS}
Passive ports: ${PASSIVE_MIN}-${PASSIVE_MAX}

MySQL user   : root
MySQL pass   : ${MYSQL_ROOT_PASS}

App manager  : sudo goapp {list|create|build|deploy|restart|logs|remove}
Cron manager : sudo gocron {list|add|run|enable|disable|delete|logs}
Host status  : mh-status
DB manager   : sudo mh-db {create|import|export}
Update/Upgr  : sudo mh-update {download|update|upgrade|run|set-repo}
====================================================
EOF
