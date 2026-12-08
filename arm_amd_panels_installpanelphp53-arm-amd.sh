#!/usr/bin/env bash
# Mini Hosting installer for PHP 5.3 on Ubuntu 20.04 LTS (amd64/arm64)
# Builds standalone OpenSSL 1.0.2u into /usr/local/ssl102 for PHP 5.3.29 compatibility,
# updates config.guess/config.sub for aarch64/x86_64, and sets up Apache + FPM + MySQL + phpMyAdmin + vsftpd + phpcron + overview.php
set -Eeuo pipefail
umask 022

PHP_VER="5.3"
PHP_FULL_VER="5.3.29"
PHP_PREFIX="/usr/local/php53"
PHP_CONF_DIR="/etc/php/5.3"
PHP_SOCK="/run/php/php5.3-fpm.sock"

OPENSSL_VER="1.0.2u"
OPENSSL_PREFIX="/usr/local/ssl102"
export LD_LIBRARY_PATH="${MULTIARCH_LIBDIR}:${OPENSSL_PREFIX}/lib:${LD_LIBRARY_PATH:-}"
export LIBRARY_PATH="${MULTIARCH_LIBDIR}:${OPENSSL_PREFIX}/lib:${LIBRARY_PATH:-}"

FTP_USER="ftp192"
FTP_PASS="123456"
MYSQL_ROOT_PASS="m4S8VyVzzrS"
PMA_VER="4.0.10.20"
WEB_ROOT="/var/www/html"
PASSIVE_MIN="40000"
PASSIVE_MAX="40100"
CRON_DB="/etc/php-hosting/cron.list"
CRON_FILE="/etc/cron.d/php-hosting"
CRON_LOG="/var/log/php-hosting-cron.log"

log(){ printf '\n\033[1;34m[MINI-HOSTING-53]\033[0m %s\n' "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
trap 'echo "Installation failed at line $LINENO. Check the error above." >&2' ERR

[[ $EUID -eq 0 ]] || die "Run: sudo bash installpanelphp53-arm-amd.sh"
[[ -r /etc/os-release ]] || die "Cannot detect operating system."
source /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == "20.04" ]] || die "Requires Ubuntu 20.04 LTS (focal)."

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

if [[ "$ARCH" == "arm64" ]]; then
  GNU_TRIPLET="aarch64-unknown-linux-gnu"
  OPENSSL_TARGET="linux-aarch64"
else
  GNU_TRIPLET="x86_64-unknown-linux-gnu"
  OPENSSL_TARGET="linux-x86_64"
fi

export DEBIAN_FRONTEND=noninteractive

log "Updating apt metadata on Ubuntu 20.04"
apt-get update

echo "phpmyadmin phpmyadmin/dbconfig-install boolean false" | debconf-set-selections
echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2" | debconf-set-selections

log "Installing Apache, MySQL 8.0, vsftpd, cron, and PHP 5.3 build/runtime libraries"
apt-get install -y --no-install-recommends \
  apache2 mysql-server vsftpd cron \
  logrotate curl ca-certificates git unzip bzip2 tar perl \
  build-essential autoconf bison re2c pkg-config autotools-dev \
  libxml2-dev libsqlite3-dev libcurl4-openssl-dev \
  libpng-dev libjpeg-dev libfreetype6-dev \
  libonig-dev libicu-dev zlib1g-dev libreadline-dev \
  libmcrypt-dev libmhash-dev libssl1.1

# Ensure /usr/bin/icu-config exists (PHP 5.3 configure specifically checks /usr/bin/icu-config first)
if [[ ! -x /usr/bin/icu-config ]]; then
  if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists icu-i18n; then
    ICU_VER_FULL="$(pkg-config --modversion icu-i18n)"
    ICU_VER_MAJOR="${ICU_VER_FULL%%.*}"
    ICU_PREFIX="$(pkg-config --variable=prefix icu-i18n)"
    ICU_LIBDIR="$(pkg-config --variable=libdir icu-i18n)"
    ICU_INCLUDEDIR="$(pkg-config --variable=includedir icu-i18n)"
    ICU_LDFLAGS="$(pkg-config --libs icu-i18n icu-io icu-uc 2>/dev/null || echo '-licui18n -licuuc -licudata -licuio')"
    ICU_CPPFLAGS="$(pkg-config --cflags icu-i18n icu-io icu-uc 2>/dev/null || echo "-I${ICU_INCLUDEDIR}")"
    cat > /usr/bin/icu-config <<ICUWRAP
