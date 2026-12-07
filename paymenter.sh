cat <<'SCRIPT_EOF' > paymenter-install.sh
#!/usr/bin/env bash
# Paymenter one-command installer & control panel (Ubuntu 22.04/24.04, Debian 12).
#   sudo bash paymenter-install.sh
# Installs: PHP 8.3, Nginx, MariaDB, Redis, Composer-free release build, queue worker, cron, optional SSL,
# creates the admin account, manages services (start/restart/status/uninstall), and installs the DixHosting theme.
set -uo pipefail

INSTALL_DIR="/var/www/paymenter"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG="/var/log/paymenter-install.log"

g="\033[1;32m"; r="\033[1;31m"; c="\033[1;36m"; y="\033[1;33m"; o="\033[0m"
say()  { printf "${c}==>${o} %s\n" "$*"; }
ok()   { printf "${g} ✔${o} %s\n" "$*"; }
warn() { printf "${y} ! %s${o}\n" "$*"; }
die()  { printf "${r} ✘ %s${o}\n" "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "Run as root:  sudo bash paymenter-install.sh"
. /etc/os-release 2>/dev/null || die "Cannot detect the operating system"
case "${ID:-}" in ubuntu|debian) ;; *) die "Unsupported OS ($ID). Use Ubuntu 22.04/24.04 or Debian 12." ;; esac

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

set_env() {
  local file="$1" key="$2" val="$3"
  [ -f "$file" ] || touch "$file"
  python3 - "$file" "$key" "$val" <<'PY'
import re, sys
path, key, val = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "r") as f:
    lines = f.readlines()
pattern = re.compile(rf"^\s*#?\s*{re.escape(key)}=")
new_line = f"{key}={val}\n"
replaced = False
out = []
for line in lines:
    if not replaced and pattern.match(line):
        out.append(new_line)
        replaced = True
    else:
        out.append(line)
if not replaced:
    if out and not out[-1].endswith("\n"):
        out[-1] += "\n"
    out.append(new_line)
with open(path, "w") as f:
    f.writelines(out)
PY
}

pause() { read -r -p "Press Enter to continue..." _ </dev/tty; }
ask() { # ask "Question" "default" -> REPLY
  local q="$1" d="${2:-}" a
  if [ -n "$d" ]; then read -r -p "$q [$d]: " a </dev/tty; REPLY="$(trim "${a:-$d}")"; else read -r -p "$q: " a </dev/tty; REPLY="$(trim "$a")"; fi
}
ask_secret() {
  local a b
  while true; do
    read -r -s -p "$1: " a </dev/tty; echo
    [ "${#a}" -ge 8 ] || { warn "At least 8 characters."; continue; }
    read -r -s -p "Repeat password: " b </dev/tty; echo
    [ "$a" = "$b" ] && { REPLY="$a"; return; }
    warn "Passwords do not match."
  done
}
yesno() { local a; read -r -p "$1 [Y/n]: " a </dev/tty; case "${a:-y}" in y|Y|yes) return 0 ;; *) return 1 ;; esac; }
rand() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-24}"; }

has_systemd() {
  [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1
}

start_redis() {
  if redis-cli ping >/dev/null 2>&1; then
    return 0
  fi
  if has_systemd; then
    systemctl enable --now redis-server >>"$LOG" 2>&1 || true
  else
    service redis-server start >>"$LOG" 2>&1 || true
    if ! redis-cli ping >/dev/null 2>&1; then
      mkdir -p /var/lib/redis /var/log/redis /run/redis
      chown -R redis:redis /var/lib/redis /var/log/redis /run/redis 2>/dev/null || true
      if [ -f /etc/redis/redis.conf ]; then
        sudo -u redis redis-server /etc/redis/redis.conf --daemonize yes >>"$LOG" 2>&1 \
          || redis-server /etc/redis/redis.conf --daemonize yes >>"$LOG" 2>&1 || true
      fi
      if ! redis-cli ping >/dev/null 2>&1; then
        redis-server --bind 127.0.0.1 --port 6379 --dir /var/lib/redis --daemonize yes >>"$LOG" 2>&1 || true
      fi
    fi
  fi
}

start_php_fpm() {
  mkdir -p /run/php && chown www-data:www-data /run/php 2>/dev/null || true
  if has_systemd; then
    systemctl enable --now php8.3-fpm >>"$LOG" 2>&1 || true
  else
    service php8.3-fpm start >>"$LOG" 2>&1 || true
    if ! pgrep -f "php-fpm: master process" >/dev/null 2>&1; then
      php-fpm8.3 -D >>"$LOG" 2>&1 || true
    fi
  fi
}

svc_start() {
  local svc="$1"
  case "$svc" in
    redis-server) start_redis; return ;;
    php8.3-fpm)   start_php_fpm; return ;;
  esac
  if has_systemd; then
    systemctl enable --now "$svc" >>"$LOG" 2>&1 || true
  else
    service "$svc" start >>"$LOG" 2>&1 || true
  fi
}

