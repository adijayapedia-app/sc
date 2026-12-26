#!/usr/bin/env bash
# ============================================================
# fix.sh - Perbaikan otomatis VPS Adijaya Tunneling
# ------------------------------------------------------------
# Memperbaiki:
#   1. Xray core hilang (/usr/local/bin/xray)
#   2. Sertifikat SSL hilang (/etc/xray/xray.crt & xray.key)
#   3. nginx & haproxy gagal start (hap.pem kosong / cert hilang)
#   4. Permission /var/log/xray & /run/xray
#   5. Service ws-ovpn failed (whitelist IP, nonaktifkan)
#   6. Renewal SSL otomatis (ssl_renew.sh + cron)
#
# CATATAN:
#   - SSH UDP / udp-custom SENGAJA TIDAK diaktifkan.
#   - Pemakaian: bash fix.sh [domain]
#     Jika argumen domain kosong, dibaca dari /etc/xray/domain
# ============================================================
set -uo pipefail

RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; CYAN=$'\e[36m'; NC=$'\e[0m'
log()  { echo -e "${GREEN}[FIX]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERR]${NC} $*"; }

if [ "$(id -u)" -ne 0 ]; then
  err "Jalankan script ini sebagai root."
  exit 1
fi

LOG_FILE="/root/fix-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1

DOMAIN="${1:-$(cat /etc/xray/domain 2>/dev/null | tr -d '[:space:]')}"
if [ -z "$DOMAIN" ]; then
  err "Domain tidak ditemukan. Jalankan: bash fix.sh namadomain.com"
  exit 1
fi

ACME_DIR="/root/.acme.sh"
ACME="$ACME_DIR/acme.sh"
CERT="/etc/xray/xray.crt"
KEY="/etc/xray/xray.key"

echo -e "${CYAN}==============================================${NC}"
echo -e "${CYAN}  FIX VPS - ADIJAYA TUNNELING${NC}"
echo -e "${CYAN}  Domain : ${DOMAIN}${NC}"
echo -e "${CYAN}  Log    : ${LOG_FILE}${NC}"
echo -e "${CYAN}==============================================${NC}"

# ------------------------------------------------------------
# 1. Pastikan unit xray.service ada & benar
# ------------------------------------------------------------
ensure_xray_unit() {
  if [ ! -f /etc/systemd/system/xray.service ]; then
    log "Membuat unit /etc/systemd/system/xray.service"
    cat > /etc/systemd/system/xray.service <<'UNIT'
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network.target nss-lookup.target

[Service]
User=www-data
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
UNIT
  fi
}

# ------------------------------------------------------------
# 2. Install Xray core jika binary hilang
# ------------------------------------------------------------
install_xray() {
  if [ -x /usr/local/bin/xray ]; then
    log "Xray core sudah terpasang: $(/usr/local/bin/xray version 2>/dev/null | head -1)"
    return 0
  fi

  log "Xray core tidak ditemukan, mengunduh & memasang..."
  mkdir -p /run/xray
  chown www-data:www-data /run/xray 2>/dev/null || true

  cp -a /etc/systemd/system/xray.service "/root/xray.service.bak.$(date +%s)" 2>/dev/null || true

  VER=$(curl -fsSL https://api.github.com/repos/XTLS/Xray-core/releases/latest 2>/dev/null \
        | grep -oE '"tag_name": *"v?[^"]+"' | head -1 | sed -E 's/.*"v?([^"]+)"/\1/')
  [ -n "${VER:-}" ] && log "Versi Xray: $VER" || warn "Gagal cek versi terbaru, memakai default installer"

  INSTALLER="/tmp/xray-install-$$.sh"
  if ! curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o "$INSTALLER"; then
    err "Gagal mengunduh installer Xray"
    return 1
  fi

  if [ -n "${VER:-}" ]; then
    bash "$INSTALLER" install --no-update-service --version "$VER" || warn "Installer Xray mengembalikan error"
  else
    bash "$INSTALLER" install --no-update-service || warn "Installer Xray mengembalikan error"
  fi
  rm -f "$INSTALLER"

  if [ ! -x /usr/local/bin/xray ]; then
    err "Xray gagal terpasang"
    return 1
  fi
  log "Xray berhasil terpasang: $(/usr/local/bin/xray version 2>/dev/null | head -1)"
}