#!/usr/bin/env bash
case "\$1" in
  --version) echo "${ICU_VER_FULL}" ;;
  --nversion) echo "${ICU_VER_MAJOR}" ;;
  --prefix) echo "${ICU_PREFIX}" ;;
  --exec-prefix) echo "${ICU_PREFIX}" ;;
  --libdir) echo "${ICU_LIBDIR}" ;;
  --includedir) echo "${ICU_INCLUDEDIR}" ;;
  --ldflags|--ldflags-libsonly|--ldflags-system) echo "${ICU_LDFLAGS}" ;;
  --cppflags) echo "${ICU_CPPFLAGS}" ;;
  --cxxflags|--cflags) echo "${ICU_CPPFLAGS}" ;;
  --invoke) shift; exec "\$@" ;;
  *) echo "${ICU_PREFIX}" ;;
esac
ICUWRAP
    chmod 0755 /usr/bin/icu-config
    ln -sfn /usr/bin/icu-config /usr/local/bin/icu-config
  fi
fi

[[ -x /usr/bin/icu-config ]] || die "/usr/bin/icu-config is still unavailable after installing libicu-dev."
log "Using icu-config ($(/usr/bin/icu-config --version)) at /usr/bin/icu-config"

CURL_VER="7.88.1"
CURL_PREFIX="/usr/local/curl102"

SRC_DIR="/usr/local/src"
mkdir -p "$SRC_DIR"

log "Building standalone OpenSSL ${OPENSSL_VER} into ${OPENSSL_PREFIX} for PHP 5.3"
cd "$SRC_DIR"
rm -rf "openssl-${OPENSSL_VER}"
OPENSSL_TAR="openssl-${OPENSSL_VER}.tar.gz"
curl -fL "https://www.openssl.org/source/${OPENSSL_TAR}" -o "$OPENSSL_TAR" || \
  curl -fL "https://www.openssl.org/source/old/1.0.2/${OPENSSL_TAR}" -o "$OPENSSL_TAR"
tar -xzf "$OPENSSL_TAR"
cd "openssl-${OPENSSL_VER}"
./Configure "$OPENSSL_TARGET" shared --prefix="${OPENSSL_PREFIX}" --openssldir="${OPENSSL_PREFIX}/ssl"
make -j"$(nproc)"
make install_sw
"${OPENSSL_PREFIX}/bin/openssl" version

log "Building standalone cURL ${CURL_VER} into ${CURL_PREFIX} against OpenSSL ${OPENSSL_VER} (prevents libssl.so.1.1 vs 1.0.0 segfault)"
cd "$SRC_DIR"
rm -rf "curl-${CURL_VER}"
CURL_TAR="curl-${CURL_VER}.tar.gz"
curl -fL "https://curl.se/download/${CURL_TAR}" -o "$CURL_TAR"
tar -xzf "$CURL_TAR"
cd "curl-${CURL_VER}"
CPPFLAGS="-I${OPENSSL_PREFIX}/include" \
LDFLAGS="-L${OPENSSL_PREFIX}/lib -Wl,-rpath,${OPENSSL_PREFIX}/lib" \
./configure \
  --build="${GNU_TRIPLET}" \
  --host="${GNU_TRIPLET}" \
  --prefix="${CURL_PREFIX}" \
  --with-ssl="${OPENSSL_PREFIX}" \
  --without-libpsl \
  --without-nghttp2 \
  --without-brotli \
  --without-zstd \
  --disable-ldap \
  --disable-ldaps
make -j"$(nproc)"
make install
CURL_DIR="${CURL_PREFIX}"
[[ -f "${CURL_DIR}/include/curl/easy.h" ]] || die "Cannot locate curl/easy.h in ${CURL_DIR}"
log "Using cURL directory: ${CURL_DIR}"

log "Fetching PHP ${PHP_FULL_VER} source"
BUILD_DIR="${SRC_DIR}/php-${PHP_FULL_VER}"
rm -rf "$BUILD_DIR"
cd "$SRC_DIR"

PHP_TAR="php-${PHP_FULL_VER}.tar.bz2"
curl -fL "https://museum.php.net/php5/${PHP_TAR}" -o "$PHP_TAR" || \
  curl -fL "https://www.php.net/distributions/${PHP_TAR}" -o "$PHP_TAR"
