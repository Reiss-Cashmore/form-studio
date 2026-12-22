# C · The TLS edge: Caddy, a name, and the iPad's trust

Delivers: `https://formstudio.local:8443` on the LAN, trusted by the iPad, in front of the loopback engine.
Depends on A. Unblocks D (the Home Screen web app) and hardens B.

## 1. Why an edge, and why a name

- `form/server.py` has no TLS and should not grow any (`docs/HTTP_API.md`: "put a TLS proxy in front of a remote
  bind"). One process owns the designs; a second terminates TLS and nothing else.
- A Home Screen web app on iOS needs a **secure context the device trusts** for its service worker (`04-web-client.md`
  §5). Safari itself works over plain HTTP; the installable app does not.
- A name, not an address: the iPad stores the pairing link; a DHCP lease change must not break it. Raspberry Pi OS
  runs avahi, so `formstudio.local` resolves from iOS and macOS without a DNS server. Set the hostname
  (`/etc/hostname`, `hostnamectl set-hostname formstudio`) and keep a DHCP reservation anyway.

## 2. Current state (as of `1a0ae20a`)

Nothing: `server.py` is served directly on loopback; `packaging/pi/` has no edge. The engine's `_static`
(`form/server.py:703`) sets no cache headers; the service worker (module D) needs `/sw.js` sent with `Cache-Control:
no-cache`, which is a one-line special case there.

## 3. Design

```
iPad ── https://formstudio.local:8443 ──► caddy (system service, :8443 tls internal, :80 for /ca.cer only)
                                              └─► 127.0.0.1:4173 (form serve, remote mode: public_url = https://formstudio.local:8443)
```

- **Port 8443, not 443**: Caddy's automatic HTTPS on 443 would try a public certificate for a `.local` name and
  fail; `tls internal` on an explicit port is unambiguous, and 443 stays free if Tailscale ever takes over.
- **Port 80 serves one file**, the root certificate as DER (`/ca.cer`), so the iPad can fetch it before it trusts
  anything. Nothing else on 80.
- **Caddy passes `Host` through** (its `reverse_proxy` keeps the incoming `Host` by default) and sets
  `X-Forwarded-For`; the engine's guard (module B §2.2) therefore sees `Host: formstudio.local`, which
  `public_url` names, and logs the iPad's address from `X-Forwarded-For`.

### 3.1 The site file

```
# /etc/caddy/Caddyfile.d/form-studio.caddy   (installed by packaging/pi/setup.sh with a yes)
http://formstudio.local {
	handle /ca.cer {
		root * /var/lib/form-studio
		file_server
	}
	respond 404
}

formstudio.local:8443 {
	tls internal
	encode zstd gzip
	log {
		output file /var/log/caddy/form-studio.log
		format json
	}
	reverse_proxy 127.0.0.1:4173
}
```

`/etc/caddy/Caddyfile` imports `Caddyfile.d/*.caddy` on the Debian package (check the file; if it does not, add
`import Caddyfile.d/*.caddy`). The root certificate lives under the `caddy` user's data directory
(`/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt` on the Debian package): `setup.sh` waits for it
after reloading Caddy (Caddy writes `root.crt` only after loading a `tls internal` site) and converts it once
(`openssl x509 -in root.crt -outform DER -out /var/lib/form-studio/ca.cer`). The log file directory must exist and be
writable by `caddy`.

**HTTP/3 at the edge (build 8, 2026-12-21).** Caddy advertised HTTP/3 with an `Alt-Svc` header (max-age 30 days);
the iPad app cached it, and every QUIC connection then failed the trust check (`-1202`) while Safari passed, so the
failures were not a trust-store problem. The edge now runs protocols `h1 h2` through a global `servers` block in the
main `/etc/caddy/Caddyfile` (not the site file); `setup.sh`'s edge step writes it idempotently at the top of
`/etc/caddy/Caddyfile` before `import Caddyfile.d/*.caddy`. An app that already cached h3 keeps failing until it is
reinstalled or the 30-day `Alt-Svc` cache expires.

The exact `sudo` commands `setup.sh` runs for this step:

- `sudo mkdir -p /etc/caddy/Caddyfile.d /var/lib/form-studio /var/log/caddy`
- `sudo chown caddy:caddy /var/lib/form-studio /var/log/caddy`
- `sudo cp packaging/pi/caddy/form-studio.caddy /etc/caddy/Caddyfile.d/form-studio.caddy`
- `sudo tee /etc/caddy/Caddyfile` / `sudo tee -a /etc/caddy/Caddyfile` (idempotently ensures the global `servers { protocols h1 h2 }` block at the top and `import Caddyfile.d/*.caddy`)
- `sudo systemctl reload caddy` (or `sudo systemctl start caddy` if inactive)
- `sudo test -f /var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt`
- `sudo openssl x509 -in /var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt -outform DER -out /var/lib/form-studio/ca.cer`
- `sudo chown caddy:caddy /var/lib/form-studio/ca.cer`

### 3.2 The iPad, once

1. Safari → `http://formstudio.local/ca.cer` → "Download" → the Files app → tap `ca.cer` → Settings → "Profile
   Downloaded" → Install.
2. Settings › General › About › Certificate Trust Settings → enable full trust for "Caddy Local Authority".
   Without this step Safari shows "Not Secure" and the service worker refuses to register.
3. Safari → the pairing link (module D §2) → "Add to Home Screen".

Steps 1–2 are the only manual trust steps; they are the price of a private CA without a public name. The pairing page
detects the untrusted case (`fetch('/healthz')` fails with a TLS error while `http://formstudio.local/ca.cer` loads)
and shows these steps.

### 3.3 Alternatives, recorded

- **Tailscale** on the Pi and the iPad: `tailscale serve --bg https+insecure http://127.0.0.1:4173` gives
  `https://<machine>.<tailnet>.ts.net` with a publicly trusted certificate, no CA to install, works away from home.
  Cost: a third party's coordination server in the loop (the design data itself never leaves the tailnet). It is an
  option in `setup.sh`, not the default.
- **A public domain + Let's Encrypt (DNS-01)**: the cleanest trust story; needs a domain and a DNS API token. Not
  assumed.

## 4. Interfaces

- Files: `/etc/caddy/Caddyfile.d/form-studio.caddy`, `/var/lib/form-studio/ca.cer`, `/var/log/caddy/`.
- Engine: `[server] host = "127.0.0.1"`, `allow_remote = true`, `public_url = "https://formstudio.local:8443"`,
  `secure_cookie` true by derivation.
- One engine change: `_static` sends `Cache-Control: no-cache` for `/sw.js` and the manifest (module D §5).

## 5. Rules that bind

- Privacy: Caddy's log holds IPs, paths and statuses; it is local to the Pi and rotates via Caddy's own `log` block
  in `packaging/pi/caddy/form-studio.caddy` (`roll_size 20MiB`, `roll_keep 3`). Do not also install a `logrotate`
  config for `/var/log/caddy/form-studio.log` (two rotators would fight). Never log the pairing link: it appears only
  in the fragment, which never reaches a server.
- The token never appears in a Caddy log: the fragment is client-side, the header is not logged by Caddy by default,
  and the engine's own access line drops the query string (module B §2.7).

## 6. Tests and acceptance

- `curl -sI https://formstudio.local:8443/healthz` from a laptop that trusts the CA (or `curl -k` for the shape) → 200.
- `curl -sI http://formstudio.local/ca.cer` → 200, `application/pkix-cert`; `curl -si http://formstudio.local/` → 404.
- On the iPad: Safari shows no warning; the pairing page's trust check passes; "Add to Home Screen" launches the
  app standalone (module D).
- `tests/test_packaging_pi.py` checks the site file has `tls internal`, the `:8443` address, and that `/ca.cer` is
  the only plain-HTTP route.

## 7. Risks and open questions

- The internal CA's certificate lifetime (Caddy: 10 years for the root, 12 years? — read Caddy's docs for the
  version apt ships) and what "re-trust" would mean if the Pi's data directory were rebuilt: the root must be backed
  up with the Pi (`/var/lib/caddy`) or every paired device re-trusts.
- Some routers' client isolation blocks mDNS or client-to-client traffic; the symptom is "formstudio.local not
  found" or a timeout; the fallback is the Pi's IP in `public_url`.
