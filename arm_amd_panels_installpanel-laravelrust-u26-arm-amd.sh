#!/usr/bin/env bash
# Mini Hosting Panel Installer for Laravel Rust (<?php echo h($osRelease ? $osRelease : 'Ubuntu 26.x'); ?> - amd64/arm64)
# Stack: Rust (rustup stable + cargo), Apache2 (Reverse Proxy + WebSockets),
# MySQL 8.x/8.4+, phpMyAdmin (via lightweight PHP CLI/FPM or standalone), vsftpd,
# systemd app runner (rustapp), rustcron, overview.php / status dashboard, and CLI helpers.
set -Eeuo pipefail
umask 022

FTP_USER="ftp192"
FTP_PASS="123456"
MYSQL_ROOT_PASS="m4S8VyVzzrS"
WEB_ROOT="/var/www/html"
RUST_APPS_ROOT="/var/www/rust-apps"
PASSIVE_MIN="40000"
PASSIVE_MAX="40100"
CRON_DB="/etc/rust-hosting/cron.list"
CRON_FILE="/etc/cron.d/rust-hosting"
CRON_LOG="/var/log/rust-hosting-cron.log"
APP_DB="/etc/rust-hosting/apps.list"
RUSTUP_HOME="/usr/local/rustup"
CARGO_HOME="/usr/local/cargo"