tar -xjf "$PHP_TAR"
cd "$BUILD_DIR"

log "Updating config.guess and config.sub for ${ARCH} (${GNU_TRIPLET})"
for name in config.guess config.sub; do
  sys_file=""
  for candidate in "/usr/share/misc/${name}" "/usr/share/automake-"*/"${name}"; do
    if [[ -f "$candidate" ]]; then
      sys_file="$candidate"
      break
    fi
  done
  if [[ -n "$sys_file" ]]; then
    find . -name "$name" -exec cp -f "$sys_file" {} +
  else
    curl -fsSL "https://git.savannah.gnu.org/cgit/config.git/plain/${name}" -o "/tmp/${name}" || true
    if [[ -s "/tmp/${name}" ]]; then
      chmod +x "/tmp/${name}"
      find . -name "$name" -exec cp -f "/tmp/${name}" {} +
    fi
  fi
done

log "Applying Ubuntu 20.04 compatibility patches for ext/gd and ext/intl"
python3 - <<'PY'
from pathlib import Path

gd_c = Path("ext/gd/gd.c")
if gd_c.exists():
    txt = gd_c.read_text(encoding="utf-8", errors="ignore")
    txt = txt.replace("gdImagePngCtxEx(im, out, im->save_alpha)", "gdImagePngCtx(im, out)")
    gd_c.write_text(txt, encoding="utf-8")

# ICU 66+ compatibility in ext/intl (C++11, U_NAMESPACE_QUALIFIER, bool/TRUE/FALSE, inline methods)
for p in Path("ext/intl").rglob("*.cpp"):
    txt = p.read_text(encoding="utf-8", errors="ignore")
    shim = """#ifndef U_USING_ICU_NAMESPACE
#define U_USING_ICU_NAMESPACE 0
#endif
#ifndef U_SHOW_CPLUSPLUS_API
#define U_SHOW_CPLUSPLUS_API 1
#endif
#ifndef TRUE
#define TRUE 1
#endif
#ifndef FALSE
#define FALSE 0
#endif
"""
    if "U_USING_ICU_NAMESPACE" not in txt:
        txt = shim + txt
    txt = txt.replace("U_NAMESPACE_QUALIFIER ", "icu::")
    txt = txt.replace("::icu::", "::")
    p.write_text(txt, encoding="utf-8")

for p in Path("ext/intl").rglob("*.h"):
    txt = p.read_text(encoding="utf-8", errors="ignore")
    txt = txt.replace("U_NAMESPACE_QUALIFIER ", "icu::")
    txt = txt.replace("::icu::", "::")
    p.write_text(txt, encoding="utf-8")

# Strip standalone "/usr" token injected into PHP_INTL_CXX_FLAGS during configure
for mk in [Path("Makefile"), Path("ext/intl/Makefile")]:
    if mk.exists():
        mtxt = mk.read_text(encoding="utf-8", errors="ignore")
        mtxt = mtxt.replace(" /usr ", " ")
        mtxt = mtxt.replace("\t/usr ", "\t")
        mk.write_text(mtxt, encoding="utf-8")

print("Applied gd and intl compatibility patches.")
PY

export CFLAGS="-O2 -Wno-implicit-function-declaration -Wno-incompatible-pointer-types -Wno-int-conversion -Wno-discarded-qualifiers"
export CXXFLAGS="-O2 -std=c++11 -DU_USING_ICU_NAMESPACE=0 -DU_SHOW_CPLUSPLUS_API=1"
export LDFLAGS="-Wl,-rpath,${OPENSSL_PREFIX}/lib -Wl,-rpath,${CURL_PREFIX}/lib"

log "Configuring and compiling PHP ${PHP_FULL_VER} with OpenSSL ${OPENSSL_VER}, cURL, FPM and extensions"
./configure \
  --build="${GNU_TRIPLET}" \
  --host="${GNU_TRIPLET}" \
  --prefix="${PHP_PREFIX}" \
  --with-config-file-path="${PHP_CONF_DIR}" \
  --with-config-file-scan-dir="${PHP_CONF_DIR}/conf.d" \
  --enable-fpm \
  --with-fpm-user=www-data \
  --with-fpm-group=www-data \
  --enable-mysqlnd \
  --with-mysqli=mysqlnd \
  --with-pdo-mysql=mysqlnd \
  --with-openssl="${OPENSSL_PREFIX}" \
  --with-zlib \
  --with-curl="${CURL_DIR}" \
  --enable-mbstring \
  --with-mcrypt \
  --with-mhash \
  --enable-zip \
  --enable-gd-native-ttf \
  --with-gd \
  --with-jpeg-dir=/usr \
  --with-freetype-dir=/usr \
  --with-png-dir=/usr \
  --with-zlib-dir=/usr \
  --enable-intl \
  --with-icu-dir=/usr \
  --enable-bcmath \
  --enable-sockets \
  --enable-pcntl \
  --with-readline

