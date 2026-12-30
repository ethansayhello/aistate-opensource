location = /test/admin {
    if ($host != __RELAY_HOST__) { return 404; }
    return 302 /test/admin/;
}
location ^~ /test/admin/ {
    if ($host != __RELAY_HOST__) { return 404; }
    client_max_body_size 8k;
    # Production's host-wide cookie must never reach the test service.
    set $test_session "";
    if ($http_cookie ~ "(?:^|;\s*)(__Secure-AIStateTest=[A-Za-z0-9_-]{43})(?:;|$)") {
        set $test_session $1;
    }
    proxy_pass http://127.0.0.1:18789/admin/;
    proxy_set_header Host $host;
    proxy_set_header Cookie $test_session;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header Connection "";
    proxy_hide_header X-Powered-By;
}
location ^~ /test/ {
    if ($uri !~ ^/test/(health$|v1/)) { return 404; }
    proxy_pass http://127.0.0.1:18789/;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header Cookie "";
    proxy_hide_header Set-Cookie;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $aistate_connection;
    proxy_read_timeout 90s;
    proxy_buffering off;
}
