#!/bin/sh

set -e

sleep 3

_WARP_SERVER=engage.cloudflareclient.com
_WARP_PORT=2408
_NET_PORT=9091

WARP_SERVER="${WARP_SERVER:-$_WARP_SERVER}"
WARP_PORT="${WARP_PORT:-$_WARP_PORT}"
NET_PORT="${NET_PORT:-$_NET_PORT}"

# ✅ Direct API call - no dependency on bit.ly or external scripts
echo "🔄 Generating WARP credentials..."

CF_WARP_BASE="https://api.cloudflareclient.com/v0a2025/reg"

TOS=$(date --utc +"%Y-%m-%dT%H:%M:%S.%3NZ" | awk '{print substr($0, 1, length($0)-1)"-02:00"}')

SECRET_KEY=$(openssl genpkey -algorithm X25519)

private_key=$(echo "$SECRET_KEY" | openssl pkey -outform DER | tail -c 32 | base64)
public_key=$(echo "$SECRET_KEY" | openssl pkey -pubout -outform DER | tail -c 32 | base64)

WARP_PAYLOAD='{
    "tos": "'"$TOS"'",
    "key": "'"$public_key"'",
    "referrer": "'"$_REF"'"
}'

echo "📡 Calling Cloudflare API..."
RESPONSE=$(curl -fsSL -X POST "$CF_WARP_BASE" \
    -H "Content-Type: application/json" \
    -d "$WARP_PAYLOAD")

echo "📦 Response received, parsing credentials..."

CF_ACCOUNT_ID=$(echo "$RESPONSE" | grep -o '"id":"[^"]*' | cut -d'"' -f4 | head -n 1)
CF_TOKEN_ID=$(echo "$RESPONSE" | grep -o '"token":"[^"]*' | cut -d'"' -f4 | head -n 1)
CF_LICENSE=$(echo "$RESPONSE" | grep -o '"license":"[^"]*' | cut -d'"' -f4 | head -n 1)
CF_CLIENT_ID=$(echo "$RESPONSE" | grep -o '"client_id":"[^"]*' | cut -d'"' -f4 | head -n 1)
CF_PUBLIC_KEY=$(echo "$RESPONSE" | grep -o '"public_key":"[^"]*' | cut -d'"' -f4 | head -n 1)
CF_ADDR_V4=$(echo "$RESPONSE" | grep -o '"v4":"[^"]*' | cut -d'"' -f4 | tail -n 1)
CF_ADDR_V6=$(echo "$RESPONSE" | grep -o '"v6":"[^"]*' | cut -d'"' -f4 | tail -n 1)

# Use locally generated private key
CF_PRIVATE_KEY="$private_key"

# ✅ Validate required credentials
if [ -z "$CF_CLIENT_ID" ] || [ -z "$CF_PUBLIC_KEY" ] || [ -z "$CF_PRIVATE_KEY" ] || [ -z "$CF_ADDR_V4" ] || [ -z "$CF_ADDR_V6" ]; then
    echo "❌ Error: failed to parse WARP credentials" >&2
    echo "📋 Full response: $RESPONSE" >&2
    exit 1
fi

echo "✅ WARP credentials obtained successfully"
echo "   Account ID: $CF_ACCOUNT_ID"
echo "   Client ID: $CF_CLIENT_ID"
echo "   IPv4: $CF_ADDR_V4"
echo "   IPv6: $CF_ADDR_V6"

reserved=$(echo "$CF_CLIENT_ID" | base64 -d | od -An -t u1 | awk '{print "["$1", "$2", "$3"]"}' | head -n 1)

if [ -n "$SOCK_USER" ] && [ -n "$SOCK_PWD" ]; then
AUTH_PART='
    "users": [
        {
            "username": "'"$SOCK_USER"'",
            "password": "'"$SOCK_PWD"'"
        }
    ],
'
else
    AUTH_PART=""
fi

DNS_PART='
        "servers": [
            {
                "tag": "remote",
                "type": "tls",
                "server": "dns.quad9.net",
                "domain_resolver": "local",
                "detour": "direct-out"
            },
            {
                "tag": "local",
                "type": "udp",
                "server": "119.29.29.29",
                "detour": "direct-out"
            }
        ],
        "final": "remote",
        "reverse_mapping": true
'

ROUTE_PART='
        "default_domain_resolver": {
            "server": "local",
            "rewrite_ttl": 60
        },
        "rules": [
            {
                "inbound": "mixed-in",
                "action": "sniff"
            },
            {
                "protocol": "dns",
                "action": "hijack-dns"
            },
            {
                "ip_is_private": true,
                "outbound": "direct-out"
            },
            {
                "ip_cidr": [
                    "0.0.0.0/8",
                    "10.0.0.0/8",
                    "127.0.0.0/8",
                    "169.254.0.0/16",
                    "172.16.0.0/12",
                    "192.168.0.0/16",
                    "224.0.0.0/4",
                    "240.0.0.0/4",
                    "52.80.0.0/16",
                    "112.95.0.0/16"
                ],
                "outbound": "direct-out"
            }
        ],
        "auto_detect_interface": true,
        "final": "WARP"
'

PROXY_PART='    
    "endpoints": [
        {
            "tag": "WARP",
            "type": "wireguard",
            "address": [
                "'"${CF_ADDR_V4}"'/32",
                "'"${CF_ADDR_V6}"'/128"
            ],
            "private_key": "'"$CF_PRIVATE_KEY"'",
            "peers": [
                {
                    "address": "'"$WARP_SERVER"'",
                    "port": '"$WARP_PORT"',
                    "public_key": "'"$CF_PUBLIC_KEY"'",
                    "allowed_ips": [
                        "0.0.0.0/0"
                    ],
                    "persistent_keepalive_interval": 30,
                    "reserved": '"$reserved"'
                }
            ],
            "mtu": 1408,
            "udp_fragment": true
        }
    ],
'


echo "⚙️  Generating sing-box config..."
cat <<EOF | tee /etc/sing-box/config.json
{
    "dns": {
$DNS_PART
    },
    "route": {
$ROUTE_PART
    },
    "inbounds": [
        {
            "type": "mixed",
            "tag": "mixed-in",
            "listen": "::",
$AUTH_PART
            "listen_port": $NET_PORT
        }
    ],
$PROXY_PART
    "outbounds": [
        {
            "tag": "direct-out",
            "type": "direct",
            "udp_fragment": true
        }
    ]
}
EOF

if [ ! -e "/usr/bin/rws-cli-v5" ]; then
    printf '#!/bin/sh\nexec sing-box -c /etc/sing-box/config.json run\n' > /usr/bin/rws-cli-v5 && chmod +x /usr/bin/rws-cli-v5
fi

echo "🚀 Starting sing-box..."
exec "$@"
