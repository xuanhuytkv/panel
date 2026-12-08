#!/usr/bin/env bash
# Mini Hosting installer for Ubuntu 26.04 LTS / 26.10 (amd64/arm64, including Apple Silicon VMs)
# Compiles PHP 8.6 directly from official source (no external PPA required)
# Installs Apache + PHP 8.6 FPM + MySQL + phpMyAdmin + vsftpd + PHP cron manager + overview.php
set -Eeuo pipefail
umask 022

PHP_VER="8.6"
PHP_PREFIX="/usr/local/php86"
PHP_CONF_DIR="/etc/php/8.6"
PHP_SOCK="/run/php/php8.6-fpm.sock"

FTP_USER="ftp192"
FTP_PASS="123456"
MYSQL_ROOT_PASS="m4S8VyVzzrS"
WEB_ROOT="/var/www/html"
PASSIVE_MIN="40000"
PASSIVE_MAX="40100"
CRON_DB="/etc/php-hosting/cron.list"
CRON_FILE="/etc/cron.d/php-hosting"
CRON_LOG="/var/log/php-hosting-cron.log"

log(){ printf '\n\033[1;34m[MINI-HOSTING]\033[0m %s\n' "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
trap 'echo "Installation failed at line $LINENO. Check the error above." >&2' ERR

[[ $EUID -eq 0 ]] || die "Run: sudo bash installpanelphp86-arm-amd.sh"
[[ -r /etc/os-release ]] || die "Cannot detect operating system."
source /etc/os-release
[[ "${ID:-}" == ubuntu && ( "${VERSION_ID:-}" == "26.04" || "${VERSION_ID:-}" == "26.10" ) ]] || die "Requires Ubuntu 26.04 LTS or Ubuntu 26.10."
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

log "Cleaning any broken Ondrej PHP PPA entries if present"
rm -f /etc/apt/sources.list.d/ondrej-ubuntu-php*.list /etc/apt/sources.list.d/ondrej-ubuntu-php*.sources

log "Updating apt metadata"
apt-get update

# Seed phpMyAdmin debconf before installing, to avoid interactive prompts.
echo "phpmyadmin phpmyadmin/dbconfig-install boolean false" | debconf-set-selections
echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2" | debconf-set-selections

log "Installing Apache, MySQL, vsftpd, cron, phpMyAdmin, and PHP 8.6 build dependencies"
apt-get install -y --no-install-recommends \
  apache2 mysql-server vsftpd cron \
  phpmyadmin logrotate curl ca-certificates git \
  build-essential autoconf bison re2c pkg-config \
  libxml2-dev libssl-dev libsqlite3-dev libcurl4-openssl-dev \
  libpng-dev libjpeg-dev libwebp-dev libfreetype6-dev \
  libonig-dev libzip-dev libicu-dev zlib1g-dev libreadline-dev

log "Fetching PHP ${PHP_VER} source code"
BUILD_DIR="/usr/local/src/php-src-86"
export LD_LIBRARY_PATH="${MULTIARCH_LIBDIR}:${LD_LIBRARY_PATH:-}"
export LIBRARY_PATH="${MULTIARCH_LIBDIR}:${LIBRARY_PATH:-}"
rm -rf "$BUILD_DIR"

# Try official PHP-8.6 branch first, fallback to master if branch name differs
if git ls-remote --heads https://github.com/php/php-src.git PHP-8.6 | grep -q PHP-8.6; then
  git clone --depth 1 --branch PHP-8.6 https://github.com/php/php-src.git "$BUILD_DIR"
else
  log "Branch PHP-8.6 not found yet; cloning php-src master (8.6-dev)"
  git clone --depth 1 https://github.com/php/php-src.git "$BUILD_DIR"
fi

log "Building and installing PHP ${PHP_VER} from source (this takes a few minutes)"
cd "$BUILD_DIR"
./buildconf --force
./configure \
  --prefix="${PHP_PREFIX}" \
  --with-config-file-path="${PHP_CONF_DIR}" \
  --with-config-file-scan-dir="${PHP_CONF_DIR}/conf.d" \
  --enable-fpm \
  --with-fpm-user=www-data \
  --with-fpm-group=www-data \
  --enable-mysqlnd \
  --with-mysqli=mysqlnd \
  --with-pdo-mysql=mysqlnd \
  --with-openssl \
  --with-zlib \
  --with-curl \
  --enable-mbstring \
  --with-zip \
  --enable-gd \
  --with-jpeg \
  --with-webp \
  --with-freetype \
  --enable-intl \
  --enable-bcmath \
  --enable-opcache \
  --enable-sockets \
  --enable-pcntl \
  --with-readline

make -j"$(nproc)"
make install

# Symlink binaries so /usr/bin/php8.6 and /usr/sbin/php-fpm8.6 work cleanly
ln -sfn "${PHP_PREFIX}/bin/php" /usr/bin/php8.6
ln -sfn "${PHP_PREFIX}/bin/phpize" /usr/bin/phpize8.6
ln -sfn "${PHP_PREFIX}/bin/php-config" /usr/bin/php-config8.6
ln -sfn "${PHP_PREFIX}/sbin/php-fpm" /usr/sbin/php-fpm8.6

log "Configuring PHP ${PHP_VER} INI and FPM"
install -d -m 0755 "${PHP_CONF_DIR}/conf.d" /run/php
chown www-data:www-data /run/php

cp "${BUILD_DIR}/php.ini-production" "${PHP_CONF_DIR}/php.ini"
set_ini() {
  local key="$1" value="$2" ini="${PHP_CONF_DIR}/php.ini"
  if grep -qE "^[;[:space:]]*${key}[[:space:]]*=" "$ini"; then
    sed -i -E "s|^[;[:space:]]*${key}[[:space:]]*=.*|${key} = ${value}|" "$ini"
  else
    printf '\n%s = %s\n' "$key" "$value" >> "$ini"
  fi
}
set_ini memory_limit 256M
set_ini max_execution_time 120
set_ini max_input_time 120
set_ini upload_max_filesize 64M
set_ini post_max_size 64M
set_ini 'date.timezone' Asia/Ho_Chi_Minh

cat > "${PHP_CONF_DIR}/conf.d/10-opcache.ini" <<'OPCACHE'
zend_extension=opcache
opcache.enable=1
opcache.enable_cli=1
opcache.memory_consumption=128
opcache.interned_strings_buffer=16
opcache.max_accelerated_files=10000
OPCACHE

cat > "${PHP_PREFIX}/etc/php-fpm.conf" <<FPMCONF
[global]
pid = /run/php/php8.6-fpm.pid
error_log = /var/log/php8.6-fpm.log
include=${PHP_PREFIX}/etc/php-fpm.d/*.conf
FPMCONF

install -d -m 0755 "${PHP_PREFIX}/etc/php-fpm.d"
cat > "${PHP_PREFIX}/etc/php-fpm.d/www.conf" <<WWWCONF
[www]
user = www-data
group = www-data
listen = ${PHP_SOCK}
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
pm = dynamic
pm.max_children = 10
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 4
clear_env = no
WWWCONF

cat > /etc/systemd/system/php8.6-fpm.service <<SERVICE
[Unit]
Description=The PHP 8.6 FastCGI Process Manager
After=network.target

[Service]
Type=simple
PIDFile=/run/php/php8.6-fpm.pid
RuntimeDirectory=php
RuntimeDirectoryMode=0755
ExecStart=${PHP_PREFIX}/sbin/php-fpm --nodaemonize --fpm-config ${PHP_PREFIX}/etc/php-fpm.conf
ExecReload=/bin/kill -USR2 \$MAINPID
Restart=on-failure

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload

log "Configuring Apache -> PHP ${PHP_VER} FPM"
a2enmod proxy proxy_fcgi setenvif rewrite headers
cat > /etc/apache2/conf-available/php8.6-fpm.conf <<APACHEFPM
<FilesMatch ".+\.ph(ar|p|tml)$">
    SetHandler "proxy:unix:${PHP_SOCK}|fcgi://localhost"
</FilesMatch>
<FilesMatch ".+\.phps$">
    Require all denied
</FilesMatch>
<FilesMatch "^\.ph(ar|p|ps|tml)$">
    Require all denied
</FilesMatch>
APACHEFPM
a2enconf php8.6-fpm

cat > /etc/apache2/sites-available/000-default.conf <<'APACHE'
<VirtualHost *:80>
    ServerAdmin webmaster@localhost
    DocumentRoot /var/www/html
    <Directory /var/www/html>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>
    DirectoryIndex index.php index.html
    ErrorLog ${APACHE_LOG_DIR}/error.log
    CustomLog ${APACHE_LOG_DIR}/access.log combined
</VirtualHost>
APACHE

log "Configuring MySQL root password"
systemctl enable --now mysql
mysql --protocol=socket -uroot <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED WITH caching_sha2_password BY '${MYSQL_ROOT_PASS}';
FLUSH PRIVILEGES;
SQL

log "Enabling phpMyAdmin Apache configuration"
if [[ -f /etc/phpmyadmin/apache.conf ]]; then
  ln -sfn /etc/phpmyadmin/apache.conf /etc/apache2/conf-available/phpmyadmin.conf
  a2enconf phpmyadmin
else
  echo "WARNING: /etc/phpmyadmin/apache.conf not found; check phpMyAdmin package configuration."
fi

log "Creating FTP account and shared web permissions"
if ! id "$FTP_USER" >/dev/null 2>&1; then
  useradd -M -d "$WEB_ROOT" -s /usr/sbin/nologin "$FTP_USER"
fi
echo "${FTP_USER}:${FTP_PASS}" | chpasswd
usermod -aG www-data "$FTP_USER"
grep -qxF /usr/sbin/nologin /etc/shells || echo /usr/sbin/nologin >> /etc/shells

chown -R "${FTP_USER}:www-data" "$WEB_ROOT"
find "$WEB_ROOT" -type d -exec chmod 2775 {} +
find "$WEB_ROOT" -type f -exec chmod 0664 {} +

log "Configuring vsftpd (plain FTP; passive ports ${PASSIVE_MIN}-${PASSIVE_MAX})"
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
local_root=${WEB_ROOT}
userlist_enable=NO
pam_service_name=vsftpd
pasv_enable=YES
pasv_min_port=${PASSIVE_MIN}
pasv_max_port=${PASSIVE_MAX}
xferlog_enable=YES
connect_from_port_20=YES
VSFTPD

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "UFW is active; allowing HTTP, FTP (21), and passive ports (${PASSIVE_MIN}:${PASSIVE_MAX})"
  ufw allow 80/tcp >/dev/null || true
  ufw allow 21/tcp >/dev/null || true
  ufw allow "${PASSIVE_MIN}:${PASSIVE_MAX}/tcp" >/dev/null || true
fi

log "Installing phpcron command"
install -d -m 0755 /etc/php-hosting
touch "$CRON_DB"
chmod 0600 "$CRON_DB"
touch "$CRON_LOG"
chown www-data:adm "$CRON_LOG"
chmod 0664 "$CRON_LOG"

cat > /usr/local/bin/phpcron <<'CRON'
#!/usr/bin/env bash
set -Eeuo pipefail
PHP_BIN="/usr/bin/php8.6"
DB="/etc/php-hosting/cron.list"
CRON_FILE="/etc/cron.d/php-hosting"
LOG="/var/log/php-hosting-cron.log"
ROOT="/var/www/html"

usage() {
cat <<'HELP'
PHP Cron Manager (PHP 8.6)
  sudo phpcron list
  sudo phpcron add NAME "CRON_EXPRESSION" /var/www/html/script.php
  sudo phpcron run NAME
  sudo phpcron enable NAME
  sudo phpcron disable NAME
  sudo phpcron delete NAME
  sudo phpcron logs
  sudo phpcron logs-clear
HELP
}
[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
valid_name(){ [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]]; }
sync_cron() {
  local tmp
  tmp=$(mktemp)
  {
    echo 'SHELL=/bin/bash'
    echo 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
    while IFS='|' read -r enabled name schedule file; do
      [[ "$enabled" == 1 && -n "$name" ]] || continue
      printf '%s www-data %s %s >> %s 2>&1\n' "$schedule" "$PHP_BIN" "$file" "$LOG"
    done < "$DB"
  } > "$tmp"
  chmod 0644 "$tmp"
  install -o root -g root -m 0644 "$tmp" "$CRON_FILE"
  rm -f "$tmp"
  systemctl reload cron 2>/dev/null || systemctl restart cron
}
case "${1:-}" in
list)
  printf '%-8s %-16s %-18s %s\n' STATUS NAME SCHEDULE FILE
  while IFS='|' read -r enabled name schedule file; do
    [[ -n "${name:-}" ]] || continue
    status=OFF; [[ "$enabled" == 1 ]] && status=ON
    printf '%-8s %-16s %-18s %s\n' "$status" "$name" "$schedule" "$file"
  done < "$DB"
  ;;
add)
  [[ $# -eq 4 ]] || { usage; exit 1; }
  name="$2"; schedule="$3"; file="$4"
  valid_name "$name" || { echo "Invalid job name."; exit 1; }
  [[ "$file" == "$ROOT/"*.php && -f "$file" ]] || { echo "PHP file must exist inside $ROOT."; exit 1; }
  [[ "$file" =~ ^/var/www/html/[a-zA-Z0-9_./-]+\.php$ ]] || { echo "File path contains unsupported characters."; exit 1; }
  [[ "$schedule" =~ ^[0-9A-Za-z*/,\?-]+[[:space:]][0-9A-Za-z*/,\?-]+[[:space:]][0-9A-Za-z*/,\?-]+[[:space:]][0-9A-Za-z*/,\?-]+[[:space:]][0-9A-Za-z*/,\?-]+$ ]] || { echo "Invalid cron expression (five fields required)."; exit 1; }
  if awk -F'|' -v n="$name" '$2 == n {found=1} END {exit !found}' "$DB"; then
    echo "Job already exists."
    exit 1
  fi
  printf '1|%s|%s|%s\n' "$name" "$schedule" "$file" >> "$DB"
  sync_cron
  echo "Added: $name"
  ;;