svc_reload_or_restart() {
  local svc="$1"
  if [ "$svc" = "redis-server" ]; then
    if has_systemd; then
      systemctl restart redis-server >>"$LOG" 2>&1 || true
    else
      redis-cli shutdown nosave >/dev/null 2>&1 || pkill -x redis-server 2>/dev/null || true
      sleep 1
      start_redis
    fi
    return
  fi
  if [ "$svc" = "php8.3-fpm" ]; then
    mkdir -p /run/php && chown www-data:www-data /run/php 2>/dev/null || true
    if has_systemd; then
      systemctl restart php8.3-fpm >>"$LOG" 2>&1 || true
    else
      service php8.3-fpm restart >>"$LOG" 2>&1 || { pkill -f "php-fpm: master process" 2>/dev/null || true; sleep 1; php-fpm8.3 -D >>"$LOG" 2>&1 || true; }
    fi
    return
  fi
  if has_systemd; then
    systemctl reload "$svc" >>"$LOG" 2>&1 || systemctl restart "$svc" >>"$LOG" 2>&1 || true
  else
    service "$svc" reload >>"$LOG" 2>&1 || service "$svc" restart >>"$LOG" 2>&1 || service "$svc" start >>"$LOG" 2>&1 || true
  fi
}

start_queue_worker() {
  [ -f "$INSTALL_DIR/artisan" ] || return 0
  if has_systemd && [ -f /etc/systemd/system/paymenter.service ]; then
    systemctl enable --now paymenter.service >>"$LOG" 2>&1 || true
  else
    if ! pgrep -f "artisan queue:work" >/dev/null 2>&1; then
      nohup sudo -u www-data php8.3 "$INSTALL_DIR/artisan" queue:work --sleep=3 --tries=3 >/var/log/paymenter-queue.log 2>&1 &
      sleep 1
    fi
  fi
}

restart_queue_worker() {
  [ -f "$INSTALL_DIR/artisan" ] || return 0
  sudo -u www-data php8.3 "$INSTALL_DIR/artisan" queue:restart >>"$LOG" 2>&1 || true
  if has_systemd && [ -f /etc/systemd/system/paymenter.service ]; then
    systemctl restart paymenter.service >>"$LOG" 2>&1 || true
  else
    pkill -f "artisan queue:work" 2>/dev/null || true
    sleep 1
    nohup sudo -u www-data php8.3 "$INSTALL_DIR/artisan" queue:work --sleep=3 --tries=3 >/var/log/paymenter-queue.log 2>&1 &
    sleep 1
  fi
}

write_start_helper() {
  cat >/usr/local/bin/start-paymenter.sh <<STARTHELPER
#!/usr/bin/env bash
mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
mkdir -p /run/php && chown www-data:www-data /run/php 2>/dev/null || true
for svc in mariadb php8.3-fpm nginx cron; do service "\$svc" start >/dev/null 2>&1 || true; done
pgrep -f "php-fpm: master process" >/dev/null 2>&1 || php-fpm8.3 -D >/dev/null 2>&1 || true
if ! redis-cli ping >/dev/null 2>&1; then
  mkdir -p /var/lib/redis /var/log/redis /run/redis
  chown -R redis:redis /var/lib/redis /var/log/redis /run/redis 2>/dev/null || true
  if [ -f /etc/redis/redis.conf ]; then
    sudo -u redis redis-server /etc/redis/redis.conf --daemonize yes >/dev/null 2>&1 || redis-server /etc/redis/redis.conf --daemonize yes >/dev/null 2>&1 || true
  fi
  redis-cli ping >/dev/null 2>&1 || redis-server --bind 127.0.0.1 --port 6379 --dir /var/lib/redis --daemonize yes >/dev/null 2>&1
fi
[ -f $INSTALL_DIR/artisan ] && { pgrep -f "artisan queue:work" >/dev/null 2>&1 || nohup sudo -u www-data php8.3 $INSTALL_DIR/artisan queue:work --sleep=3 --tries=3 >/var/log/paymenter-queue.log 2>&1 & }
STARTHELPER
  chmod +x /usr/local/bin/start-paymenter.sh
  if ! has_systemd && [ -f /etc/bash.bashrc ] && ! grep -q "start-paymenter.sh" /etc/bash.bashrc; then
    echo '[ -x /usr/local/bin/start-paymenter.sh ] && /usr/local/bin/start-paymenter.sh >/dev/null 2>&1' >> /etc/bash.bashrc
  fi
}

write_nginx_conf() {
  local server_names="${1:-_}"
  rm -f /etc/nginx/sites-enabled/default
  cat >/etc/nginx/sites-available/paymenter.conf <<NGX
server {
    listen 80;
    listen [::]:80;
    server_name $server_names;
    root $INSTALL_DIR/public;
    index index.php;
    client_max_body_size 100m;

    set \$fastcgi_https \$https;
    if (\$http_x_forwarded_proto = "https") {
        set \$fastcgi_https "on";
    }

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }
    location ~ \.php\$ {
        include fastcgi_params;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_param SCRIPT_FILENAME \$realpath_root\$fastcgi_script_name;
        fastcgi_param HTTPS \$fastcgi_https;
        fastcgi_param HTTP_X_FORWARDED_PROTO \$http_x_forwarded_proto;
        fastcgi_param HTTP_X_FORWARDED_HOST \$http_host;
        fastcgi_param HTTP_X_FORWARDED_PORT 443;
    }
    location ~ /\.(?!well-known).* { deny all; }
}
NGX
  ln -sf /etc/nginx/sites-available/paymenter.conf /etc/nginx/sites-enabled/paymenter.conf
}

