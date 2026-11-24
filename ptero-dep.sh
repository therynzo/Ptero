#!/bin/bash

# Exit immediately if any command fails
set -e
export DEBIAN_FRONTEND=noninteractive

# Ensure the script is run as root
if [ "$EUID" -ne 0 ]; then
  echo "Please run this script as root (use: sudo bash $0)"
  exit 1
fi

echo "=== 1. Updating system packages ==="
apt update && apt upgrade -y

echo "=== 2. Installing base system utilities ==="
apt install -y software-properties-common curl apt-transport-https ca-certificates gnupg lsb-release tar unzip git cron

# Detect OS (Ubuntu or Debian) to configure the PHP repository
OS=$(grep -E '^ID=' /etc/os-release | cut -d'=' -f2 | tr -d '"')

echo "=== 3. Adding PHP 8.3 repository for $OS ==="
if [ "$OS" = "ubuntu" ]; then
  LC_ALL=C.UTF-8 add-apt-repository -y ppa:ondrej/php
elif [ "$OS" = "debian" ]; then
  curl -sSLo /usr/share/keyrings/deb.sury.org-php.gpg https://packages.sury.org/php/apt.gpg
  echo "deb [signed-by=/usr/share/keyrings/deb.sury.org-php.gpg] https://packages.sury.org/php/ $(lsb_release -sc) main" > /etc/apt/sources.list.d/php.list
else
  echo "Unsupported OS: $OS. This script supports Ubuntu and Debian."
  exit 1
fi

apt update

echo "=== 4. Installing PHP 8.3 and required extensions ==="
apt install -y php8.3 php8.3-{common,cli,gd,mysql,mbstring,bcmath,xml,fpm,curl,zip,intl,redis}

echo "=== 5. Installing MariaDB, Nginx, Redis, and Certbot ==="
apt install -y mariadb-server nginx redis-server certbot python3-certbot-nginx

echo "=== 6. Installing Composer ==="
curl -sS https://getcomposer.org/installer | php -- --install-dir=/usr/local/bin --filename=composer

echo "=== 7. Enabling and starting services ==="
systemctl enable --now mariadb
systemctl enable --now nginx
systemctl enable --now redis-server
systemctl enable --now php8.3-fpm
systemctl enable --now cron

echo "=========================================================="
echo "All Pterodactyl Panel dependencies are installed and running!"
echo "PHP: $(php -v | head -n 1)"
echo "Composer: $(composer --version)"
echo "=========================================================="