run)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  file=$(awk -F'|' -v n="$name" '$2 == n {print $4; exit}' "$DB")
  [[ -n "${file:-}" ]] || { echo "Job not found."; exit 1; }
  [[ -f "$file" ]] || { echo "Script not found: $file"; exit 1; }
  echo "Running $name ($file) as www-data..."
  su -s /bin/bash www-data -c "${PHP_BIN} $(printf '%q' "$file")" | tee -a "$LOG"
  ;;
enable|disable|delete)
  [[ $# -eq 2 ]] || { usage; exit 1; }
  name="$2"; valid_name "$name" || exit 1
  tmp=$(mktemp); found=0
  while IFS='|' read -r enabled n schedule file; do
    [[ -n "${n:-}" ]] || continue
    if [[ "$n" == "$name" ]]; then
      found=1
      case "$1" in
        enable) enabled=1 ;;
        disable) enabled=0 ;;
        delete) continue ;;
      esac
    fi
    printf '%s|%s|%s|%s\n' "$enabled" "$n" "$schedule" "$file" >> "$tmp"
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
chmod 0750 /usr/local/bin/phpcron

cat > /etc/logrotate.d/php-hosting <<'LOGROTATE'
/var/log/php-hosting-cron.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
LOGROTATE

log "Creating overview.php"
cat > "$WEB_ROOT/overview.php" <<'PHP'
<?php
declare(strict_types=1);
date_default_timezone_set('Asia/Ho_Chi_Minh');