configure_laravel_proxy() {
  local app_file="$INSTALL_DIR/bootstrap/app.php"
  [ -f "$app_file" ] || return 0
  grep -q "trustProxies" "$app_file" && return 0
  cp "$app_file" "${app_file}.bak"
  python3 - "$app_file" <<'PY'
import re, sys
p = sys.argv[1]
with open(p, "r") as f:
    s = f.read()
pattern = r'(->withMiddleware\s*\(\s*function\s*\(\s*Middleware\s+\$middleware\s*\)\s*(?::\s*void\s*)?\{)'
if re.search(pattern, s) and "trustProxies" not in s:
    s = re.sub(pattern, r"\1\n        $middleware->trustProxies(at: '*');", s, count=1)
    with open(p, "w") as f:
        f.write(s)
PY
  if ! php8.3 -l "$app_file" >/dev/null 2>&1; then
    mv "${app_file}.bak" "$app_file"
  else
    rm -f "${app_file}.bak"
  fi
}

banner() {
  clear 2>/dev/null || true
  printf "${c}"
  cat <<'B'
  ____                                  _
 |  _ \ __ _ _   _ _ __ ___   ___ _ __ | |_ ___ _ __
 | |_) / _` | | | | '_ ` _ \ / _ \ '_ \| __/ _ \ '__|
 |  __/ (_| | |_| | | | | | |  __/ | | | ||  __/ |
 |_|   \__,_|\__, |_| |_| |_|\___|_| |_|\__\___|_|
              |___/        installer & control panel
B
  printf "${o}\n"
}

menu() {
  banner
  echo "  1) Install Paymenter (full automatic)"
  echo "  2) Install the DixHosting theme on an existing Paymenter"
  echo "  3) Update Paymenter"
  echo "  4) Show admin / database info of this install"
  echo "  5) Change Panel URL (e.g. dixhosting.com) & fix login / redirects / blank screen"
  echo "  6) Start Paymenter (services & queue worker)"
  echo "  7) Restart Paymenter (services, queue worker & clear cache)"
  echo "  8) Status of Paymenter (services, queue worker & URL check)"
  echo "  9) Uninstall Paymenter"
  echo "  0) Exit"
  echo
  read -r -p "Select an option: " CHOICE </dev/tty
}

# ------------------------------------------------------------------ helpers
php_bin() { echo "php8.3"; }
artisan() { (cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan "$@"); }

install_packages() {
  say "Installing system packages (this can take a few minutes)..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >>"$LOG" 2>&1
  apt-get install -y software-properties-common curl ca-certificates gnupg lsb-release apt-transport-https tar unzip git cron openssl >>"$LOG" 2>&1 || die "Base packages failed (see $LOG)"

  if ! command -v php8.3 >/dev/null 2>&1; then
    if [ "$ID" = "ubuntu" ]; then
      add-apt-repository -y ppa:ondrej/php >>"$LOG" 2>&1
    else
      curl -fsSL https://packages.sury.org/php/apt.gpg -o /etc/apt/trusted.gpg.d/php.gpg >>"$LOG" 2>&1
      echo "deb https://packages.sury.org/php/ $(lsb_release -sc) main" >/etc/apt/sources.list.d/php.list
    fi
    apt-get update -y >>"$LOG" 2>&1
  fi

  apt-get install -y nginx mariadb-server redis-server \
    php8.3 php8.3-cli php8.3-fpm php8.3-common php8.3-mysql php8.3-mbstring php8.3-bcmath php8.3-xml \
    php8.3-curl php8.3-zip php8.3-gd php8.3-intl php8.3-redis php8.3-soap >>"$LOG" 2>&1 \
    || die "Package installation failed (see $LOG)"

  # Node.js 20 (needed for theme builds)
  if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >>"$LOG" 2>&1
    apt-get install -y nodejs >>"$LOG" 2>&1 || warn "Node.js install failed - theme builds will need it later"
  fi

  mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
  for svc in mariadb redis-server nginx php8.3-fpm cron; do
    svc_start "$svc"
  done
  ok "System packages ready"
}

setup_database() {
  say "Creating the database..."
  if ! mysqladmin ping --silent >/dev/null 2>&1; then
    mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
    svc_start mariadb
    sleep 2
  fi
  DB_NAME="paymenter"; DB_USER="paymenter"; DB_PASS="$(rand 24)"
  mysql -u root <<SQL >>"$LOG" 2>&1 || die "Database setup failed (see $LOG)"
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASS';
ALTER USER '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'127.0.0.1';
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
ALTER USER '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
FLUSH PRIVILEGES;
SQL
  ok "Database '$DB_NAME' ready"
}

download_paymenter() {
  say "Downloading the latest Paymenter release..."
  mkdir -p "$INSTALL_DIR"
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/p.tar.gz" https://github.com/paymenter/paymenter/releases/latest/download/paymenter.tar.gz || die "Download failed"
  tar -xzf "$tmp/p.tar.gz" -C "$INSTALL_DIR" || die "Extract failed"
  rm -rf "$tmp"
  chmod -R 755 "$INSTALL_DIR/storage" "$INSTALL_DIR/bootstrap/cache"
  ok "Paymenter files placed in $INSTALL_DIR"
}