python3 - <<'PY'
from pathlib import Path
for mk in [Path("Makefile"), Path("ext/intl/Makefile")]:
    if mk.exists():
        mtxt = mk.read_text(encoding="utf-8", errors="ignore")
        mtxt = mtxt.replace(" /usr ", " ")
        mtxt = mtxt.replace("\t/usr ", "\t")
        mk.write_text(mtxt, encoding="utf-8")
PY

if ! make -j"$(nproc)"; then
  log "Retrying build with -lstdc++ and cleaned intl flags for Ubuntu 20.04 ICU 66"
  if grep -qE "^EXTRA_LIBS[[:space:]]*=" Makefile; then
    sed -i -E "s|^(EXTRA_LIBS[[:space:]]*=.*)|\1 -lstdc++|" Makefile
  fi
  python3 - <<'PY'
from pathlib import Path
for mk in [Path("Makefile"), Path("ext/intl/Makefile")]:
    if mk.exists():
        mtxt = mk.read_text(encoding="utf-8", errors="ignore")
        mtxt = mtxt.replace(" /usr ", " ")
        mtxt = mtxt.replace("\t/usr ", "\t")
        mk.write_text(mtxt, encoding="utf-8")
PY
  if ! make -j"$(nproc)"; then
    log "PHP build still hit an extension issue; retrying with --disable-phar while keeping --enable-intl"
    make distclean || true
    ./configure \
      --build="${GNU_TRIPLET}" \
      --host="${GNU_TRIPLET}" \
      --prefix="${PHP_PREFIX}" \
      --with-config-file-path="${PHP_CONF_DIR}" \
      --with-config-file-scan-dir="${PHP_CONF_DIR}/conf.d" \
      --enable-fpm \
      --with-fpm-user=www-data \
      --with-fpm-group=www-data \
      --enable-mysqlnd \
      --with-mysqli=mysqlnd \
      --with-pdo-mysql=mysqlnd \
      --with-openssl="${OPENSSL_PREFIX}" \
      --with-zlib \
      --with-curl="${CURL_DIR}" \
      --enable-mbstring \
      --with-mcrypt \
      --with-mhash \
      --enable-zip \
      --enable-gd-native-ttf \
      --with-gd \
      --with-jpeg-dir=/usr \
      --with-freetype-dir=/usr \
      --with-png-dir=/usr \
      --with-zlib-dir=/usr \
      --enable-intl \
      --with-icu-dir=/usr \
      --disable-phar \
      --enable-bcmath \
      --enable-sockets \
      --enable-pcntl \
      --with-readline
    if grep -qE "^EXTRA_LIBS[[:space:]]*=" Makefile; then
      sed -i -E "s|^(EXTRA_LIBS[[:space:]]*=.*)|\1 -lstdc++|" Makefile
    fi
    make -j"$(nproc)" || true
  fi
fi
make install

ln -sfn "${PHP_PREFIX}/bin/php" /usr/bin/php5.3
ln -sfn "${PHP_PREFIX}/bin/phpize" /usr/bin/phpize5.3
ln -sfn "${PHP_PREFIX}/bin/php-config" /usr/bin/php-config5.3
ln -sfn "${PHP_PREFIX}/sbin/php-fpm" /usr/sbin/php-fpm5.3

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
install -d -m 1733 /var/lib/php/sessions
chown root:www-data /var/lib/php/sessions
set_ini 'session.save_path' '"/var/lib/php/sessions"'
set_ini 'date.timezone' Asia/Ho_Chi_Minh
set_ini 'short_open_tag' On
set_ini 'log_errors' On
set_ini 'error_log' '"/var/log/php5.3-error.log"'
touch /var/log/php5.3-error.log
chown www-data:www-data /var/log/php5.3-error.log

cat > "${PHP_PREFIX}/etc/php-fpm.conf" <<FPMCONF
[global]
pid = /run/php/php5.3-fpm.pid
error_log = /var/log/php5.3-fpm.log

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
FPMCONF