function readSafe(string $p): string { return is_readable($p) ? trim((string)file_get_contents($p)) : ''; }
function cmd(string $c): string { return trim((string)shell_exec($c . ' 2>/dev/null')); }
function active(string $s): bool { return cmd('systemctl is-active ' . escapeshellarg($s)) === 'active'; }
function bytes(float $n): string {
    $u=['B','KB','MB','GB','TB']; $i=0;
    while($n>=1024 && $i<count($u)-1){$n/=1024;$i++;}
    return number_format($n,2).' '.$u[$i];
}
function h(string $s): string { return htmlspecialchars($s,ENT_QUOTES,'UTF-8'); }

$ip = $_SERVER['SERVER_ADDR'] ?? cmd("hostname -I | awk '{print \$1}'");
$cpu=readSafe('/proc/cpuinfo');
preg_match('/model name\s*:\s*(.+)/',$cpu,$m1);
preg_match('/Hardware\s*:\s*(.+)/',$cpu,$m2);
$cpuModel=$m1[1]??$m2[1]??'ARM/Virtual CPU';
$cores=(int)cmd('nproc');
$load=sys_getloadavg() ?: [0,0,0];

$mem=readSafe('/proc/meminfo');
preg_match('/MemTotal:\s+(\d+)/',$mem,$mt);
preg_match('/MemAvailable:\s+(\d+)/',$mem,$ma);
$total=(float)($mt[1]??0)*1024; $available=(float)($ma[1]??0)*1024;
$used=max(0,$total-$available); $ramPct=$total?round($used/$total*100,1):0;

