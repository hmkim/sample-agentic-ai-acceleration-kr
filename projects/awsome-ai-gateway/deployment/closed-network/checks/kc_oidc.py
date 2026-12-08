#!/usr/bin/env python3
"""kc_oidc.py — headless OIDC Authorization Code + PKCE login against Keycloak (ID/PW + TOTP).

Emulates what a desktop CLI does with a browser (gateway-cli: loopback redirect http://localhost:8090/callback),
without a browser: the Keycloak login pages are plain HTML forms. Used on the JumpBox for the automated
scenarios (C-3/C-4/C-7/K-2/K-3/K-5). Browser-only UX (admin-ui PKCE) stays manual.

  uv run --with requests kc_oidc.py --issuer https://idp.example.com/realms/demo --client-id awsome-ai-gateway \
      --redirect-uri http://localhost:8090/callback --user dev1@example.com --password-env KC_PW --totp-env KC_OTP \
      --scopes "openid profile email offline_access" [--insecure-hosts-override]

Prints the token response (id_token claims decoded, refresh_token presence). Never prints secrets.
Dependencies: requests only. TOTP is implemented here (RFC 6238, HMAC-SHA1, 30s, 6 digits) over the RAW secret
bytes that Keycloak stores (the QR code shown to humans is base32 of those same bytes).
"""
import argparse, base64, hashlib, hmac, html, json, os, re, secrets, struct, sys, time, urllib.parse as up

import requests