cat > /etc/systemd/system/php5.3-fpm.service <<SERVICE
[Unit]
Description=The PHP 5.3 FastCGI Process Manager
After=network.target

[Service]
Type=simple
PIDFile=/run/php/php5.3-fpm.pid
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
cat > /etc/apache2/conf-available/php5.3-fpm.conf <<APACHEFPM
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
a2enconf php5.3-fpm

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

log "Configuring MySQL 8.0 root password & legacy auth compatibility"
mkdir -p /run/mysqld /var/log/mysql /var/lib/mysql /var/lib/mysql-files
chown -R mysql:mysql /run/mysqld /var/log/mysql /var/lib/mysql /var/lib/mysql-files
chmod 750 /var/lib/mysql-files
touch /var/log/mysql/error.log
chown mysql:adm /var/log/mysql/error.log 2>/dev/null || chown mysql:mysql /var/log/mysql/error.log
chmod 0640 /var/log/mysql/error.log

# In container/VM environments without systemd PID 1 or with AppArmor/init quirks,
# ensure mysqld can initialize cleanly and start without MY-010946.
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

MYSQL_SET_SQL="ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '${MYSQL_ROOT_PASS}'; FLUSH PRIVILEGES;"

if mysql -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1; then
  mysql -uroot -p"${MYSQL_ROOT_PASS}" -e "${MYSQL_SET_SQL}"
elif mysql --protocol=socket -uroot -e "SELECT 1;" >/dev/null 2>&1; then
  mysql --protocol=socket -uroot -e "${MYSQL_SET_SQL}"
elif [[ -r /etc/mysql/debian.cnf ]] && mysql --defaults-file=/etc/mysql/debian.cnf -e "SELECT 1;" >/dev/null 2>&1; then
  mysql --defaults-file=/etc/mysql/debian.cnf -e "${MYSQL_SET_SQL}"
else
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl stop mysql >/dev/null 2>&1 || true
  fi
  /etc/init.d/mysql stop >/dev/null 2>&1 || true
  pkill -TERM mysqld 2>/dev/null || true
  for _ in $(seq 1 20); do
    pgrep -x mysqld >/dev/null 2>&1 || break
    sleep 1
  done

  INIT_SQL="$(mktemp /tmp/mysql-init-XXXXXX.sql)"
  printf '%s\n' "${MYSQL_SET_SQL}" > "$INIT_SQL"
  chown mysql:mysql "$INIT_SQL"
  chmod 0600 "$INIT_SQL"

  # Run mysqld in background directly (avoids --daemonize parent exit / MY-010946 in restricted sandboxes)
  /usr/sbin/mysqld     --user=mysql     --datadir=/var/lib/mysql     --socket=/var/run/mysqld/mysqld.sock     --pid-file=/run/mysqld/mysqld-init.pid     --log-error=/var/log/mysql/error.log     --init-file="$INIT_SQL" >/dev/null 2>&1 &
  INIT_PID=$!

  READY=0
  for _ in $(seq 1 30); do
    if mysql --protocol=socket --socket=/var/run/mysqld/mysqld.sock -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1; then
      READY=1
      break
    fi
    if ! kill -0 "$INIT_PID" 2>/dev/null; then
      break
    fi
    sleep 1
  done

  if [[ "$READY" -eq 1 ]]; then
    mysql --protocol=socket --socket=/var/run/mysqld/mysqld.sock -uroot -p"${MYSQL_ROOT_PASS}" -e "${MYSQL_SET_SQL}" >/dev/null 2>&1 || true
  fi

  mysqladmin --protocol=socket --socket=/var/run/mysqld/mysqld.sock -uroot -p"${MYSQL_ROOT_PASS}" shutdown >/dev/null 2>&1 || true
  if kill -0 "$INIT_PID" 2>/dev/null; then
    kill -TERM "$INIT_PID" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$INIT_PID" 2>/dev/null || break
      sleep 1
    done
  fi
  rm -f "$INIT_SQL" /run/mysqld/mysqld-init.pid

  # Start service normally after password is set
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl start mysql >/dev/null 2>&1 || true
  fi
  if ! mysqladmin ping --silent >/dev/null 2>&1; then
    /etc/init.d/mysql start >/dev/null 2>&1 || true
  fi
  # Final fallback: start mysqld directly in background if service manager still cannot supervise it
  if ! mysqladmin ping --silent >/dev/null 2>&1; then
    /usr/sbin/mysqld       --user=mysql       --datadir=/var/lib/mysql       --socket=/var/run/mysqld/mysqld.sock       --pid-file=/run/mysqld/mysqld.pid       --log-error=/var/log/mysql/error.log >/dev/null 2>&1 &
    for _ in $(seq 1 20); do
      mysql --protocol=socket --socket=/var/run/mysqld/mysqld.sock -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1 && break
      sleep 1
    done
  fi