$dt=disk_total_space('/'); $df=disk_free_space('/');
$diskUsed=($dt!==false&&$df!==false)?$dt-$df:0; $diskPct=$dt?round($diskUsed/$dt*100,1):0;

$ext=['mysqli','pdo_mysql','mbstring','xml','curl','zip','gd','intl','bcmath','Zend OPcache'];
$services=['Apache'=>'apache2','PHP 8.6 FPM'=>'php8.6-fpm','MySQL'=>'mysql','FTP'=>'vsftpd','Cron'=>'cron'];

$dirs = array_values(array_filter(scandir('/var/www/html') ?: [], static function(string $d): bool {
    return $d !== '.' && $d !== '..' && $d !== 'phpmyadmin' && is_dir('/var/www/html/' . $d);
}));
sort($dirs);

function badge(bool $v): string { return $v?'<b class="ok">RUNNING</b>':'<b class="bad">STOPPED</b>'; }
?>
<!doctype html><html lang="vi"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Mini Hosting Overview (PHP 8.6)</title><style>
*{box-sizing:border-box}body{margin:0;padding:22px;background:#f1f5f9;color:#1e293b;font:14px Arial,sans-serif}
main{max-width:1050px;margin:auto}.head{background:#172554;color:white;padding:22px;border-radius:12px;margin-bottom:16px;display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap}
h1{font-size:23px;margin:0 0 8px}h2{font-size:16px;margin:0 0 12px;padding-bottom:10px;border-bottom:1px solid #e2e8f0}
.btn{background:#2563eb;color:white;border:0;padding:8px 14px;border-radius:8px;cursor:pointer;font-weight:600;text-decoration:none;display:inline-block}
.btn:hover{background:#1d4ed8}
.grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}.card{background:white;padding:18px;border-radius:10px;margin-bottom:14px;box-shadow:0 2px 8px #00000008}
.row{display:flex;justify-content:space-between;gap:10px;padding:9px 0;border-bottom:1px solid #f1f5f9}.row:last-child{border:0}.val{text-align:right;font-weight:600;overflow-wrap:anywhere}
.ok,.bad{font-size:11px;padding:5px 8px;border-radius:15px}.ok{background:#dcfce7;color:#166534}.bad{background:#fee2e2;color:#991b1b}
.bar{height:7px;background:#e2e8f0;border-radius:9px;overflow:hidden;margin:8px 0}.bar i{display:block;height:100%;background:#2563eb}
.tags{display:flex;flex-wrap:wrap;gap:8px}.tag{background:#eff6ff;color:#1d4ed8;padding:6px 12px;border-radius:999px;text-decoration:none;font-weight:600;border:1px solid #bfdbfe}
.tag:hover{background:#dbeafe}
footer{text-align:center;color:#64748b;padding:15px;font-size:12px}@media(max-width:680px){body{padding:12px}.grid{grid-template-columns:1fr}}
</style></head><body><main>
<header class="head">
  <div>
    <h1>Mini Hosting Overview</h1>
    IP: <?=h((string)$ip)?> · Ubuntu · PHP <?=h(PHP_VERSION)?> · <?=h(date('d/m/Y H:i:s'))?>
  </div>
  <div>
    <a class="btn" href="/phpmyadmin/" target="_blank">phpMyAdmin</a>
    <button class="btn" onclick="location.reload()">Refresh</button>
  </div>
</header>

<section class="card"><h2>Sites / Project Folders (<?=count($dirs)?>)</h2>
<?php if(empty($dirs)): ?>
  <div style="color:#64748b">Chưa có thư mục dự án con nào trong /var/www/html. Upload folder qua FTP để chạy tại http://<?=h((string)$ip)?>/&lt;folder&gt;/</div>
<?php else: ?>
  <div class="tags">
    <?php foreach($dirs as $d): ?>
      <a class="tag" href="/<?=rawurlencode($d)?>/" target="_blank">/<?=h($d)?>/</a>
    <?php endforeach; ?>
  </div>
<?php endif; ?>
</section>

<div class="grid">
<section class="card"><h2>PHP 8.6 Core</h2>
<div class="row"><span>Version</span><b class="val"><?=h(PHP_VERSION)?></b></div>
<div class="row"><span>SAPI</span><b class="val"><?=h(PHP_SAPI)?></b></div>
<div class="row"><span>php.ini</span><b class="val"><?=h((string)(php_ini_loaded_file() ?: 'N/A'))?></b></div>
<div class="row"><span>Memory limit</span><b class="val"><?=h((string)ini_get('memory_limit'))?></b></div>
<div class="row"><span>Max execution</span><b class="val"><?=h((string)ini_get('max_execution_time'))?>s</b></div>
<?php foreach($ext as $x): ?><div class="row"><span><?=h($x)?></span><?=badge(extension_loaded($x))?></div><?php endforeach; ?>
</section>
<section class="card"><h2>CPU</h2>
<div class="row"><span>Model</span><b class="val"><?=h($cpuModel)?></b></div>
<div class="row"><span>Core count</span><b class="val"><?=$cores?></b></div>
<?php foreach($load as $i=>$v): ?><div class="row"><span>Load average (<?=['1m','5m','15m'][$i]?>)</span><b class="val"><?=h((string)round($v,2))?></b></div><?php endforeach; ?>
</section>
<section class="card"><h2>RAM</h2>
<div class="row"><span>Total</span><b class="val"><?=bytes($total)?></b></div>
<div class="row"><span>Used</span><b class="val"><?=bytes($used)?></b></div>
<div class="row"><span>Available</span><b class="val"><?=bytes($available)?></b></div>
<div class="row"><span>Usage</span><b class="val"><?=$ramPct?>%</b></div><div class="bar"><i style="width:<?=min(100,$ramPct)?>%"></i></div>
</section>
<section class="card"><h2>Disk /</h2>
<div class="row"><span>Total</span><b class="val"><?=bytes((float)($dt?:0))?></b></div>
<div class="row"><span>Used</span><b class="val"><?=bytes((float)$diskUsed)?></b></div>
<div class="row"><span>Free</span><b class="val"><?=bytes((float)($df?:0))?></b></div>
<div class="row"><span>Usage</span><b class="val"><?=$diskPct?>%</b></div><div class="bar"><i style="width:<?=min(100,$diskPct)?>%"></i></div>
</section></div>
<section class="card"><h2>Service status</h2>
<?php foreach($services as $name=>$service): ?><div class="row"><span><?=h($name)?></span><?=badge(active($service))?></div><?php endforeach; ?>
</section><footer>Mini Hosting · PHP <?=h(PHP_VERSION)?> · <?=date('Y')?></footer>
</main></body></html>
PHP
chown "${FTP_USER}:www-data" "$WEB_ROOT/overview.php"
chmod 0664 "$WEB_ROOT/overview.php"

log "Enabling and restarting services"
printf "ServerName localhost\n" > /etc/apache2/conf-available/servername.conf
a2enconf servername >/dev/null
systemctl enable --now mysql php8.6-fpm apache2 vsftpd cron
systemctl restart php8.6-fpm
apache2ctl configtest
systemctl restart apache2
systemctl restart vsftpd

if update-alternatives --query php >/dev/null 2>&1; then
  update-alternatives --set php /usr/bin/php8.6 || true
else
  ln -sfn /usr/bin/php8.6 /usr/local/bin/php
fi

log "Installation complete"
IP="$(hostname -I | awk '{print $1}')"
cat <<EOF

====================================================
 MINI HOSTING INSTALLED (PHP 8.6 SOURCE BUILD)
====================================================
Architecture : $(dpkg --print-architecture)
PHP binary   : /usr/bin/php8.6 ($(/usr/bin/php8.6 -v | head -n1))
Web          : http://${IP}/
Overview     : http://${IP}/overview.php
phpMyAdmin   : http://${IP}/phpmyadmin/
Web root     : ${WEB_ROOT}

FTP host     : ${IP}
FTP port     : 21
FTP user     : ${FTP_USER}
FTP password : ${FTP_PASS}
Passive ports: ${PASSIVE_MIN}-${PASSIVE_MAX}

MySQL user   : root
MySQL pass   : ${MYSQL_ROOT_PASS}

Cron manager : sudo phpcron list
Run job now  : sudo phpcron run NAME
Cron logs    : sudo phpcron logs
====================================================
EOF