# ------------------------------------------------------------
# 3. Perbaiki permission log & runtime Xray
# ------------------------------------------------------------
fix_permissions() {
  log "Memperbaiki permission /var/log/xray & /run/xray"
  mkdir -p /var/log/xray /run/xray
  touch /var/log/xray/access.log /var/log/xray/error.log \
        /var/log/xray/access2.log /var/log/xray/error2.log
  chown -R www-data:www-data /var/log/xray /run/xray
  chmod 755 /var/log/xray /run/xray
  chmod 644 /var/log/xray/*.log 2>/dev/null || true
}

# ------------------------------------------------------------
# 4. Siapkan acme.sh
# ------------------------------------------------------------
prepare_acme() {
  if [ ! -s "$ACME" ]; then
    log "Mengunduh acme.sh..."
    mkdir -p "$ACME_DIR"
    curl -fsSL https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh -o "$ACME" || {
      err "Gagal mengunduh acme.sh"
      return 1
    }
    chmod +x "$ACME"
  fi
}

# ------------------------------------------------------------
# 5. Sertifikat SSL + hap.pem
# ------------------------------------------------------------
fix_ssl() {
  prepare_acme || return 1

  if [ -s "$CERT" ] && [ -s "$KEY" ] && \
     openssl x509 -checkend 604800 -noout -in "$CERT" >/dev/null 2>&1; then
    log "Sertifikat SSL masih valid."
  else
    log "Sertifikat SSL hilang/kadaluarsa, menerbitkan sertifikat..."
    systemctl stop haproxy nginx >/dev/null 2>&1 || true

    "$ACME" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
    "$ACME" --register-account -m "admin@${DOMAIN}" --server letsencrypt >/dev/null 2>&1 || true

    STORED="$ACME_DIR/${DOMAIN}_ecc/fullchain.cer"
    STOREDKEY="$ACME_DIR/${DOMAIN}_ecc/${DOMAIN}.key"
    if [ -s "$STORED" ] && [ -s "$STOREDKEY" ] && \
       openssl x509 -checkend 604800 -noout -in "$STORED" >/dev/null 2>&1; then
      log "Memakai sertifikat acme.sh yang masih berlaku."
    else
      if ! "$ACME" --issue -d "$DOMAIN" --standalone -k ec-256; then
        warn "Issue biasa gagal, mencoba dengan --force..."
        "$ACME" --issue -d "$DOMAIN" --standalone -k ec-256 --force || {
          err "Gagal menerbitkan SSL. Pastikan DNS ${DOMAIN} mengarah ke IP VPS dan port 80 terbuka."
          return 1
        }
      fi
    fi

    "$ACME" --installcert -d "$DOMAIN" --ecc \
      --fullchain-file "$CERT" --key-file "$KEY" || {
      err "Gagal memasang sertifikat SSL"
      return 1
    }
    chmod 644 "$CERT" "$KEY"
    log "Sertifikat SSL berhasil dipasang."
  fi

  if [ -s "$CERT" ] && [ -s "$KEY" ]; then
    cat "$CERT" "$KEY" > /etc/haproxy/hap.pem
    chmod 644 /etc/haproxy/hap.pem
    log "hap.pem (HAProxy) diperbarui."
  else
    err "File cert/key tidak tersedia, HAProxy tidak bisa berjalan."
    return 1
  fi
}

# ------------------------------------------------------------
# 6. Konfigurasi renewal SSL otomatis
# ------------------------------------------------------------
fix_ssl_renew() {
  cat > /usr/local/bin/ssl_renew.sh <<'EOF'
#!/bin/bash
systemctl stop haproxy
systemctl stop nginx
/root/.acme.sh/acme.sh --cron --home /root/.acme.sh > /root/renew_ssl.log 2>&1
if [ -s /etc/xray/xray.crt ] && [ -s /etc/xray/xray.key ]; then
  cat /etc/xray/xray.crt /etc/xray/xray.key > /etc/haproxy/hap.pem
  chmod 644 /etc/haproxy/hap.pem
fi
systemctl start nginx
systemctl start haproxy
EOF
  chmod +x /usr/local/bin/ssl_renew.sh

  if ! crontab -l 2>/dev/null | grep -q 'ssl_renew.sh'; then
    (crontab -l 2>/dev/null; echo '15 03 */3 * * /usr/local/bin/ssl_renew.sh') | crontab -
    log "Cron renewal SSL ditambahkan."
  fi
}

