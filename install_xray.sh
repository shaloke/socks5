#!/bin/bash

# ==========================================
# Xray 链式代理全自动部署脚本 (Nginx + VLESS + WS + 住宅代理)
# ==========================================

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
PLAIN='\033[0m'

# 检查是否为 root 用户
[[ $EUID -ne 0 ]] && echo -e "${RED}错误：${PLAIN} 必须使用 root 用户运行此脚本！\n" && exit 1

echo -e "${GREEN}正在初始化安装环境...${PLAIN}"
apt update -y && apt install -y curl wget nginx certbot socat
systemctl stop nginx

# ==========================================
# 用户输入环节
# ==========================================
echo -e "\n${YELLOW}>>> 请输入你的配置信息 <<<${PLAIN}"

# 1. 获取域名
read -p "请输入你的域名 (例如: vps.example.com): " domain
if [[ -z "${domain}" ]]; then
    echo -e "${RED}域名不能为空！${PLAIN}"
    exit 1
fi

# 2. 获取邮箱
read -p "请输入用于申请证书的邮箱 (例如: admin@example.com): " email
if [[ -z "${email}" ]]; then
    email="admin@localhost.com"
fi

# 3. 住宅代理信息
echo -e "\n${YELLOW}--- 配置住宅代理 (出口) ---${PLAIN}"
echo "请选择住宅代理协议:"
echo "1. Shadowsocks (推荐, 例如 aes-128-gcm)"
echo "2. SOCKS5"
read -p "请选择 [1-2] (默认1): " proxy_type_num
proxy_type_num=${proxy_type_num:-1}

read -p "请输入住宅代理 IP: " res_ip
read -p "请输入住宅代理 端口: " res_port
read -p "请输入 用户名/加密方式 (例如 aes-128-gcm 或 user): " res_user
read -p "请输入 密码: " res_pass

# 4. 生成 UUID
uuid=$(cat /proc/sys/kernel/random/uuid)
path="/vless-path"

# ==========================================
# 开始安装
# ==========================================

# 0. 先开放端口
echo -e "${RED}开放80和443端口${PLAIN}"
ufw allow 80/tcp
ufw allow 443/tcp
ufw reload

# 1. 安装 Xray
echo -e "\n${GREEN}正在安装 Xray...${PLAIN}"
bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

# 2. 申请证书
echo -e "\n${GREEN}正在申请 SSL 证书...${PLAIN}"
certbot certonly --standalone --agree-tos --no-eff-email -d ${domain} -m ${email}

if [[ $? -ne 0 ]]; then
    echo -e "${RED}证书申请失败！请检查域名解析是否正确，或防火墙是否开放 80 端口。【请前往https://dnschecker.org/#A/${domain}查看DNS是否配置完成】${PLAIN}"
    exit 1
fi

cert_file="/etc/letsencrypt/live/${domain}/fullchain.pem"
key_file="/etc/letsencrypt/live/${domain}/privkey.pem"

# 3. 配置 Xray (config.json)
# 根据用户选择构建 outbound 配置
if [[ "${proxy_type_num}" == "1" ]]; then
    # Shadowsocks
    outbound_proxy='{
      "tag": "proxy_residential",
      "protocol": "shadowsocks",
      "settings": {
        "servers": [
          {
            "address": "'${res_ip}'",
            "port": '${res_port}',
            "method": "'${res_user}'",
            "password": "'${res_pass}'"
          }
        ]
      }
    }'
else
    # SOCKS5
    outbound_proxy='{
      "tag": "proxy_residential",
      "protocol": "socks",
      "settings": {
        "servers": [
          {
            "address": "'${res_ip}'",
            "port": '${res_port}',
            "users": [
                {
                    "user": "'${res_user}'",
                    "pass": "'${res_pass}'"
                }
            ]
          }
        ]
      }
    }'
fi

echo -e "\n${GREEN}生成 Xray 配置文件...${PLAIN}"
cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "port": 10000,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
            "level": 0
          }
        ],
        "decryption": "none",
        "fallbacks": [
          {
            "dest": 80
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "path": "${path}"
        }
      }
    }
  ],
  "outbounds": [
    ${outbound_proxy},
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {}
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": [
          "0.0.0.0/0",
          "::/0"
        ],
        "outboundTag": "proxy_residential"
      }
    ]
  }
}
EOF

# 4. 配置 Nginx
echo -e "\n${GREEN}生成 Nginx 配置文件...${PLAIN}"
cat > /etc/nginx/conf.d/vless.conf <<EOF
server {
    listen 80;
    server_name ${domain};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl http2;
    server_name ${domain};

    ssl_certificate ${cert_file};
    ssl_certificate_key ${key_file};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;

    location ${path} {
        if (\$http_upgrade != "websocket") {
            return 404;
        }
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }

    location / {
        root /usr/share/nginx/html;
        index index.html;
    }
}
EOF

# 5. 重启服务
echo -e "\n${GREEN}重启服务中...${PLAIN}"
systemctl restart xray
systemctl restart nginx

# 检查状态
xray_status=$(systemctl is-active xray)
nginx_status=$(systemctl is-active nginx)

if [[ "${xray_status}" == "active" && "${nginx_status}" == "active" ]]; then
    echo -e "\n${GREEN}============== 安装成功！ ==============${PLAIN}"
    echo -e "域名 (Address): ${YELLOW}${domain}${PLAIN}"
    echo -e "端口 (Port): ${YELLOW}443${PLAIN}"
    echo -e "用户ID (UUID): ${YELLOW}${uuid}${PLAIN}"
    echo -e "传输协议 (Network): ${YELLOW}ws${PLAIN}"
    echo -e "路径 (Path): ${YELLOW}${path}${PLAIN}"
    echo -e "TLS: ${YELLOW}开启${PLAIN}"
    echo -e "----------------------------------------"
    echo -e "VLESS 链接 (复制导入):"
    echo -e "${YELLOW}vless://${uuid}@${domain}:443?encryption=none&security=tls&type=ws&host=${domain}&path=${path}#Xray-Chain-Proxy${PLAIN}"
    echo -e "========================================"
else
    echo -e "\n${RED}安装可能存在问题，请检查日志：${PLAIN}"
    echo "Xray 状态: ${xray_status}"
    echo "Nginx 状态: ${nginx_status}"
fi