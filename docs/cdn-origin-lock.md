# Locking the origin to the CDN

With a CDN in front, the origin should answer the CDN and nobody else. Otherwise an attacker who learns the origin address skips the WAF, the rate limits and the country rules, and talks to the application directly.

The design uses three layers, each of which works even if another one fails.

1. Cloud firewall. Ports 443 and 8443 on the public address accept connections only from the published CDN ranges (`cdn_cidrs` in Terraform).
2. Firewall VM. The port forwards use an alias with the same ranges as their source. Load the alias from the vendor URL list with a daily refresh, and update the Terraform list on a schedule so the two stay in sync.
3. Web server. The handshake is refused for unknown server names. For known hostnames the handshake completes, and a request without a valid client certificate issued for this origin gets HTTP 400 and never reaches the application (authenticated origin pulls, mutual TLS).

Layers 1 and 2 are address based. Addresses are shared between all customers of the CDN, so on their own they do not prove that the request comes from your zone. Layer 3 does.

## Authenticated origin pulls

The CDN presents a client certificate when it connects to the origin, and the web server verifies it. Two variants:

- Shared vendor certificate. Simple, but it is the same certificate for every customer of the CDN, so any other customer who points their zone at your origin address passes the check.
- Your own CA (recommended). Create a small CA, issue one client certificate, upload the certificate and key to the CDN as your zone certificate, and give the web server only the CA certificate. Destroy the CA key or store it offline; it is needed only to issue a replacement.

Generate on a trusted workstation:

```bash
openssl req -x509 -newkey rsa:4096 -nodes -days 3650 -subj "/CN=origin-pull-ca" \
  -keyout origin-ca.key -out origin-ca.crt
openssl req -newkey rsa:2048 -nodes -subj "/CN=cdn-client" \
  -keyout cdn-client.key -out cdn-client.csr
openssl x509 -req -in cdn-client.csr -CA origin-ca.crt -CAkey origin-ca.key \
  -CAcreateserial -days 1825 -out cdn-client.crt
```

Upload `cdn-client.crt` and `cdn-client.key` to the CDN, enable authenticated origin pulls for the hostname, and copy only `origin-ca.crt` to the server. Put the certificate expiry date in your calendar; renewal before it lapses is the only operational duty this layer adds.

## nginx example

```nginx
# Default server: anything with an unknown name is refused at the handshake.
server {
    listen 443 ssl default_server;
    ssl_reject_handshake on;
}

server {
    listen 443 ssl;
    server_name app.example.com;

    ssl_certificate         /etc/nginx/ssl/origin.crt;   # origin certificate for the CDN leg
    ssl_certificate_key     /etc/nginx/ssl/origin.key;
    ssl_client_certificate  /etc/nginx/ssl/origin-ca.crt;
    ssl_verify_client       on;
    ssl_verify_depth        1;
    ssl_protocols           TLSv1.2 TLSv1.3;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    location / {
        proxy_pass http://127.0.0.1:8090;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto https;
    }
}
```

The origin certificate can be a free certificate issued by the CDN for the origin leg; set the CDN SSL mode to full (strict) so the CDN validates it.

Use one server block per hostname and keep each hostname in its own port forward when the CDN allows it. For the application to see the real client address, trust the CDN's forwarding header only when the connection comes from the CDN ranges (`set_real_ip_from` or a `geo` check), never globally.

## HSTS

`Strict-Transport-Security` tells browsers to use HTTPS only for the domain. Roll it out in steps: start with a short `max-age` (a day), check that nothing breaks, then extend to a year. Enable `includeSubDomains` only after every subdomain serves HTTPS. Add the `preload` flag and submit the domain to the preload list only when you are sure; removal is slow. Enable the CDN's own "Always use HTTPS" redirect and a minimum TLS version of 1.2.

## Test

Two different things are tested, and they fail in different ways.

From the internet, outside the CDN ranges, nothing answers: connections to 443 and 8443 on the firewall address time out, because the cloud firewall drops them before the VM. There is no TLS handshake to look at.

The web server layer is tested from inside the private network, for example from the firewall shell, directly against the origin private address (the port is 443 after the port forward):

```bash
# 1. No client certificate. The TLS handshake completes and nginx answers HTTP 400
#    ("No required SSL certificate was sent", nginx error 496).
curl -sk --resolve app.example.com:443:10.10.1.20 https://app.example.com/ -o /dev/null -w '%{http_code}\n'

# 2. A client certificate from another CA. Also HTTP 400, but with
#    "The SSL certificate error" (nginx error 495): certificate presented, not trusted.
curl -sk --cert other.crt --key other.key --resolve app.example.com:443:10.10.1.20 https://app.example.com/ -o /dev/null -w '%{http_code}\n'

# 3. The CDN client certificate. Expect the application response (200).
curl -sk --cert cdn-client.crt --key cdn-client.key --resolve app.example.com:443:10.10.1.20 https://app.example.com/ -o /dev/null -w '%{http_code}\n'

# 4. Unknown server name. The handshake itself is refused by ssl_reject_handshake;
#    curl exits with a TLS alert error and receives no HTTP response at all.
curl -sv --resolve other.example.net:443:10.10.1.20 https://other.example.net/ -o /dev/null
```

Cases 1 and 2 are certificate rejections after the handshake (an HTTP status), case 4 is a handshake rejection (no status). Mixing them up hides real faults, such as a missing `ssl_verify_client` that would make case 1 return 200.