# ------------------------------------------------------------
# 7. Restart semua service inti
# ------------------------------------------------------------
restart_services() {
  log "Me-restart service..."
  systemctl daemon-reload
  systemctl enable xray nginx haproxy >/dev/null 2>&1 || true

  systemctl reset-failed xray >/dev/null 2>&1 || true
  systemctl restart xray
  sleep 2
  if ! systemctl is-active --quiet xray; then
    err "xray gagal start:"
    journalctl -u xray -n 8 --no-pager --output=cat | tail -5
  fi

  if nginx -t >/dev/null 2>&1; then
    systemctl reset-failed nginx >/dev/null 2>&1 || true
    systemctl restart nginx || warn "nginx gagal restart"
  else
    err "Konfigurasi nginx tidak valid:"
    nginx -t 2>&1
  fi

  if haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1; then
    systemctl reset-failed haproxy >/dev/null 2>&1 || true
    systemctl restart haproxy || warn "haproxy gagal restart"
  else
    err "Konfigurasi haproxy tidak valid:"
    haproxy -c -f /etc/haproxy/haproxy.cfg 2>&1
  fi
}

# ------------------------------------------------------------
# 8. Nonaktifkan ws-ovpn yang failed (whitelist IP)
# ------------------------------------------------------------
handle_ws_ovpn() {
  if systemctl is-failed --quiet ws-ovpn 2>/dev/null; then
    warn "ws-ovpn.service failed (whitelist IP/legacy). Menonaktifkan..."
    systemctl disable --now ws-ovpn >/dev/null 2>&1 || true
    systemctl reset-failed ws-ovpn >/dev/null 2>&1 || true
  fi
}

# ------------------------------------------------------------
# Eksekusi
# ------------------------------------------------------------
install_xray || warn "Xray core bermasalah"
ensure_xray_unit
fix_permissions
fix_ssl || warn "SSL bermasalah"

if [ -x /usr/local/bin/xray ] && [ -s /etc/xray/config.json ]; then
  log "Tes konfigurasi Xray..."
  /usr/local/bin/xray run -test -config /etc/xray/config.json 2>&1 | tail -1
fi

fix_ssl_renew
restart_services
handle_ws_ovpn

echo ""
echo -e "${CYAN}================= HASIL AKHIR =================${NC}"
for s in xray nginx haproxy; do
  st=$(systemctl is-active "$s" 2>/dev/null || true)
  if [ "$st" = "active" ]; then
    echo -e "  ${GREEN}[ONLINE]${NC}  $s"
  else
    echo -e "  ${RED}[OFFLINE]${NC} $s"
  fi
done
UDP_ST=$(systemctl is-active udp-custom 2>/dev/null || true)
echo -e "  [INFO]    udp-custom (SSH UDP) : ${UDP_ST:-tidak aktif (sengaja off)}"
echo -e "${CYAN}===============================================${NC}"
echo -e "Log tersimpan di: ${LOG_FILE}"
echo ""

if systemctl is-active --quiet xray && systemctl is-active --quiet nginx && systemctl is-active --quiet haproxy; then
  log "Semua service inti sudah ONLINE."
  exit 0
else
  err "Masih ada service inti yang OFFLINE, cek log di atas."
  exit 1
fi