fi

if ! mysql -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1 &&    ! mysql --protocol=socket --socket=/var/run/mysqld/mysqld.sock -uroot -p"${MYSQL_ROOT_PASS}" -e "SELECT 1;" >/dev/null 2>&1; then
  echo "=== Recent /var/log/mysql/error.log ===" >&2
  tail -n 40 /var/log/mysql/error.log 2>&1 || true
  die "Failed to configure MySQL root password."
fi

log "Installing phpMyAdmin ${PMA_VER} (compatible with PHP 5.3+)"
PMA_DIR="/usr/share/phpmyadmin"
rm -rf "$PMA_DIR"
curl -fL "https://files.phpmyadmin.net/phpMyAdmin/${PMA_VER}/phpMyAdmin-${PMA_VER}-all-languages.tar.gz" -o /tmp/pma.tar.gz
mkdir -p "$PMA_DIR"
tar -xzf /tmp/pma.tar.gz --strip-components=1 -C "$PMA_DIR"
rm -f /tmp/pma.tar.gz
mkdir -p "${PMA_DIR}/tmp"
chown -R www-data:www-data "${PMA_DIR}/tmp"

if [[ -f "${PMA_DIR}/config.sample.inc.php" && ! -f "${PMA_DIR}/config.inc.php" ]]; then
  cp "${PMA_DIR}/config.sample.inc.php" "${PMA_DIR}/config.inc.php"
fi
cat > "${PMA_DIR}/config.inc.php" <<'PMACFG'
<?php
$cfg['blowfish_secret'] = 'mini_hosting_php53_secret_key_32chars!';
$i = 0;
$i++;
$cfg['Servers'][$i]['auth_type'] = 'cookie';
$cfg['Servers'][$i]['host'] = '127.0.0.1';
$cfg['Servers'][$i]['port'] = '3306';
$cfg['Servers'][$i]['connect_type'] = 'tcp';
$cfg['Servers'][$i]['compress'] = false;
$cfg['Servers'][$i]['AllowNoPassword'] = false;
$cfg['UploadDir'] = '';
$cfg['SaveDir'] = '';
$cfg['TempDir'] = '/usr/share/phpmyadmin/tmp';
PMACFG
chown -R www-data:www-data "$PMA_DIR"

cat > /etc/apache2/conf-available/phpmyadmin.conf <<'PMAAPACHE'
Alias /phpmyadmin /usr/share/phpmyadmin
<Directory /usr/share/phpmyadmin>
    Options FollowSymLinks
    DirectoryIndex index.php
    AllowOverride All
    Require all granted
</Directory>
PMAAPACHE
a2enconf phpmyadmin

log "Creating FTP account (${FTP_USER}) and shared web permissions"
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

log "Installing phpcron command (PHP 5.3)"
install -d -m 0755 /etc/php-hosting
touch "$CRON_DB"
chmod 0600 "$CRON_DB"
touch "$CRON_LOG"
chown www-data:adm "$CRON_LOG"
chmod 0664 "$CRON_LOG"

cat > /usr/local/bin/phpcron <<'CRON'
#!/usr/bin/env bash
set -Eeuo pipefail
PHP_BIN="/usr/bin/php5.3"
DB="/etc/php-hosting/cron.list"
CRON_FILE="/etc/cron.d/php-hosting"
LOG="/var/log/php-hosting-cron.log"
ROOT="/var/www/html"

