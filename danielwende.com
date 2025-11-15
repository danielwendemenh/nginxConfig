
# Upstream backend (your app on 8081)
upstream backend {
    server 127.0.0.1:8081;
    keepalive 64;
}

# --------------------------
# HTTP → HTTPS + ACME
# --------------------------
server {
    listen 80;
    listen [::]:80;
    server_name danielwende.com www.danielwende.com;

    # Allow ACME HTTP-01
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        access_log off;
        add_header Cache-Control "no-cache";
    }

    # Everything else → HTTPS
    return 301 https://$host$request_uri;
}

# --------------------------
# HTTPS
# --------------------------
server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name danielwende.com www.danielwende.com;

    # TLS certs
    ssl_certificate     /etc/ssl/cloudflare/danielwende.com.pem;
    ssl_certificate_key /etc/ssl/cloudflare/danielwende.com.key;

    # Modern TLS
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_timeout 1d;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_tickets off;

    # Security headers
    add_header Strict-Transport-Security "max-age=63072000; includeSubDomains; preload" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "same-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=()" always;

    # Optional rate limit (requires a limit_req_zone in http{})
    limit_req zone=req_limit_per_ip burst=20 nodelay;

    # Block sensitive/code files anywhere (belt & suspenders)
    location ~* \.(env|ini|log|sh|php|pl|py|rb|cgi|asp|aspx|jsp|db|sqlite|conf|bak|swp|swo|git|hg|svn|lock)$ {
        deny all;
    }
    # Block hidden files like /.git, /.env, etc.
    location ~ /\.(?!well-known) {
        deny all;
    }

    # --------------------------
    # Public, viewable files ONLY under /files/
    #   e.g. https://danielwende.com/files/sample.pdf
    # --------------------------
    location ^~ /files/ {
        # Serve from disk (no proxy)
        alias /var/www/html/files/;

        # Disallow code/sources inside /files/
        if ($uri ~* \.(js|ts|jsx|tsx|json|yml|yaml|xml|sql|map|php|pl|py|rb|cgi|sh)$) { return 403; }

        # Ensure correct types for common viewables
        types {
            application/pdf  pdf;
            image/png        png;
            image/jpeg       jpg jpeg;
            image/gif        gif;
            image/webp       webp;
            image/svg+xml    svg;
            image/x-icon     ico;
            video/mp4        mp4;
            video/webm       webm;
            audio/mpeg       mp3;
            audio/ogg        ogg;
            audio/wav        wav;
            text/plain       txt;
        }
        default_type application/octet-stream;

        # PDFs: open inline (not download)
        if ($uri ~* \.pdf$) {
            add_header Content-Disposition "inline" always;
        }

        # Files-only CSP so browsers can render viewers
        add_header Content-Security-Policy "
          default-src 'none';
          img-src 'self' data: blob:;
          media-src 'self' blob:;
          object-src 'self' blob: data:;
          frame-src 'self' blob:;
          style-src 'self' 'unsafe-inline';
          worker-src 'self' blob:
        " always;

        add_header X-Content-Type-Options "nosniff" always;

        try_files $uri =404;
    }

    # --------------------------
    # App proxy (React/Express)
    # --------------------------
    location / {
        proxy_http_version 1.1;
        proxy_set_header   Host              $host;
        proxy_set_header   X-Real-IP         $remote_addr;
        proxy_set_header   X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header   X-Forwarded-Proto $scheme;

        # WebSockets
        proxy_set_header   Upgrade           $http_upgrade;
        proxy_set_header   Connection        "upgrade";

        proxy_read_timeout 60s;
        proxy_connect_timeout 60s;

        proxy_pass http://backend;

        add_header Content-Security-Policy "
          default-src 'self';
          img-src 'self' data: blob:;
          font-src 'self' https: data:;
          script-src 'self' 'unsafe-inline' https://static.cloudflareinsights.com;
          style-src 'self' 'unsafe-inline' https:;
          object-src 'self' blob:;
          frame-ancestors 'self' *.danielwende.com;
          frame-src 'self' *.danielwende.com;
          worker-src 'self' blob:;
        " always;

    }

    # --------------------------
    # Custom error pages
    # --------------------------
    error_page 404 /404.html;
    location = /404.html { root /var/www/html; internal; }

    error_page 500 502 503 504 /50x.html;
    location = /50x.html { root /var/www/html; internal; }
}