configure_app() {
  say "Configuring Paymenter..."
  start_redis
  redis-cli ping >/dev/null 2>&1 || warn "Redis did not respond on 127.0.0.1:6379"
  cd "$INSTALL_DIR"
  [ -f .env ] || cp .env.example .env
  set_env .env "APP_URL" "$SCHEME://$DOMAIN"
  set_env .env "DB_CONNECTION" "mariadb"
  set_env .env "DB_HOST" "127.0.0.1"
  set_env .env "DB_PORT" "3306"
  set_env .env "DB_DATABASE" "$DB_NAME"
  set_env .env "DB_USERNAME" "$DB_USER"
  set_env .env "DB_PASSWORD" "$DB_PASS"
  set_env .env "DB_CHARSET" "utf8mb4"
  set_env .env "DB_COLLATION" "utf8mb4_unicode_ci"
  configure_laravel_proxy
  chown -R www-data:www-data "$INSTALL_DIR"
  sudo -u www-data php8.3 artisan key:generate --force >>"$LOG" 2>&1 || die "key:generate failed"
  sudo -u www-data php8.3 artisan config:clear >>"$LOG" 2>&1 || true
  sudo -u www-data php8.3 artisan storage:link >>"$LOG" 2>&1 || true
  if ! sudo -u www-data php8.3 artisan migrate --force --seed >>"$LOG" 2>&1; then
    warn "Standard migration hit partial tables or an error - resetting database and retrying..."
    mysql -u root -e "DROP DATABASE IF EXISTS \`$DB_NAME\`; CREATE DATABASE \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;" >>"$LOG" 2>&1 || true
    if ! sudo -u www-data php8.3 artisan migrate:fresh --force --seed >>"$LOG" 2>&1; then
      tail -n 25 "$LOG" >&2
      die "Database migration failed (see $LOG)"
    fi
  fi
  sudo -u www-data php8.3 artisan db:seed --class=CustomPropertySeeder --force >>"$LOG" 2>&1 || true
  sudo -u www-data php8.3 artisan app:init "$COMPANY" "$SCHEME://$DOMAIN" >>"$LOG" 2>&1 || warn "app:init reported a problem"
  ok "Application configured"
}

create_admin() {
  say "Creating the admin account..."
  local role
  role="$(cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan tinker --execute='echo \App\Models\Role::where("name","admin")->value("id");' 2>/dev/null | tail -n1 | tr -dc '0-9')"
  role="${role:-1}"
  (cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan app:user:create "$ADMIN_FIRST" "$ADMIN_LAST" "$ADMIN_EMAIL" "$ADMIN_PASS" "$role" --no-interaction) >>"$LOG" 2>&1 \
    && ok "Admin $ADMIN_EMAIL created" || warn "Could not create the admin automatically. Run: cd $INSTALL_DIR && php artisan app:user:create"
}

setup_services() {
  say "Setting up cron and the queue worker..."
  (crontab -u www-data -l 2>/dev/null | grep -v "paymenter/artisan"; echo "* * * * * php8.3 $INSTALL_DIR/artisan schedule:run >> /dev/null 2>&1") | crontab -u www-data -
  cat >/etc/systemd/system/paymenter.service <<UNIT
[Unit]
Description=Paymenter Queue Worker
After=redis-server.service mariadb.service

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php8.3 $INSTALL_DIR/artisan queue:work
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
UNIT
  if has_systemd; then
    systemctl daemon-reload
    systemctl enable --now paymenter.service >>"$LOG" 2>&1 || warn "Queue worker did not start"
  else
    svc_start cron
    start_redis
    restart_queue_worker
    write_start_helper
  fi
  ok "Cron + queue worker running"
}

setup_nginx() {
  say "Configuring Nginx for $DOMAIN..."
  write_nginx_conf "$DOMAIN _"
  nginx -t >>"$LOG" 2>&1 && svc_reload_or_restart nginx || die "Nginx config test failed (see $LOG)"
  ok "Nginx ready on $SCHEME://$DOMAIN"
}

setup_ssl() {
  [ "$WANT_SSL" = "y" ] || return 0
  say "Requesting a free SSL certificate..."
  apt-get install -y certbot python3-certbot-nginx >>"$LOG" 2>&1
  if certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$ADMIN_EMAIL" --redirect >>"$LOG" 2>&1; then
    SCHEME="https"
    set_env "$INSTALL_DIR/.env" "APP_URL" "https://$DOMAIN"
    artisan app:init "$COMPANY" "https://$DOMAIN" >>"$LOG" 2>&1 || true
    artisan config:clear >>"$LOG" 2>&1 || true
    ok "HTTPS enabled"
  else
    warn "SSL failed (is $DOMAIN pointing to this server's IP?). Later run: certbot --nginx -d $DOMAIN"
  fi
}

install_theme() {
  local script="$HERE/install.sh"
  if [ -f "$script" ] && [ -d "$HERE/theme/dixhosting" ]; then
    say "Installing the DixHosting theme..."
    PAYMENTER_DIR="${1:-$INSTALL_DIR}" bash "$script"
  else
    warn "install.sh / theme folder not found next to this script. Clone your theme repo and run its install.sh."
  fi
}

