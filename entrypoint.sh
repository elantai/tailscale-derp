#!/bin/sh
set -e

# Default environment variables
DERP_ADDR=${DERP_ADDR:-":443"}
DERP_HTTP_PORT=${DERP_HTTP_PORT:-"80"}
DERP_STUN_PORT=${DERP_STUN_PORT:-"3478"}
DERP_CERTMODE=${DERP_CERTMODE:-"letsencrypt"}
DERP_CERTDIR=${DERP_CERTDIR:-"/var/lib/derper/certs"}
DERP_HOSTNAME=${DERP_HOSTNAME:-"derp.example.com"}
DERP_VERIFY_CLIENTS=${DERP_VERIFY_CLIENTS:-"false"}

# Ensure cert directory exists
mkdir -p "$DERP_CERTDIR"

# Handle manual certificate mode
if [ "$DERP_CERTMODE" = "manual" ]; then
  CRT_FILE="$DERP_CERTDIR/$DERP_HOSTNAME.crt"
  KEY_FILE="$DERP_CERTDIR/$DERP_HOSTNAME.key"
  
  if [ ! -f "$CRT_FILE" ] || [ ! -f "$KEY_FILE" ]; then
    echo "=================================================================="
    echo "Warning: Certificate or key not found in manual cert mode."
    echo "Generating self-signed certificate for $DERP_HOSTNAME..."
    echo "=================================================================="
    
    # Check if DERP_HOSTNAME is an IP address or a domain name
    case "$DERP_HOSTNAME" in
      *[!0-9.]*)
        SAN="DNS:$DERP_HOSTNAME"
        ;;
      *)
        SAN="IP:$DERP_HOSTNAME"
        ;;
    esac
    
    openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
      -keyout "$KEY_FILE" -out "$CRT_FILE" \
      -subj "/CN=$DERP_HOSTNAME" \
      -addext "subjectAltName=$SAN"
      
    # Output the certificate's SHA256 fingerprint for tailscale ACL configuration
    FINGERPRINT=$(openssl x509 -noout -fingerprint -sha256 -in "$CRT_FILE" | tr -d ":" | cut -d"=" -f2 | tr '[:upper:]' '[:lower:]')
    echo "Self-signed certificate generated successfully!"
    echo "Your certificate SHA256 fingerprint is: sha256-raw:$FINGERPRINT"
    echo "Please configure this fingerprint in your Tailscale ACL 'derpMap' as: 'CertName': 'sha256-raw:$FINGERPRINT'"
    echo "=================================================================="
  fi
fi

# Build arguments for derper
ARGS="-a $DERP_ADDR -http-port $DERP_HTTP_PORT -stun-port $DERP_STUN_PORT -certmode $DERP_CERTMODE -certdir $DERP_CERTDIR -hostname $DERP_HOSTNAME"

if [ "$DERP_VERIFY_CLIENTS" = "true" ]; then
  ARGS="$ARGS -verify-clients"
  echo "Client verification enabled. Make sure tailscaled socket is mapped at /var/run/tailscale/tailscaled.sock"
fi

# Run derper
echo "Starting Tailscale DERP server with args: $ARGS"
exec /app/derper $ARGS