def totp_now(raw_secret: str, period: int = 30, digits: int = 6, t: float | None = None) -> str:
    key = raw_secret.encode()
    counter = int((t if t is not None else time.time()) // period)
    msg = struct.pack(">Q", counter)
    h = hmac.new(key, msg, hashlib.sha1).digest()
    o = h[-1] & 0x0F
    code = (struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % (10 ** digits)
    return str(code).zfill(digits)


def b64url_json(seg: str) -> dict:
    seg += "=" * (-len(seg) % 4)
    return json.loads(base64.urlsafe_b64decode(seg))


def _form(html_text: str, form_id: str):
    m = re.search(r'<form[^>]*id="%s"[^>]*action="([^"]+)"' % re.escape(form_id), html_text) or \
        re.search(r'<form[^>]*action="([^"]+)"[^>]*id="%s"' % re.escape(form_id), html_text)
    if not m:
        return None, {}
    action = html.unescape(m.group(1))
    hidden = {k: html.unescape(v) for k, v in re.findall(r'<input[^>]*type="hidden"[^>]*name="([^"]+)"[^>]*value="([^"]*)"', html_text)}
    return action, hidden


class KeycloakOIDC:
    def __init__(self, issuer: str, client_id: str, redirect_uri: str, scopes: str = "openid profile email", verify=True, timeout=20):
        self.issuer = issuer.rstrip("/")
        self.client_id, self.redirect_uri, self.scopes = client_id, redirect_uri, scopes
        self.s = requests.Session(); self.s.verify = verify; self.timeout = timeout
        self.s.headers["User-Agent"] = "kc_oidc-headless/1.0"

    def discovery(self) -> dict:
        r = self.s.get(self.issuer + "/.well-known/openid-configuration", timeout=self.timeout); r.raise_for_status(); return r.json()

    def login(self, username: str, password: str, totp_secret: str | None):
        """Returns dict(step_log=[...], code=..., tokens=..., id_claims=...) or raises RuntimeError with the failing step."""
        log = []
        verifier = secrets.token_urlsafe(64)[:96]
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        state, nonce = secrets.token_urlsafe(16), secrets.token_urlsafe(16)
        auth_url = self.issuer + "/protocol/openid-connect/auth?" + up.urlencode({
            "client_id": self.client_id, "redirect_uri": self.redirect_uri, "response_type": "code", "scope": self.scopes,
            "state": state, "nonce": nonce, "code_challenge": challenge, "code_challenge_method": "S256"})
        r = self.s.get(auth_url, timeout=self.timeout, allow_redirects=True)
        log.append(("auth", r.status_code, r.url.split("?")[0]))
        if "/SSO/redirect" in r.url and "idp." not in r.url.split("/")[2]:
            raise RuntimeError("auth: redirected to an access gate in front of the IdP (use the internal route)")
        action, hidden = _form(r.text, "kc-form-login")
        if not action:
            raise RuntimeError("auth: login form not found (status %s)" % r.status_code)
        data = dict(hidden); data.update({"username": username, "password": password, "credentialId": ""})
        r = self.s.post(action, data=data, timeout=self.timeout, allow_redirects=False)
        log.append(("password", r.status_code))
        # Keycloak answers 200 with the next form (OTP) or 302 to redirect_uri (no OTP) or 200 login page again (bad creds)
        if r.status_code == 200:
            otp_action, otp_hidden = _form(r.text, "kc-otp-login-form")
            if otp_action:
                if not totp_secret:
                    raise RuntimeError("otp: required but no TOTP secret given")
                d = dict(otp_hidden); d.update({"otp": totp_now(totp_secret), "login": "Sign In"})
                r = self.s.post(otp_action, data=d, timeout=self.timeout, allow_redirects=False)
                log.append(("otp", r.status_code))
            elif _form(r.text, "kc-form-login")[0]:
                raise RuntimeError("password: rejected (login form shown again)")
            elif "kc-totp-settings-form" in r.text or 'id="totp"' in r.text:
                raise RuntimeError("otp: Configure OTP required action shown (user has no OTP credential)")
        if r.status_code != 302:
            raise RuntimeError("login: unexpected status %s after credentials (body %d bytes)" % (r.status_code, len(r.text)))
        loc = r.headers.get("Location", "")
        if not loc.startswith(self.redirect_uri):
            raise RuntimeError("login: unexpected redirect %s" % loc.split("?")[0])
        q = dict(up.parse_qsl(up.urlsplit(loc).query))
        if q.get("state") != state:
            raise RuntimeError("login: state mismatch")
        if "error" in q:
            raise RuntimeError("login: error=%s %s" % (q.get("error"), q.get("error_description", "")))
        code = q["code"]
        r = self.s.post(self.issuer + "/protocol/openid-connect/token", data={
            "grant_type": "authorization_code", "client_id": self.client_id, "code": code,
            "redirect_uri": self.redirect_uri, "code_verifier": verifier}, timeout=self.timeout)
        log.append(("token", r.status_code))
        if r.status_code != 200:
            raise RuntimeError("token: %s %s" % (r.status_code, r.text[:200]))
        tokens = r.json()
        claims = b64url_json(tokens["id_token"].split(".")[1])
        if claims.get("nonce") != nonce:
            raise RuntimeError("token: nonce mismatch")
        return {"step_log": log, "code": code, "tokens": tokens, "id_claims": claims}

    def refresh(self, refresh_token: str) -> requests.Response:
        return self.s.post(self.issuer + "/protocol/openid-connect/token", data={
            "grant_type": "refresh_token", "client_id": self.client_id, "refresh_token": refresh_token}, timeout=self.timeout)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--issuer", required=True); ap.add_argument("--client-id", default="awsome-ai-gateway")
    ap.add_argument("--redirect-uri", default="http://localhost:8090/callback")
    ap.add_argument("--scopes", default="openid profile email")
    ap.add_argument("--user", required=True); ap.add_argument("--password-env", default="KC_PW"); ap.add_argument("--totp-env", default="KC_OTP")
    ap.add_argument("--out", help="write full token response JSON here (0600)")
    a = ap.parse_args()
    pw, otp = os.environ.get(a.password_env), os.environ.get(a.totp_env)
    if not pw:
        sys.exit("password env %s not set" % a.password_env)
    kc = KeycloakOIDC(a.issuer, a.client_id, a.redirect_uri, a.scopes)
    try:
        res = kc.login(a.user, pw, otp)
    except RuntimeError as e:
        print("FAIL", e); sys.exit(2)
    c = res["id_claims"]
    summary = {"steps": res["step_log"], "sub": c.get("sub"), "preferred_username": c.get("preferred_username"), "email": c.get("email"),
               "roles": c.get("roles"), "aud": c.get("aud"), "iss": c.get("iss"), "exp_in_s": c.get("exp", 0) - int(time.time()),
               "has_refresh_token": "refresh_token" in res["tokens"], "scope": res["tokens"].get("scope")}
    print(json.dumps(summary, ensure_ascii=False))
    if a.out:
        fd = os.open(a.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600); os.write(fd, json.dumps(res["tokens"]).encode()); os.close(fd)


if __name__ == "__main__":
    main()