usage() {
cat <<'HELP'
PHP Cron Manager (PHP 5.3)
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

log "Creating overview.php (compatible with PHP 5.3)"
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
$cpu = readSafe('/proc/cpuinfo');
preg_match('/model name\s*:\s*(.+)/', $cpu, $m1);
preg_match('/Hardware\s*:\s*(.+)/', $cpu, $m2);
$cpuModel = isset($m1[1]) ? $m1[1] : (isset($m2[1]) ? $m2[1] : 'ARM/Virtual CPU');
$cores = (int)cmd('nproc');
$load = function_exists('sys_getloadavg') ? sys_getloadavg() : array(0, 0, 0);
if (!is_array($load)) { $load = array(0, 0, 0); }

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

$ext = array('mysqli','pdo_mysql','mbstring','mcrypt','xml','curl','zip','gd','intl','bcmath');
$services = array('Apache'=>'apache2','PHP 5.3 FPM'=>'php5.3-fpm','MySQL'=>'mysql','FTP'=>'vsftpd','Cron'=>'cron');

$rawDirs = scandir('/var/www/html');
$dirs = array();
if (is_array($rawDirs)) {
    foreach ($rawDirs as $d) {
        if ($d !== '.' && $d !== '..' && $d !== 'phpmyadmin' && is_dir('/var/www/html/' . $d)) {
            $dirs[] = $d;
        }
    }
    sort($dirs);
}

function badge($v) { return $v ? '<b class="ok">RUNNING</b>' : '<b class="bad">STOPPED</b>'; }
$labels = array('1m','5m','15m');
?>
<!doctype html><html lang="vi"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Mini Hosting Overview (PHP 5.3)</title><style>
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
    IP: <?php echo h($ip); ?> · Ubuntu 20.04 · PHP <?php echo h(PHP_VERSION); ?> · <?php echo h(date('d/m/Y H:i:s')); ?>
  </div>
  <div>
    <a class="btn" href="/phpmyadmin/" target="_blank">phpMyAdmin</a>
    <button class="btn" onclick="location.reload()">Refresh</button>
  </div>
</header>

<section class="card"><h2>Sites / Project Folders (<?php echo count($dirs); ?>)</h2>
<?php if (empty($dirs)): ?>
  <div style="color:#64748b">Chưa có thư mục dự án con nào trong /var/www/html. Upload folder qua FTP để chạy tại http://<?php echo h($ip); ?>/&lt;folder&gt;/</div>
<?php else: ?>
  <div class="tags">
    <?php foreach ($dirs as $d): ?>
      <a class="tag" href="/<?php echo rawurlencode($d); ?>/" target="_blank">/<?php echo h($d); ?>/</a>
    <?php endforeach; ?>
  </div>
<?php endif; ?>
</section>

<div class="grid">
<section class="card"><h2>PHP 5.3 Core</h2>
<div class="row"><span>Version</span><b class="val"><?php echo h(PHP_VERSION); ?></b></div>
<div class="row"><span>SAPI</span><b class="val"><?php echo h(PHP_SAPI); ?></b></div>
<div class="row"><span>php.ini</span><b class="val"><?php echo h(php_ini_loaded_file() ? php_ini_loaded_file() : 'N/A'); ?></b></div>
<div class="row"><span>Memory limit</span><b class="val"><?php echo h(ini_get('memory_limit')); ?></b></div>
<div class="row"><span>Max execution</span><b class="val"><?php echo h(ini_get('max_execution_time')); ?>s</b></div>
<?php foreach ($ext as $x): ?><div class="row"><span><?php echo h($x); ?></span><?php echo badge(extension_loaded($x) || ($x === 'intl' && (class_exists('Collator', false) || function_exists('intl_get_error_code')))); ?></div><?php endforeach; ?>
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
<section class="card"><h2>Service status</h2>
<?php foreach ($services as $name => $service): ?><div class="row"><span><?php echo h($name); ?></span><?php echo badge(active($service)); ?></div><?php endforeach; ?>
</section><footer>Mini Hosting · PHP <?php echo h(PHP_VERSION); ?> · <?php echo date('Y'); ?></footer>
</main></body></html>
PHP
chown "${FTP_USER}:www-data" "$WEB_ROOT/overview.php"
chmod 0664 "$WEB_ROOT/overview.php"

log "Installing Mini Hosting CLI helper scripts (mh-status, mh-site, mh-db)"
cat > /usr/local/bin/mh-status <<'MHSTATUS'
#!/usr/bin/env bash
set -Eeuo pipefail
IP="$(hostname -I | awk '{print $1}')"
echo "=== MINI HOSTING STATUS (${IP}) ==="
for svc in apache2 php5.3-fpm mysql vsftpd cron; do
  printf "  %-12s : %s\n" "$svc" "$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
done
echo "  PHP CLI      : $(/usr/bin/php5.3 -v | head -n1)"
echo "  Socket       : $(ls -ld /run/php/php5.3-fpm.sock 2>/dev/null || echo missing)"
echo "  Web URL      : http://${IP}/"
echo "  Overview URL : http://${IP}/overview.php"
echo "  phpMyAdmin   : http://${IP}/phpmyadmin/"
MHSTATUS
chmod 0755 /usr/local/bin/mh-status

cat > /usr/local/bin/mh-site <<'MHSITE'
#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="/var/www/html"
FTP_USER="ftp192"
usage() {
  echo "Usage:"
  echo "  sudo mh-site create <folder_name>"
  echo "  sudo mh-site remove <folder_name>"
  echo "  sudo mh-site list"
}
[[ $EUID -eq 0 ]] || { echo "Run with sudo."; exit 1; }
cmd="${1:-}"
name="${2:-}"
case "$cmd" in
  list)
    ls -la "$ROOT"
    ;;
  create)
    [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9_-]+$ ]] || { usage; exit 1; }
    target="${ROOT}/${name}"
    mkdir -p "$target"
    if [[ ! -f "${target}/index.php" ]]; then
      cat > "${target}/index.php" <<PHPSAMPLE