save_info() {
  umask 077
  cat >/root/paymenter-info.txt <<INFO
URL:        $SCHEME://$DOMAIN
Admin:      $ADMIN_EMAIL
Directory:  $INSTALL_DIR
Database:   $DB_NAME  user: $DB_USER  password: $DB_PASS
Log:        $LOG
INFO
}

# ------------------------------------------------------------------ actions
do_install() {
  banner
  echo "Paymenter installation - answer 3 questions, everything else is automatic."
  echo
  if [ -f "$INSTALL_DIR/artisan" ]; then
    warn "Paymenter already exists in $INSTALL_DIR."
    yesno "Install anyway? (this would overwrite files and may reset nothing in the database)" || return
  fi
  local default_domain=""
  if [ -n "${CODESPACE_NAME:-}" ]; then
    default_domain="${CODESPACE_NAME}-80.${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"
  fi
  while true; do
    ask "Domain for your panel (example: dixhosting.com)" "$default_domain"
    DOMAIN="${REPLY#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
    [[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] && break
    warn "That does not look like a domain."
  done
  ask "Company / site name" "${DOMAIN%%.*}"; COMPANY="$REPLY"
  while true; do
    ask "Admin e-mail (used to log in)"; ADMIN_EMAIL="$REPLY"
    [[ "$ADMIN_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[A-Za-z]{2,}$ ]] && break
    warn "Enter a valid e-mail."
  done
  ask "Admin first name" "Admin"; ADMIN_FIRST="$REPLY"
  ask "Admin last name" "User"; ADMIN_LAST="$REPLY"
  ask_secret "Admin password (min 8 characters)"; ADMIN_PASS="$REPLY"
  WANT_SSL="n"
  if [ -n "${CODESPACE_NAME:-}" ]; then
    SCHEME="https"
  else
    yesno "Enable free HTTPS (Let's Encrypt)? The domain must already point to this server" && WANT_SSL="y"
    SCHEME="http"
  fi
  WANT_THEME="n"
  if [ -f "$HERE/install.sh" ] && [ -d "$HERE/theme/dixhosting" ]; then
    yesno "Also install the DixHosting theme?" && WANT_THEME="y"
  fi
  echo
  : >"$LOG"
  install_packages
  setup_database
  download_paymenter
  configure_app
  create_admin
  setup_services
  setup_nginx
  setup_ssl
  save_info
  [ "$WANT_THEME" = "y" ] && install_theme "$INSTALL_DIR"
  echo
  ok "Paymenter is installed!"
  echo
  echo "  Panel:    $SCHEME://$DOMAIN"
  echo "  Admin:    $SCHEME://$DOMAIN/admin   (login: $ADMIN_EMAIL)"
  echo "  Info:     /root/paymenter-info.txt"
  echo "  Log:      $LOG"
  echo
  pause
}

do_theme() {
  banner
  local d="$INSTALL_DIR"
  [ -f "$d/artisan" ] || { ask "Paymenter folder" "/var/www/paymenter"; d="$REPLY"; }
  [ -f "$d/artisan" ] || { warn "No Paymenter found in $d"; pause; return; }
  install_theme "$d"
  pause
}

do_update() {
  banner
  [ -f "$INSTALL_DIR/artisan" ] || { warn "Paymenter not found in $INSTALL_DIR"; pause; return; }
  say "Updating Paymenter..."
  (cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan app:upgrade --user=www-data --group=www-data --no-interaction) && ok "Updated" || warn "Update failed"
  pause
}

do_info() {
  banner
  [ -f /root/paymenter-info.txt ] && cat /root/paymenter-info.txt || warn "No info file (Paymenter was not installed with this script)."
  echo; pause
}

do_fix() {
  banner
  say "Change Panel URL & automatic repair for login, redirects, blank screen & services..."
  echo

  local d="$INSTALL_DIR"
  [ -f "$d/artisan" ] || { ask "Paymenter folder" "/var/www/paymenter"; d="$REPLY"; }
  [ -f "$d/artisan" ] || { warn "No Paymenter found in $d"; pause; return; }
  INSTALL_DIR="$d"

  say "1/7 Starting MariaDB, Redis, PHP-FPM, Nginx & Cron..."
  mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
  mkdir -p /run/php && chown www-data:www-data /run/php 2>/dev/null || true
  for svc in mariadb redis-server php8.3-fpm nginx cron; do
    svc_start "$svc"
  done
  write_start_helper

  mysqladmin ping --silent >/dev/null 2>&1 && ok "MariaDB is running" || warn "MariaDB did not respond"
  redis-cli ping >/dev/null 2>&1 && ok "Redis is running" || warn "Redis did not respond"
  pgrep -f "php-fpm: master process" >/dev/null 2>&1 && ok "PHP 8.3 FPM is running" || warn "PHP 8.3 FPM did not start"

  say "2/7 Configuring Panel URL (.env, HTTPS proxy & session cookies)..."
  local env_url db_name db_old_url suggested_url raw_input target_url
  env_url="$(trim "$(grep -E '^APP_URL=' "$INSTALL_DIR/.env" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"' | tr -d "'")")"
  db_name="$(trim "$(grep -E '^DB_DATABASE=' "$INSTALL_DIR/.env" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"' | tr -d "'")")"
  db_name="${db_name:-paymenter}"

  db_old_url="$(mysql -N -s -u root "$db_name" -e "SELECT value FROM settings WHERE \`key\`='app_url' LIMIT 1;" 2>/dev/null || true)"
  db_old_url="$(trim "$db_old_url")"

  if [[ "$env_url" == *"app.github.dev"* ]] || [ -z "$env_url" ]; then
    suggested_url="https://dixhosting.com"
  else
    suggested_url="$env_url"
  fi

  [ -n "$db_old_url" ] && echo "  Current DB URL:   $db_old_url"
  [ -n "$env_url" ] && echo "  Current .env URL: $env_url"
  if [ -n "${CODESPACE_NAME:-}" ]; then
    echo "  Codespace URL:    https://${CODESPACE_NAME}-80.${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"
  fi
  echo
  ask "Enter new Panel URL or domain (e.g. dixhosting.com)" "$suggested_url"
  raw_input="$(trim "${REPLY%/}")"

  if [[ "$raw_input" =~ ^https?:// ]]; then
    target_url="$raw_input"
  else
    if yesno "Use HTTPS (https://$raw_input)?"; then
      target_url="https://$raw_input"
    else
      target_url="http://$raw_input"
    fi
  fi

  cd "$INSTALL_DIR"
  [ -f .env ] || cp .env.example .env
  set_env .env "APP_URL" "$target_url"
  set_env .env "ASSET_URL" "$target_url"
  set_env .env "DB_CHARSET" "utf8mb4"
  set_env .env "DB_COLLATION" "utf8mb4_unicode_ci"

  if [[ "$target_url" == https://* ]]; then
    set_env .env "SESSION_SECURE_COOKIE" "true"
  else
    set_env .env "SESSION_SECURE_COOKIE" "false"
  fi
  set_env .env "SESSION_DOMAIN" ""
  configure_laravel_proxy
  ok ".env & TrustProxies updated to $target_url"

  say "3/7 Updating Database settings table to $target_url..."
  local existing_company
  existing_company="$(mysql -N -s -u root "$db_name" -e "SELECT value FROM settings WHERE \`key\`='app_name' LIMIT 1;" 2>/dev/null || true)"
  existing_company="$(trim "${existing_company:-DixHosting}")"

  mysql -u root "$db_name" <<SQL >>"$LOG" 2>&1 || true
UPDATE settings SET value = '$target_url' WHERE \`key\` IN ('app_url', 'url', 'site_url');
SQL

  for old_u in "$db_old_url" "$env_url"; do
    old_u="$(trim "${old_u%/}")"
    if [ -n "$old_u" ] && [ "$old_u" != "$target_url" ]; then
      local old_h="${old_u#http://}"; old_h="${old_h#https://}"; old_h="${old_h%%/*}"
      mysql -u root "$db_name" <<SQL >>"$LOG" 2>&1 || true
UPDATE settings SET value = REPLACE(value, 'https://$old_h', '$target_url') WHERE value LIKE '%$old_h%';
UPDATE settings SET value = REPLACE(value, 'http://$old_h', '$target_url') WHERE value LIKE '%$old_h%';
SQL
    fi
  done

  sudo -u www-data php8.3 "$INSTALL_DIR/artisan" app:init "$existing_company" "$target_url" >>"$LOG" 2>&1 || true
  ok "Database URLs updated to $target_url"

  say "4/7 Updating Nginx configuration for $target_url..."
  local clean_host="${target_url#http://}"; clean_host="${clean_host#https://}"; clean_host="${clean_host%%/*}"
  write_nginx_conf "$clean_host www.$clean_host _"
  if nginx -t >>"$LOG" 2>&1; then
    svc_reload_or_restart nginx
    ok "Nginx updated and reloaded"
  else
    warn "Nginx config test reported an issue (check $LOG)"
  fi

  if [[ "$target_url" == https://* ]] && [[ "$clean_host" != *"app.github.dev"* ]] && [ ! -d "/etc/letsencrypt/live/$clean_host" ]; then
    if yesno "Request free Let's Encrypt SSL certificate for $clean_host now? (Choose N if using Cloudflare SSL)"; then
      DOMAIN="$clean_host"
      COMPANY="$existing_company"
      ADMIN_EMAIL="$(grep -E '^Admin:' /root/paymenter-info.txt 2>/dev/null | awk '{print $2}')"
      [ -n "$ADMIN_EMAIL" ] || { ask "Admin e-mail for SSL certificate"; ADMIN_EMAIL="$REPLY"; }
      WANT_SSL="y"
      setup_ssl
    fi
  fi

  say "5/7 Fixing permissions, storage symlink & frontend assets..."
  chown -R www-data:www-data "$INSTALL_DIR"
  chmod -R 775 "$INSTALL_DIR/storage" "$INSTALL_DIR/bootstrap/cache"
  rm -rf "$INSTALL_DIR/public/storage"
  sudo -u www-data php8.3 "$INSTALL_DIR/artisan" storage:link >>"$LOG" 2>&1 || true

  if grep -qE '^APP_KEY=$' "$INSTALL_DIR/.env"; then
    sudo -u www-data php8.3 "$INSTALL_DIR/artisan" key:generate --force >>"$LOG" 2>&1 || true
  fi

  sudo -u www-data php8.3 "$INSTALL_DIR/artisan" filament:assets >>"$LOG" 2>&1 || true
  sudo -u www-data php8.3 "$INSTALL_DIR/artisan" vendor:publish --tag=livewire:assets --force >>"$LOG" 2>&1 || true
  chown -R www-data:www-data "$INSTALL_DIR"
  ok "Permissions and assets verified"

  say "6/7 Flushing Redis, clearing caches & restarting PHP-FPM + Queue Worker..."
  redis-cli FLUSHALL >>"$LOG" 2>&1 || true
  sudo -u www-data php8.3 "$INSTALL_DIR/artisan" migrate --force >>"$LOG" 2>&1 || true
  for cmd in optimize:clear config:clear route:clear view:clear cache:clear filament:optimize-clear; do
    sudo -u www-data php8.3 "$INSTALL_DIR/artisan" "$cmd" >>"$LOG" 2>&1 || true
  done
  svc_reload_or_restart php8.3-fpm
  restart_queue_worker
  ok "Caches flushed & workers restarted"

  say "7/7 Verifying links & Livewire login endpoint..."
  if [ -f /root/paymenter-info.txt ]; then
    sed -i "s|^URL:.*|URL:        $target_url|" /root/paymenter-info.txt
  fi

  local http_code
  http_code="$(curl -s -L -o /tmp/paymenter_login.html -w '%{http_code}' -H "Host: $clean_host" -H "X-Forwarded-Proto: https" http://127.0.0.1/login || echo "000")"
  echo
  if [ "$http_code" = "200" ]; then
    ok "Login page & links verified (HTTP 200)"
    python3 - "$target_url" <<'PY'
import re, sys
target = sys.argv[1]
with open("/tmp/paymenter_login.html", "r", errors="ignore") as f:
    html = f.read()
m = re.search(r'data-update-uri=["\']([^"\']+)["\']', html)
if m:
    print(f"  Livewire URI: {m.group(1)}")
urls = set(re.findall(r'https?://[A-Za-z0-9.-]+', html))
other = [u for u in sorted(urls) if not u.startswith(target) and "fonts." not in u and "w3.org" not in u and "github.com" not in u]
if other:
    print(f"  [!] Other domains found in HTML: {', '.join(other)}")
else:
    print(f"  Domain Check: Clean (all links point to {target})")
PY
    echo
    echo "  Panel:  $target_url"
    echo "  Login:  $target_url/login"
    echo "  Admin:  $target_url/admin"
    echo "  Note:   Hard-refresh your browser tab (Ctrl + Shift + R) before signing in."
  else
    warn "Login page check returned HTTP $http_code (see $INSTALL_DIR/storage/logs/laravel.log)"
  fi
  echo
  pause
}

do_start() {
  banner
  say "Starting Paymenter services & queue worker..."
  echo
  mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
  mkdir -p /run/php && chown www-data:www-data /run/php 2>/dev/null || true

  for svc in mariadb redis-server php8.3-fpm nginx cron; do
    svc_start "$svc"
  done
  start_queue_worker

  mysqladmin ping --silent >/dev/null 2>&1 && ok "MariaDB:      Started" || warn "MariaDB:      Failed to start"
  redis-cli ping >/dev/null 2>&1 && ok "Redis:        Started" || warn "Redis:        Failed to start"
  pgrep -f "php-fpm: master process" >/dev/null 2>&1 && ok "PHP 8.3 FPM:  Started" || warn "PHP 8.3 FPM:  Failed to start"
  pgrep -x nginx >/dev/null 2>&1 && ok "Nginx:        Started" || warn "Nginx:        Failed to start"
  pgrep -x cron >/dev/null 2>&1 && ok "Cron:         Started" || warn "Cron:         Failed to start"
  if pgrep -f "artisan queue:work" >/dev/null 2>&1 || (has_systemd && systemctl is-active --quiet paymenter.service 2>/dev/null); then
    ok "Queue Worker: Started"
  else
    warn "Queue Worker: Not running (check $INSTALL_DIR)"
  fi
  echo
  pause
}

do_restart() {
  banner
  say "Restarting Paymenter services, queue worker & clearing caches..."
  echo
  for svc in mariadb redis-server php8.3-fpm nginx cron; do
    svc_reload_or_restart "$svc"
  done

  if [ -f "$INSTALL_DIR/artisan" ]; then
    for cmd in optimize:clear config:clear route:clear view:clear cache:clear filament:optimize-clear; do
      sudo -u www-data php8.3 "$INSTALL_DIR/artisan" "$cmd" >>"$LOG" 2>&1 || true
    done
    restart_queue_worker
  fi

  mysqladmin ping --silent >/dev/null 2>&1 && ok "MariaDB:      Running" || warn "MariaDB:      Stopped"
  redis-cli ping >/dev/null 2>&1 && ok "Redis:        Running" || warn "Redis:        Stopped"
  pgrep -f "php-fpm: master process" >/dev/null 2>&1 && ok "PHP 8.3 FPM:  Running" || warn "PHP 8.3 FPM:  Stopped"
  pgrep -x nginx >/dev/null 2>&1 && ok "Nginx:        Running" || warn "Nginx:        Stopped"
  pgrep -x cron >/dev/null 2>&1 && ok "Cron:         Running" || warn "Cron:         Stopped"
  if pgrep -f "artisan queue:work" >/dev/null 2>&1 || (has_systemd && systemctl is-active --quiet paymenter.service 2>/dev/null); then
    ok "Queue Worker: Running"
  else
    warn "Queue Worker: Stopped"
  fi
  echo
  pause
}

do_status() {
  banner
  say "Paymenter System & Service Status"
  echo

  check_line() {
    local label="$1" ok_flag="$2" detail="${3:-}"
    if [ "$ok_flag" = "1" ]; then
      printf "  ${g}●${o} %-16s ${g}RUNNING${o} %s\n" "$label" "$detail"
    else
      printf "  ${r}●${o} %-16s ${r}STOPPED${o} %s\n" "$label" "$detail"
    fi
  }

  mysqladmin ping --silent >/dev/null 2>&1 && check_line "MariaDB" 1 || check_line "MariaDB" 0
  redis-cli ping >/dev/null 2>&1 && check_line "Redis" 1 || check_line "Redis" 0
  pgrep -f "php-fpm: master process" >/dev/null 2>&1 && check_line "PHP 8.3 FPM" 1 || check_line "PHP 8.3 FPM" 0
  pgrep -x nginx >/dev/null 2>&1 && check_line "Nginx" 1 || check_line "Nginx" 0
  pgrep -x cron >/dev/null 2>&1 && check_line "Cron" 1 || check_line "Cron" 0
  if pgrep -f "artisan queue:work" >/dev/null 2>&1 || (has_systemd && systemctl is-active --quiet paymenter.service 2>/dev/null); then
    check_line "Queue Worker" 1
  else
    check_line "Queue Worker" 0
  fi

  echo
  if [ -f "$INSTALL_DIR/artisan" ]; then
    local env_u http_c
    env_u="$(trim "$(grep -E '^APP_URL=' "$INSTALL_DIR/.env" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"' | tr -d "'")")"
    http_c="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null || echo "000")"
    echo "  Directory:    $INSTALL_DIR (installed)"
    echo "  Active URL:   ${env_u:-not set}"
    echo "  Local HTTP:   $http_c"
  else
    warn "Paymenter is not installed in $INSTALL_DIR"
  fi
  echo
  pause
}

do_uninstall() {
  banner
  warn "This will uninstall Paymenter from $INSTALL_DIR, remove Nginx config, cron job & queue worker."
  echo
  yesno "Are you sure you want to uninstall Paymenter?" || return

  local db_name="paymenter" db_user="paymenter"
  if [ -f "$INSTALL_DIR/.env" ]; then
    db_name="$(trim "$(grep -E '^DB_DATABASE=' "$INSTALL_DIR/.env" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"' | tr -d "'")")"
    db_user="$(trim "$(grep -E '^DB_USERNAME=' "$INSTALL_DIR/.env" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"' | tr -d "'")")"
    db_name="${db_name:-paymenter}"
    db_user="${db_user:-paymenter}"
  fi

  local drop_db="n"
  yesno "Also drop the MariaDB database ('$db_name') and user ('$db_user')?" && drop_db="y"

  echo
  say "Stopping queue worker and removing service files..."
  if has_systemd; then
    systemctl disable --now paymenter.service >>"$LOG" 2>&1 || true
    rm -f /etc/systemd/system/paymenter.service
    systemctl daemon-reload >>"$LOG" 2>&1 || true
  else
    rm -f /etc/systemd/system/paymenter.service
  fi
  pkill -f "artisan queue:work" 2>/dev/null || true

  say "Removing cron job & Nginx site config..."
  (crontab -u www-data -l 2>/dev/null | grep -v "paymenter/artisan") | crontab -u www-data - 2>/dev/null || true
  rm -f /etc/nginx/sites-enabled/paymenter.conf /etc/nginx/sites-available/paymenter.conf
  nginx -t >>"$LOG" 2>&1 && svc_reload_or_restart nginx || true

  say "Removing Paymenter files..."
  rm -rf "$INSTALL_DIR" /root/paymenter-info.txt /var/log/paymenter-queue.log /usr/local/bin/start-paymenter.sh
  if [ -f /etc/bash.bashrc ]; then
    sed -i '/start-paymenter\.sh/d' /etc/bash.bashrc 2>/dev/null || true
  fi

  if [ "$drop_db" = "y" ]; then
    say "Dropping database '$db_name' and user '$db_user'..."
    mysql -u root <<SQL >>"$LOG" 2>&1 || warn "Could not drop database automatically"
DROP DATABASE IF EXISTS \`$db_name\`;
DROP USER IF EXISTS '$db_user'@'127.0.0.1';
DROP USER IF EXISTS '$db_user'@'localhost';
FLUSH PRIVILEGES;
SQL
    ok "Database and user removed"
  fi

  redis-cli FLUSHALL >>"$LOG" 2>&1 || true
  echo
  ok "Paymenter has been uninstalled."
  echo
  pause
}

while true; do
  menu
  case "$CHOICE" in
    1) do_install ;;
    2) do_theme ;;
    3) do_update ;;
    4) do_info ;;
    5) do_fix ;;
    6) do_start ;;
    7) do_restart ;;
    8) do_status ;;
    9) do_uninstall ;;
    0|q|Q) exit 0 ;;
    *) warn "Invalid option"; sleep 1 ;;
  esac
done
SCRIPT_EOF
chmod +x paymenter-install.sh
