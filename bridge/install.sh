#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_NAME="rachio-bridge.service"
USER_NAME="$(whoami)"

echo "=== Installing Rachio Bridge in ${APP_DIR} ==="
python3.11 -m venv "${APP_DIR}/venv"
"${APP_DIR}/venv/bin/pip" install --upgrade pip
"${APP_DIR}/venv/bin/pip" install -r "${APP_DIR}/requirements.txt"

if [ ! -f "${APP_DIR}/rachio_secrets.json" ]; then
  echo ""
  read -rp "Enter your Rachio API Access Token (from app.rach.io -> Account Settings -> GET API KEY): " API_TOKEN
  read -rp "Default zone quick-run minutes: " DEF_MINS
  DEF_MINS="${DEF_MINS:-10}"
  cat <<JSON > "${APP_DIR}/rachio_secrets.json"
{
  "api_token": "${API_TOKEN}",
  "default_zone_minutes": ${DEF_MINS},
  "http_port": 5066,
  "udp_port": 5067
}
JSON
  chmod 600 "${APP_DIR}/rachio_secrets.json"
  echo "Saved rachio_secrets.json with chmod 600."
fi

sudo tee "/etc/systemd/system/${SERVICE_NAME}" > /dev/null <<UNIT
[Unit]
Description=Rachio Smart Sprinkler Local Bridge for SmartThings
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${USER_NAME}
WorkingDirectory=${APP_DIR}
ExecStart=${APP_DIR}/venv/bin/python ${APP_DIR}/bridge.py
Restart=always
RestartSec=5
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable "${SERVICE_NAME}"
sudo systemctl restart "${SERVICE_NAME}"

echo "=== Done! Checking service status ==="
sudo systemctl status "${SERVICE_NAME}" --no-pager