<?php
echo "<h1>Site: " . htmlspecialchars("${name}", ENT_QUOTES, 'UTF-8') . "</h1>";
echo "<p>PHP Version: " . PHP_VERSION . "</p>";
PHPSAMPLE
    fi
    chown -R "${FTP_USER}:www-data" "$target"
    find "$target" -type d -exec chmod 2775 {} +
    find "$target" -type f -exec chmod 0664 {} +
    echo "Created site folder: ${target}"
    ;;
  remove)
    [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9_-]+$ ]] || { usage; exit 1; }
    target="${ROOT}/${name}"
    [[ -d "$target" && "$target" != "$ROOT" ]] || { echo "Folder not found: $target"; exit 1; }
    rm -rf "$target"
    echo "Removed site folder: ${target}"
    ;;
  *)
    usage; exit 1
    ;;
esac
MHSITE
chmod 0755 /usr/local/bin/mh-site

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
CREATE USER IF NOT EXISTS '${usr}'@'localhost' IDENTIFIED WITH mysql_native_password BY '${pw}';
CREATE USER IF NOT EXISTS '${usr}'@'127.0.0.1' IDENTIFIED WITH mysql_native_password BY '${pw}';
ALTER USER '${usr}'@'localhost' IDENTIFIED WITH mysql_native_password BY '${pw}';
ALTER USER '${usr}'@'127.0.0.1' IDENTIFIED WITH mysql_native_password BY '${pw}';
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

log "Enabling and restarting services"
printf "ServerName localhost\n" > /etc/apache2/conf-available/servername.conf
a2enconf servername >/dev/null
touch /var/log/php5.3-fpm.log
chown www-data:www-data /var/log/php5.3-fpm.log /run/php
/usr/local/php53/sbin/php-fpm -t --fpm-config "${PHP_PREFIX}/etc/php-fpm.conf"
systemctl enable --now mysql php5.3-fpm apache2 vsftpd cron
systemctl restart php5.3-fpm
apache2ctl configtest
systemctl restart apache2
systemctl restart vsftpd

if update-alternatives --query php >/dev/null 2>&1; then
  update-alternatives --set php /usr/bin/php5.3 || true
else
  ln -sfn /usr/bin/php5.3 /usr/local/bin/php
fi

log "Installation complete"
IP="$(hostname -I | awk '{print $1}')"
cat <<EOF

====================================================
 MINI HOSTING INSTALLED (PHP ${PHP_FULL_VER} on Ubuntu 20.04)
====================================================
Architecture : ${ARCH} (${GNU_TRIPLET})
OpenSSL build: ${OPENSSL_PREFIX} (${OPENSSL_VER})
cURL prefix  : ${CURL_DIR}
ICU config   : $(command -v icu-config) ($(icu-config --version))
PHP binary   : /usr/bin/php5.3 ($(/usr/bin/php5.3 -v | head -n1))
Web          : http://${IP}/
Overview     : http://${IP}/overview.php
phpMyAdmin   : http://${IP}/phpmyadmin/ (v${PMA_VER})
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
Host status  : mh-status
Site manager : sudo mh-site {list|create|remove}
DB manager   : sudo mh-db {create|import|export}
====================================================
EOF