log(){ printf '\n\033[1;34m[MINI-HOSTING-RUST]\033[0m %s\n' "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
trap 'echo "Installation failed at line $LINENO. Check the error above." >&2' ERR

[[ $EUID -eq 0 ]] || die "Run: sudo bash installpanel-laravelrust-u26-arm-amd.sh"
[[ -r /etc/os-release ]] || die "Cannot detect operating system."
source /etc/os-release
[[ "${ID:-}" == ubuntu && ( "${VERSION_ID:-}" == "26.04" || "${VERSION_ID:-}" == "26.10" ) ]] || die "Requires Ubuntu 26.04 / 26.10 or 26.10 (found: ${ID:-unknown} ${VERSION_ID:-unknown})."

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

log "Installing system build toolchain, OpenSSL/MySQL/SQLite/PostgreSQL dev headers, Apache2, MySQL, vsftpd, cron & PHP (for phpMyAdmin/overview)"
echo "phpmyadmin phpmyadmin/dbconfig-install boolean false" | debconf-set-selections
echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2" | debconf-set-selections

CORE_PKGS=(
  apache2 mysql-server vsftpd cron logrotate
  php php-mysql php-mbstring php-xml php-curl php-zip php-gd php-intl php-bcmath
  build-essential gcc g++ clang lld llvm make cmake ninja-build pkg-config
  libssl-dev libmysqlclient-dev libpq-dev libsqlite3-dev
  zlib1g-dev libbz2-dev liblzma-dev libzstd-dev
  libcurl4-openssl-dev libxml2-dev libonig-dev
  git curl wget ca-certificates unzip tar jq ripgrep
)
apt-get install -y --no-install-recommends "${CORE_PKGS[@]}"

# Optional packages that may have different names/availability between 26.04 and 26.10
for opt_pkg in php-fpm phpmyadmin fd-find supervisor; do
  apt-get install -y --no-install-recommends "$opt_pkg" >/dev/null 2>&1 || true
done

log "Installing Rust toolchain (rustup stable, cargo, clippy, rustfmt) system-wide into ${CARGO_HOME}"
export RUSTUP_HOME CARGO_HOME
mkdir -p "$RUSTUP_HOME" "$CARGO_HOME"

if [[ ! -x "${CARGO_HOME}/bin/rustup" ]]; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile default --no-modify-path
fi

"${CARGO_HOME}/bin/rustup" toolchain install stable
"${CARGO_HOME}/bin/rustup" default stable
"${CARGO_HOME}/bin/rustup" component add clippy rustfmt

cat > /etc/profile.d/rust-hosting.sh <<EOF
export RUSTUP_HOME="${RUSTUP_HOME}"
export CARGO_HOME="${CARGO_HOME}"
export PATH="${CARGO_HOME}/bin:\$PATH"
EOF
chmod 0644 /etc/profile.d/rust-hosting.sh

for bin in rustup cargo rustc cargo-clippy cargo-fmt rustfmt; do
  if [[ -x "${CARGO_HOME}/bin/${bin}" ]]; then
    ln -sfn "${CARGO_HOME}/bin/${bin}" "/usr/local/bin/${bin}"
  fi
done

log "Installing essential Cargo utilities for Laravel Rust workflows (cargo-watch, sqlx-cli, sea-orm-cli)"
"${CARGO_HOME}/bin/cargo" install cargo-watch --locked || true
"${CARGO_HOME}/bin/cargo" install sqlx-cli --no-default-features --features rustls,mysql,sqlite,postgres --locked || true

log "Configuring Apache2 Reverse Proxy (HTTP, WebSockets, Static Assets + PHP FPM for phpMyAdmin/Overview)"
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

install -d -m 0755 /etc/apache2/rust-sites
cat > /etc/apache2/sites-available/000-default.conf <<'APACHE'
<VirtualHost *:80>
    ServerAdmin webmaster@localhost
    DocumentRoot /var/www/html

    <Directory /var/www/html>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    # Proxy headers for Laravel Rust apps (Axum / Actix / Loco / custom Rust backend)
    ProxyPreserveHost On
    RequestHeader set X-Forwarded-Proto "http"
    RequestHeader set X-Forwarded-Port "80"

    # Include dynamic app routes managed by rustapp
    IncludeOptional /etc/apache2/rust-sites/*.conf

    DirectoryIndex index.php index.html
    ErrorLog ${APACHE_LOG_DIR}/error.log
    CustomLog ${APACHE_LOG_DIR}/access.log combined
</VirtualHost>
APACHE

log "Configuring MySQL root password & native/caching_sha2 compatibility"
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

log "Creating FTP account (${FTP_USER}) and Laravel Rust workspace directories"
install -d -m 2775 "$WEB_ROOT" "$RUST_APPS_ROOT"
if ! id "$FTP_USER" >/dev/null 2>&1; then
  useradd -M -d "$RUST_APPS_ROOT" -s /usr/sbin/nologin "$FTP_USER"
else
  usermod -d "$RUST_APPS_ROOT" "$FTP_USER" || true
fi
echo "${FTP_USER}:${FTP_PASS}" | chpasswd
usermod -aG www-data "$FTP_USER"
grep -qxF /usr/sbin/nologin /etc/shells || echo /usr/sbin/nologin >> /etc/shells

chown -R "${FTP_USER}:www-data" "$WEB_ROOT" "$RUST_APPS_ROOT"
chmod 2775 "$WEB_ROOT" "$RUST_APPS_ROOT"

log "Configuring vsftpd (chrooted to ${RUST_APPS_ROOT}; passive ports ${PASSIVE_MIN}-${PASSIVE_MAX})"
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
local_root=${RUST_APPS_ROOT}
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

log "Installing Laravel Rust Application Manager (rustapp) & Cron Manager (rustcron)"
install -d -m 0755 /etc/rust-hosting /var/log/rust-apps
chown -R www-data:www-data /var/log/rust-apps
touch "$APP_DB" "$CRON_DB"
chmod 0600 "$APP_DB" "$CRON_DB"
touch "$CRON_LOG"
chown www-data:adm "$CRON_LOG"
chmod 0664 "$CRON_LOG"

cat > /usr/local/bin/rustapp <<'RUSTAPP'
#!/usr/bin/env bash
set -Eeuo pipefail

APPS_ROOT="/var/www/rust-apps"
DB="/etc/rust-hosting/apps.list"
APACHE_DIR="/etc/apache2/rust-sites"
LOG_DIR="/var/log/rust-apps"
FTP_USER="ftp192"

export RUSTUP_HOME="/usr/local/rustup"
export CARGO_HOME="/usr/local/cargo"
export PATH="/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
cat <<'HELP'
Laravel Rust Application Manager
  sudo rustapp list
  sudo rustapp create <app_name> <port> [route_prefix]
      Example: sudo rustapp create demo 8081 /demo
      Example: sudo rustapp create mainapp 8080 /
  sudo rustapp build <app_name>
  sudo rustapp deploy <app_name>       (cargo build --release + restart service)
  sudo rustapp start|stop|restart|status <app_name>
  sudo rustapp logs <app_name>
  sudo rustapp remove <app_name>
HELP
}

[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
valid_name(){ [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]]; }
valid_port(){ [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1024 && $1 <= 65535 )); }

write_vhost() {
  local name="$1" port="$2" prefix="$3" app_dir="${APPS_ROOT}/${name}"
  local conf="${APACHE_DIR}/${name}.conf"
  if [[ "$prefix" == "/" ]]; then
    cat > "$conf" <<EOF
# Managed by rustapp for ${name}
Alias /public "${app_dir}/public"
<Directory "${app_dir}/public">
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
</Directory>

ProxyPass /phpmyadmin !
ProxyPass /overview.php !
ProxyPass /public !
ProxyPassMatch ^/([^/]+)/(.*)$ http://127.0.0.1:${port}/\$1/\$2
ProxyPass / http://127.0.0.1:${port}/
ProxyPassReverse / http://127.0.0.1:${port}/
EOF
  else
    prefix="/${prefix#/}"
    prefix="${prefix%/}"
    cat > "$conf" <<EOF
# Managed by rustapp for ${name}
Alias ${prefix}/public "${app_dir}/public"
<Directory "${app_dir}/public">
    Options -Indexes +FollowSymLinks
    AllowOverride All
    Require all granted
</Directory>

ProxyPass ${prefix}/public !
ProxyPass ${prefix}/ http://127.0.0.1:${port}/
ProxyPassReverse ${prefix}/ http://127.0.0.1:${port}/
EOF
  fi
}

write_service() {
  local name="$1" port="$2" app_dir="${APPS_ROOT}/${name}"
  cat > "/etc/systemd/system/rustapp-${name}.service" <<EOF
[Unit]
Description=Laravel Rust App (${name})
After=network.target mysql.service

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=${app_dir}
EnvironmentFile=-${app_dir}/.env
Environment=APP_PORT=${port}
Environment=PORT=${port}
Environment=RUST_LOG=info
ExecStart=${app_dir}/target/release/${name}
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
    st="$(systemctl is-active "rustapp-${name}.service" 2>/dev/null || echo inactive)"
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
  mkdir -p "${app_dir}/src" "${app_dir}/public" "${app_dir}/resources/views" "${app_dir}/storage/logs"

  if [[ ! -f "${app_dir}/Cargo.toml" ]]; then
    cat > "${app_dir}/Cargo.toml" <<EOF
[package]
name = "${name}"
version = "0.1.0"
edition = "2021"

[dependencies]
tokio = { version = "1", features = ["full"] }
EOF
  fi

  if [[ ! -f "${app_dir}/src/main.rs" ]]; then
    cat > "${app_dir}/src/main.rs" <<EOF
use std::env;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let port = env::var("APP_PORT").unwrap_or_else(|_| "${port}".to_string());
    let addr = format!("127.0.0.1:{}", port);
    let listener = TcpListener::bind(&addr).await?;
    println!("Laravel Rust app '${name}' listening on http://{}", addr);

    loop {
        let (mut socket, _) = listener.accept().await?;
        tokio::spawn(async move {
            let mut buf = [0u8; 1024];
            let _ = socket.read(&mut buf).await;
            let body = format!(
                "<!doctype html><html><head><meta charset='utf-8'><title>${name} - Laravel Rust</title></head>\
                <body style='font-family:sans-serif;padding:2rem'><h1>Laravel Rust App: ${name}</h1>\
                <p>Running natively on <?php echo h($osRelease ? $osRelease : 'Ubuntu 26.x'); ?> (port {})</p></body></html>",
                port
            );
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = socket.write_all(resp.as_bytes()).await;
        });
    }
}
EOF
  fi

  if [[ ! -f "${app_dir}/.env" ]]; then
    cat > "${app_dir}/.env" <<EOF
APP_NAME=${name}
APP_ENV=production
APP_PORT=${port}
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

  echo "Building initial release binary for ${name}..."
  (cd "$app_dir" && cargo build --release)
  chown -R "${FTP_USER}:www-data" "${app_dir}/target"

  systemctl enable --now "rustapp-${name}.service"
  apache2ctl configtest && systemctl reload apache2
  echo "App '${name}' is live at prefix '${prefix}' (backend 127.0.0.1:${port})."
  ;;
build|deploy)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  app_dir="${APPS_ROOT}/${name}"
  [[ -f "${app_dir}/Cargo.toml" ]] || { echo "Cargo.toml not found in ${app_dir}"; exit 1; }
  echo "Building release binary in ${app_dir}..."
  (cd "$app_dir" && cargo build --release)
  chown -R "${FTP_USER}:www-data" "${app_dir}/target"
  if [[ "$cmd" == "deploy" ]]; then
    systemctl restart "rustapp-${name}.service"
    echo "Deployed & restarted rustapp-${name}.service"
  fi
  ;;
start|stop|restart|status)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  systemctl "$cmd" "rustapp-${name}.service" --no-pager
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
  systemctl disable --now "rustapp-${name}.service" 2>/dev/null || true
  rm -f "/etc/systemd/system/rustapp-${name}.service" "${APACHE_DIR}/${name}.conf"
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
RUSTAPP
chmod 0755 /usr/local/bin/rustapp

cat > /usr/local/bin/rustcron <<'CRON'
#!/usr/bin/env bash
set -Eeuo pipefail
DB="/etc/rust-hosting/cron.list"
CRON_FILE="/etc/cron.d/rust-hosting"
LOG="/var/log/rust-hosting-cron.log"
ROOT="/var/www/rust-apps"

usage() {
cat <<'HELP'
Laravel Rust Cron / Scheduler Manager
  sudo rustcron list
  sudo rustcron add NAME "CRON_EXPRESSION" "/var/www/rust-apps/myapp/target/release/myapp schedule:run"
  sudo rustcron run NAME
  sudo rustcron enable NAME
  sudo rustcron disable NAME
  sudo rustcron delete NAME
  sudo rustcron logs
  sudo rustcron logs-clear
HELP
}
[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
valid_name(){ [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]]; }
sync_cron() {
  local tmp
  tmp=$(mktemp)
  {
    echo 'SHELL=/bin/bash'
    echo 'PATH=/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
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
chmod 0750 /usr/local/bin/rustcron

cat > /etc/logrotate.d/rust-hosting <<'LOGROTATE'
/var/log/rust-hosting-cron.log /var/log/rust-apps/*.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
LOGROTATE

log "Creating overview.php & CLI mh-status / mh-db helpers"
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
$rustcVer = cmd('/usr/local/bin/rustc --version');
$cargoVer = cmd('/usr/local/bin/cargo --version');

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
if (is_readable('/etc/rust-hosting/apps.list')) {
    foreach (file('/etc/rust-hosting/apps.list', FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
        $parts = explode('|', $line);
        if (count($parts) >= 3) {
            $apps[] = array(
                'name' => $parts[0],
                'port' => $parts[1],
                'prefix' => $parts[2],
                'running' => active('rustapp-' . $parts[0] . '.service'),
            );
        }
    }
}

$services = array('Apache2 Proxy'=>'apache2','MySQL'=>'mysql','vsftpd'=>'vsftpd','Cron'=>'cron');
function badge($v) { return $v ? '<b class="ok">RUNNING</b>' : '<b class="bad">STOPPED</b>'; }
$labels = array('1m','5m','15m');
?>
<!doctype html><html lang="vi"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Laravel Rust Hosting Overview (Ubuntu 26.04 / 26.10 / 26.10)</title><style>
*{box-sizing:border-box}body{margin:0;padding:22px;background:#f1f5f9;color:#1e293b;font:14px Arial,sans-serif}
main{max-width:1050px;margin:auto}.head{background:#7c2d12;color:white;padding:22px;border-radius:12px;margin-bottom:16px;display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap}
h1{font-size:23px;margin:0 0 8px}h2{font-size:16px;margin:0 0 12px;padding-bottom:10px;border-bottom:1px solid #e2e8f0}
.btn{background:#ea580c;color:white;border:0;padding:8px 14px;border-radius:8px;cursor:pointer;font-weight:600;text-decoration:none;display:inline-block}
.btn:hover{background:#c2410c}
.grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}.card{background:white;padding:18px;border-radius:10px;margin-bottom:14px;box-shadow:0 2px 8px #00000008}
.row{display:flex;justify-content:space-between;gap:10px;padding:9px 0;border-bottom:1px solid #f1f5f9}.row:last-child{border:0}.val{text-align:right;font-weight:600;overflow-wrap:anywhere}
.ok,.bad{font-size:11px;padding:5px 8px;border-radius:15px}.ok{background:#dcfce7;color:#166534}.bad{background:#fee2e2;color:#991b1b}
.bar{height:7px;background:#e2e8f0;border-radius:9px;overflow:hidden;margin:8px 0}.bar i{display:block;height:100%;background:#ea580c}
table{width:100%;border-collapse:collapse}th,td{padding:9px;text-align:left;border-bottom:1px solid #f1f5f9}
footer{text-align:center;color:#64748b;padding:15px;font-size:12px}@media(max-width:680px){body{padding:12px}.grid{grid-template-columns:1fr}}
</style></head><body><main>
<header class="head">
  <div>
    <h1>Laravel Rust Hosting Overview</h1>
    IP: <?php echo h($ip); ?> · <?php echo h($osRelease ? $osRelease : 'Ubuntu 26.x'); ?> · <?php echo h($rustcVer ? $rustcVer : 'Rust'); ?> · <?php echo h(date('d/m/Y H:i:s')); ?>
  </div>
  <div>
    <a class="btn" href="/phpmyadmin/" target="_blank">phpMyAdmin</a>
    <button class="btn" onclick="location.reload()">Refresh</button>
  </div>
</header>

<section class="card"><h2>Laravel Rust Applications (<?php echo count($apps); ?>)</h2>
<?php if (empty($apps)): ?>
  <div style="color:#64748b">Chưa có ứng dụng Rust nào được tạo. Chạy <code>sudo rustapp create myapp 8081 /myapp</code> hoặc upload source vào <code>/var/www/rust-apps/</code>.</div>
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
<section class="card"><h2>Rust Toolchain</h2>
<div class="row"><span>rustc</span><b class="val"><?php echo h($rustcVer ? $rustcVer : 'N/A'); ?></b></div>
<div class="row"><span>cargo</span><b class="val"><?php echo h($cargoVer ? $cargoVer : 'N/A'); ?></b></div>
<div class="row"><span>Apps Root</span><b class="val">/var/www/rust-apps</b></div>
<div class="row"><span>Reverse Proxy</span><b class="val">Apache2 (HTTP + WS)</b></div>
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
</section><footer>Mini Hosting · Laravel Rust Edition · Ubuntu 26.04 / 26.10 · <?php echo date('Y'); ?></footer>
</main></body></html>
PHP
chown "${FTP_USER}:www-data" "$WEB_ROOT/overview.php"
chmod 0664 "$WEB_ROOT/overview.php"

cat > /usr/local/bin/mh-status <<'MHSTATUS'
#!/usr/bin/env bash
set -Eeuo pipefail
IP="$(hostname -I | awk '{print $1}')"
echo "=== LARAVEL RUST HOSTING STATUS (${IP}) ==="
for svc in apache2 mysql vsftpd cron; do
  printf "  %-12s : %s\n" "$svc" "$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
done
echo "  rustc        : $(/usr/local/bin/rustc --version 2>/dev/null || echo missing)"
echo "  cargo        : $(/usr/local/bin/cargo --version 2>/dev/null || echo missing)"
echo "  Apps Root    : /var/www/rust-apps"
echo "  Overview URL : http://${IP}/overview.php"
echo "  phpMyAdmin   : http://${IP}/phpmyadmin/"
echo "=== REGISTERED RUST APPS ==="
/usr/local/bin/rustapp list 2>/dev/null || true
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
 MINI HOSTING INSTALLED (Laravel Rust on Ubuntu 26.04 / 26.10)
====================================================
Architecture : ${ARCH}
Rustc        : $(/usr/local/bin/rustc --version)
Cargo        : $(/usr/local/bin/cargo --version)
Overview     : http://${IP}/overview.php
phpMyAdmin   : http://${IP}/phpmyadmin/
Apps Root    : ${RUST_APPS_ROOT}

FTP host     : ${IP}
FTP port     : 21
FTP user     : ${FTP_USER}
FTP password : ${FTP_PASS}
Passive ports: ${PASSIVE_MIN}-${PASSIVE_MAX}

MySQL user   : root
MySQL pass   : ${MYSQL_ROOT_PASS}

App manager  : sudo rustapp {list|create|build|deploy|restart|logs|remove}
Cron manager : sudo rustcron {list|add|run|enable|disable|delete|logs}
Host status  : mh-status
DB manager   : sudo mh-db {create|import|export}
====================================================
EOF
