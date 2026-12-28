# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
"""The auth-proxy sidecar config: constant text, and what it does to requests.

Static half: every config file run.sh stages for the sidecar is a quoted
heredoc, so its `{$VAR}` / `{env.VAR}` references reach Caddy unexpanded and no
credential is ever baked into a staged file. Each heredoc is run through bash
with those variables set and must come out byte for byte.

Behavioural half: run.sh's own staging functions write the gh, glab, api, jira
and confluence site config into a temp dir, a real Caddy serves it, and mock
upstreams record what arrives. Skipped unless a `caddy` binary is on PATH (or named by CADDY_BIN) —
use the version pinned in run.sh's PROXY_IMAGE; CI copies it out of that image
and sets CLAUDE_DOCKER_TEST_REQUIRE_CADDY=1 so a missing binary fails. gh's sites listen on :443 in
the sidecar; here each gets a free port instead. Docker-level wiring
(--add-host, env in the agent container) is covered by
tests/integration/gh-proxy-integration.sh and tests/bats/run.bats.

Stdlib only, so CI's unit-test step keeps running with no install step.
"""

import http.client
import http.server
import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path

RUN_SH = Path(__file__).resolve().parent.parent / "run.sh"
HEREDOC = re.compile(
    r"^[ \t]*cat <<(\S+) >\"\$1/([^\"]+)\"[^\n]*\n(.*?\n)(\w+)\n",
    re.S | re.M,
)
SECRETS = {
    "GH_PROXY_BASIC": "Basic LEAK", "GH_PROXY_BEARER": "Bearer LEAK",
    "GLAB_PROXY_BEARER": "Bearer LEAK", "GLAB_PROXY_BASIC": "Basic LEAK",
    "API_PROXY_KEY": "LEAK", "API_PROXY_BEARER": "Bearer LEAK",
    "GH_HOST_TOKEN": "LEAK", "GLAB_HOST_TOKEN": "LEAK",
    "GLAB_PROXY_SITE": "LEAK", "GLAB_PROXY_UPSTREAM": "LEAK",
    "API_PROXY_UPSTREAM": "LEAK", "API_PROXY_PREFIX": "LEAK",
    "JIRA_PROXY_SITE": "LEAK", "JIRA_PROXY_UPSTREAM": "LEAK",
    "JIRA_PROXY_PREFIX": "LEAK", "JIRA_PROXY_AUTH": "Basic LEAK",
    "CONFLUENCE_PROXY_SITE": "LEAK", "CONFLUENCE_PROXY_UPSTREAM": "LEAK",
    "CONFLUENCE_PROXY_PREFIX": "LEAK", "CONFLUENCE_PROXY_AUTH": "Bearer LEAK",
}
# A token with everything a pattern-based substitution would trip over.
AWKWARD_TOKEN = "Bearer tok$1-${x}\\2{env.HOME}&"
JIRA_BASIC = "Basic bWVAZXhhbXBsZS5jb206amlyYS1yZWFs"  # me@example.com:jira-real


class ConstantConfigTest(unittest.TestCase):
    def test_every_staged_file_is_written_verbatim(self):
        src = RUN_SH.read_text()
        found = {}
        for m in HEREDOC.finditer(src):
            delim, target, body, end = m.groups()
            self.assertEqual(delim, f"'{end}'", f"{target}: heredoc delimiter must stay single-quoted")
            script = m.group(0).lstrip().replace(f' >"$1/{target}"', "", 1)
            env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), **SECRETS}
            out = subprocess.run(
                ["bash", "-c", script], env=env, capture_output=True, text=True, check=True
            ).stdout
            self.assertEqual(out, body, target)
            self.assertNotIn("LEAK", out, target)
            found[target] = body
        self.assertEqual(
            set(found),
            {"Caddyfile", "sites/gh.caddy", "sites/glab.caddy", "sites/api.caddy", "api-transport.caddy",
             "atlassian-common.caddy", "sites/jira.caddy", "confluence-routes.caddy", "sites/confluence.caddy"},
        )
        # Read per request, as a literal: never substituted into the file, and
        # never through header_up's pattern replacement.
        self.assertIn('"{env.JIRA_PROXY_AUTH}"', found["sites/jira.caddy"])
        self.assertIn('"{env.CONFLUENCE_PROXY_AUTH}"', found["confluence-routes.caddy"])
        for target in ("sites/jira.caddy", "sites/confluence.caddy"):
            self.assertNotIn("header_up", found[target])
            self.assertIn("request>headers delete", found[target])
            self.assertIn("header_down -Set-Cookie", found[target])
        self.assertIn("{env.GH_PROXY_BEARER}", found["sites/gh.caddy"])
        self.assertIn("{env.GLAB_PROXY_BEARER}", found["sites/glab.caddy"])
        self.assertIn("import /etc/caddy/sites/*.caddy", found["Caddyfile"])

    def test_confluence_on_the_jira_site_stages_no_second_site(self):
        with tempfile.TemporaryDirectory() as d:
            env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), **SECRETS}
            subprocess.run(["bash", "-c", 'source "$1"; stage_proxy_root "$2"; stage_jira_proxy_site "$2"; '
                            'stage_confluence_proxy_site "$2" 1', "_", str(RUN_SH), d], env=env, check=True)
            self.assertFalse((Path(d) / "sites" / "confluence.caddy").exists())
            self.assertEqual((Path(d) / "jira-shared.caddy").read_text(), "import /etc/caddy/confluence-routes.caddy\n")
            for f in Path(d).rglob("*.caddy"):
                self.assertNotIn("LEAK", f.read_text(), f.name)

    def test_api_ca_transport_only_for_an_https_upstream(self):
        with tempfile.TemporaryDirectory() as d:
            ca = Path(d) / "ca.pem"
            ca.write_text("x")
            for base, staged in (("https://gw.internal/a", True), ("http://gw.internal:8000", False)):
                with self.subTest(base=base):
                    out = Path(d) / base.split(":")[0]
                    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                           "ANTHROPIC_BASE_URL": base, "CLAUDE_DOCKER_API_CA": str(ca)}
                    subprocess.run(["bash", "-c", 'source "$1"; stage_proxy_root "$2"; stage_api_proxy_site "$2"',
                                    "_", str(RUN_SH), str(out)], env=env, check=True)
                    self.assertEqual("tls_trust_pool" in (out / "api-transport.caddy").read_text(), staged)
                    self.assertEqual((out / "api-ca.pem").exists(), staged)

    def test_credential_lines_are_literals(self):
        lines = re.findall(r"echo (\S.*?) >>\"\$1/api-cred\.caddy\"", RUN_SH.read_text())
        self.assertEqual(len(lines), 4)
        for line in lines:
            self.assertRegex(line, r"^'[^'$]*'$", "api-cred lines must be single-quoted constants")


def _free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class _Recorder(http.server.BaseHTTPRequestHandler):
    """Echoes method, path and headers as JSON; /stream sends paced SSE events."""

    protocol_version = "HTTP/1.1"

    def _handle(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        if self.path.endswith("/stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for i in range(3):
                    self.wfile.write(f"data: {i}\n\n".encode())
                    self.wfile.flush()
                    time.sleep(0.5)
            except (BrokenPipeError, ConnectionResetError):
                pass  # the test hangs up after the first event
            return
        body = json.dumps({"method": self.command, "path": self.path,
                           "headers": {k.lower(): v for k, v in self.headers.items()}}).encode()
        self.send_response(200)
        # As a Data Center server does on an authenticated call.
        self.send_header("Set-Cookie", "JSESSIONID=upstream-session; Path=/")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_TRACE = _handle

    def log_message(self, *_):
        pass


CADDY = os.environ.get("CADDY_BIN") or shutil.which("caddy")
# CI sets this so a missing tool fails the run instead of skipping it quietly.
REQUIRE_CADDY = os.environ.get("CLAUDE_DOCKER_TEST_REQUIRE_CADDY") == "1"


def _missing(reason):
    if REQUIRE_CADDY:
        raise RuntimeError(f"{reason}, and CLAUDE_DOCKER_TEST_REQUIRE_CADDY=1 forbids skipping")
    raise unittest.SkipTest(reason)


class SidecarBehaviourTest(unittest.TestCase):
    """gh, glab, api, jira and confluence sites, staged by run.sh itself, served by a real Caddy."""

    @classmethod
    def setUpClass(cls):
        if not CADDY:
            _missing("no caddy binary (set CADDY_BIN or put caddy on PATH)")
        if not shutil.which("openssl"):
            _missing("openssl needed for the private-CA upstream")
        cls.tmp = tempfile.TemporaryDirectory()
        t = Path(cls.tmp.name)
        cls.pki = t / "pki"
        cls.pki.mkdir()
        cls._make_pki()
        cls.servers = []
        cls.glab_up = cls._serve(tls=False)
        cls.api_up = cls._serve(tls=True)

    @classmethod
    def tearDownClass(cls):
        for s in cls.servers:
            s.shutdown()
            s.server_close()
        cls.tmp.cleanup()

    @classmethod
    def _make_pki(cls):
        p = cls.pki
        run = lambda *a: subprocess.run(a, cwd=p, check=True, capture_output=True)  # noqa: E731
        run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key",
            "-out", "ca.pem", "-subj", "/CN=claude-docker-test-ca", "-days", "1")
        run("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", "srv.key",
            "-out", "srv.csr", "-subj", "/CN=localhost")
        (p / "ext").write_text("subjectAltName=DNS:localhost\n")
        run("openssl", "x509", "-req", "-in", "srv.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-out", "srv.pem", "-days", "1", "-extfile", "ext")

    @classmethod
    def _serve(cls, tls):
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Recorder)
        if tls:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(cls.pki / "srv.pem", cls.pki / "srv.key")
            srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        cls.servers.append(srv)
        scheme = "https://localhost" if tls else "http://127.0.0.1"
        return f"{scheme}:{srv.server_address[1]}"

    def _start(self, *, glab_policy="", gh_policy="", api_env=None, api_ca=False, atlassian_shared=False):
        """Stage via run.sh, rehome /etc/caddy and the api port, start Caddy."""
        work = Path(tempfile.mkdtemp(dir=self.tmp.name))
        caddy_dir = work / "caddy"
        self.glab_port, self.api_port, http_port = _free_port(), _free_port(), _free_port()
        self.gh_ports = {h: _free_port() for h in ("github.com", "api.github.com", "uploads.github.com")}
        # Data Center: a site each, Jira under a context path. Cloud
        # (atlassian_shared): one site, Confluence under /wiki.
        self.jira_port = _free_port()
        self.confluence_port = self.jira_port if atlassian_shared else _free_port()
        self.jira_prefix = "" if atlassian_shared else "/jira"
        self.confluence_prefix = "/wiki" if atlassian_shared else ""
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ANTHROPIC_", "CLAUDE_DOCKER_"))}
        env.update(api_env or {"ANTHROPIC_API_KEY": "sk-real",
                               "ANTHROPIC_BASE_URL": self.api_up + "/gw/"})
        if glab_policy:
            (work / "user-policy.caddy").write_text(glab_policy)
            env["CLAUDE_DOCKER_GLAB_POLICY"] = str(work / "user-policy.caddy")
        if gh_policy:
            (work / "user-gh-policy.caddy").write_text(gh_policy)
            env["CLAUDE_DOCKER_GH_POLICY"] = str(work / "user-gh-policy.caddy")
        if api_ca:
            env["CLAUDE_DOCKER_API_CA"] = str(self.pki / "ca.pem")
        script = (
            'set -euo pipefail; source "$1"; d="$2"; stage_proxy_root "$d"; '
            'stage_gh_proxy_site "$d"; stage_glab_proxy_site "$d"; stage_api_proxy_site "$d"; '
            f'stage_jira_proxy_site "$d"; stage_confluence_proxy_site "$d" {int(atlassian_shared)}; '
            'printf "%s\\n%s\\n%s\\n%s\\n" "$API_PROXY_UPSTREAM" "$API_PROXY_PREFIX" '
            '"${API_PROXY_KEY:-}" "${API_PROXY_BEARER:-}"'
        )
        out = subprocess.run(["bash", "-c", script, "_", str(RUN_SH), str(caddy_dir)],
                             env=env, capture_output=True, text=True, check=True).stdout
        upstream, prefix, key, bearer = out.split("\n")[:4]
        for f in caddy_dir.rglob("*"):
            if f.is_file() and f.suffix in (".caddy", "") and f.name != "api-ca.pem":
                txt = f.read_text().replace("/etc/caddy/", f"{caddy_dir}/")
                txt = txt.replace("claude-docker-api-proxy:8080", f"claude-docker-api-proxy:{self.api_port}")
                # The HTTP->HTTPS redirect listener defaults to :80, which an
                # unprivileged user can't bind.
                txt = txt.replace("\tskip_install_trust\n", f"\tskip_install_trust\n\thttp_port {http_port}\n")
                # gh's site addresses carry no port; the sidecar serves :443.
                for host, port in self.gh_ports.items():
                    txt = re.sub(rf"^{re.escape(host)} {{$", f"{host}:{port} {{", txt, flags=re.M)
                f.write_text(txt)
        # The sidecar image's bundle path; this host's may differ.
        transport = caddy_dir / "api-transport.caddy"
        transport.write_text(transport.read_text().replace(
            "/etc/ssl/certs/ca-certificates.crt", ssl.get_default_verify_paths().cafile or "/etc/ssl/certs/ca-certificates.crt"))
        self.caddy_env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(work), "XDG_DATA_HOME": str(work / "data"), "XDG_CONFIG_HOME": str(work / "cfg"),
            "GLAB_PROXY_SITE": f"gl.example.test:{self.glab_port}",
            "GLAB_PROXY_UPSTREAM": self.glab_up,
            "GLAB_PROXY_BEARER": "Bearer glpat-real",
            "GLAB_PROXY_BASIC": "Basic b2F1dGgyOmdscGF0LXJlYWw=",
            "API_PROXY_UPSTREAM": upstream, "API_PROXY_PREFIX": prefix,
            "GH_PROXY_UPSTREAM_GITHUB": self.glab_up, "GH_PROXY_UPSTREAM_API": self.glab_up,
            "GH_PROXY_UPSTREAM_UPLOADS": self.glab_up,
            "GH_PROXY_BEARER": "Bearer ghp-real", "GH_PROXY_BASIC": "Basic eC1hY2Nlc3MtdG9rZW46Z2hwLXJlYWw=",
        }
        # What start_auth_sidecar exports per product: Basic for Jira, a
        # Bearer for Confluence.
        self.caddy_env.update({
            "JIRA_PROXY_SITE": f"atlassian.example.test:{self.jira_port}",
            "JIRA_PROXY_UPSTREAM": self.glab_up, "JIRA_PROXY_PREFIX": self.jira_prefix,
            "JIRA_PROXY_AUTH": JIRA_BASIC,
            "CONFLUENCE_PROXY_SITE": f"atlassian.example.test:{self.confluence_port}",
            "CONFLUENCE_PROXY_UPSTREAM": self.glab_up, "CONFLUENCE_PROXY_PREFIX": self.confluence_prefix,
            "CONFLUENCE_PROXY_AUTH": AWKWARD_TOKEN,
        })
        if key:
            self.caddy_env["API_PROXY_KEY"] = key
        if bearer:
            self.caddy_env["API_PROXY_BEARER"] = bearer
        self.log = work / "caddy.log"
        logf = open(self.log, "w")
        self.addCleanup(logf.close)
        proc = subprocess.Popen([CADDY, "run", "--config", str(caddy_dir / "Caddyfile"), "--adapter", "caddyfile"],
                                env=self.caddy_env, stdout=logf, stderr=subprocess.STDOUT)
        self.addCleanup(proc.wait)
        self.addCleanup(proc.terminate)
        deadline = time.time() + 15
        root = work / "data" / "caddy" / "pki" / "authorities" / "local" / "root.crt"
        while time.time() < deadline:
            if "serving initial configuration" in self.log.read_text() and root.exists():
                break
            self.assertIsNone(proc.poll(), self.log.read_text())
            time.sleep(0.1)
        else:
            self.fail("caddy did not become ready:\n" + self.log.read_text())
        self.glab_ctx = ssl.create_default_context(cafile=str(root))
        # The root exists before the site's leaf is issued; a handshake in
        # between gets TLSV1_ALERT_INTERNAL_ERROR. Ready means one succeeds.
        for name, port in (("gl.example.test", self.glab_port), ("api.github.com", self.gh_ports["api.github.com"]),
                           *(("atlassian.example.test", p) for p in {self.jira_port, self.confluence_port})):
            self._await_handshake(proc, name, port, deadline)
        return caddy_dir

    def _await_handshake(self, proc, name, port, deadline):
        while True:
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=2) as sock:
                    self.glab_ctx.wrap_socket(sock, server_hostname=name).close()
                break
            except (OSError, ssl.SSLError) as e:
                self.assertIsNone(proc.poll(), self.log.read_text())
                if time.time() >= deadline:
                    self.fail(f"caddy never completed a TLS handshake ({e}):\n" + self.log.read_text())
                time.sleep(0.1)

    # -- helpers --

    def audit_log(self, want, timeout=5):
        """Poll the log until an access entry satisfies want; returns (log text, entries)."""
        deadline = time.time() + timeout
        while True:
            log = self.log.read_text()
            # Complete lines only: Caddy may be mid-write on the last one.
            entries = [json.loads(line) for line in log.split("\n")[:-1] if '"handled request"' in line]
            if any(want(e) for e in entries):
                return log, entries
            if time.time() >= deadline:
                self.fail("no matching access log entry:\n" + log)
            time.sleep(0.05)

    def glab(self, method, path, headers=None):
        """Request through the glab site; returns (status, upstream echo or body)."""
        return self._site("gl.example.test", self.glab_port, method, path, headers)

    def gh(self, method, path, headers=None):
        """Request through the api.github.com site; returns (status, upstream echo or body)."""
        return self._site("api.github.com", self.gh_ports["api.github.com"], method, path, headers)

    def jira(self, method, path, headers=None):
        """Request under Jira's base URL; returns (status, upstream echo or body)."""
        return self._site("atlassian.example.test", self.jira_port, method, self.jira_prefix + path, headers)

    def confluence(self, method, path, headers=None):
        """Request under Confluence's base URL; returns (status, upstream echo or body)."""
        return self._site("atlassian.example.test", self.confluence_port, method, self.confluence_prefix + path, headers)

    def _site(self, name, port, method, path, headers):
        # SNI and Host must name the site's host; the socket goes to loopback.
        conn = http.client.HTTPSConnection(name, port, context=self.glab_ctx)
        conn.sock = self.glab_ctx.wrap_socket(socket.create_connection(("127.0.0.1", port)),
                                              server_hostname=name)
        conn.request(method, path, headers=headers or {})
        r = conn.getresponse()
        body = r.read().decode()
        self.last_headers = {k.lower(): v for k, v in r.getheaders()}
        conn.close()
        try:
            return r.status, json.loads(body)
        except ValueError:
            return r.status, body

    def api(self, path, headers=None, method="POST"):
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.api_port}{path}", data=b"{}", method=method,
            headers={"Host": f"claude-docker-api-proxy:{self.api_port}", **(headers or {})})
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode()

    # -- gh --

    def assertGhBlocked(self, method, path, words):
        st, body = self.gh(method, path)
        self.assertEqual(st, 403, f"{method} {path}: {body}")
        self.assertIn("claude-docker gh-proxy policy", body)
        self.assertIn(words, body)

    def test_gh_injects_the_bearer_and_passes_ordinary_calls(self):
        self._start()
        st, echo = self.gh("GET", "/repos/o/r", {"Authorization": "token claude-docker-proxy"})
        self.assertEqual(st, 200)
        self.assertEqual(echo["headers"].get("authorization"), "Bearer ghp-real")
        allowed = (
            ("GET", "/user/keys"), ("GET", "/repos/o/r/hooks"), ("GET", "/repos/o/r/collaborators"),
            ("GET", "/orgs/acme"), ("GET", "/repos/o/r/actions/runners"),
            ("POST", "/repos/o/r/issues"), ("POST", "/repos/o/r/pulls"), ("PATCH", "/repos/o/r/pulls/1"),
            ("PATCH", "/repos/o/r/issues/1"), ("PUT", "/repos/o/r/pulls/1/merge"),
            ("PUT", "/repos/o/r/contents/README.md"), ("POST", "/repos/o/r/git/refs"),
            ("DELETE", "/repos/o/r/git/refs/heads/x"), ("DELETE", "/repos/o/r/collaborators/x"),
            ("DELETE", "/repos/o/r/keys/1"), ("POST", "/repos/o/r/hooks/1/pings"),
            ("POST", "/repos/keys/repo/issues"), ("POST", "/graphql"),
            ("GET", "/orgs/acme/teams/devs/repos"), ("GET", "/repos/o/r/invitations"),
            ("DELETE", "/repos/o/r/invitations/7"), ("DELETE", "/orgs/acme/teams/devs/repos/o/r"),
            ("GET", "/orgs/acme/organization-roles"),
        )
        for method, path in allowed:
            with self.subTest(method=method, path=path):
                self.assertEqual(self.gh(method, path)[0], 200)

    def test_gh_default_policy_blocks_repository_deletion(self):
        self._start()
        # Caddy matches the decoded, cleaned path, so escaped and doubled
        # spellings are caught too, though GitHub doesn't route them.
        for path in ("/repos/o/r", "/repos/o/r/", "/repositories/123", "/repos/o/r?x=1",
                     "//repos/o/r", "/%72epos/o/r"):
            with self.subTest(path=path):
                self.assertGhBlocked("DELETE", path, "repository deletion")

    def test_gh_default_policy_blocks_lasting_grants(self):
        self._start()
        grants = (
            ("POST", "/user/keys"), ("POST", "/user/gpg_keys"), ("POST", "/user/ssh_signing_keys"),
            ("POST", "/user/emails"),
            ("POST", "/repos/o/r/keys"), ("POST", "/repositories/123/keys"),
            ("POST", "/repos/o/r/hooks"), ("POST", "/orgs/acme/hooks"), ("POST", "/organizations/9/hooks"),
            ("POST", "/repos/o/r/transfer"), ("POST", "/repositories/123/transfer"),
            ("POST", "/repos/o/r/actions/runners/registration-token"),
            ("POST", "/repos/o/r/actions/runners/generate-jitconfig"),
            ("POST", "/orgs/acme/actions/runners/registration-token"),
            ("POST", "/organizations/9/actions/runners/generate-jitconfig"),
            ("POST", "/orgs/acme/invitations"), ("POST", "/organizations/9/invitations"),
            # Creating a team takes `maintainers` and `repo_names` in its body.
            ("POST", "/orgs/acme/teams"), ("POST", "/organizations/9/teams"),
            ("POST", "/user/keys?x=1"), ("POST", "/user/keys/"), ("POST", "//user//keys"),
            ("POST", "/%75ser/keys"),
        )
        for method, path in grants:
            with self.subTest(method=method, path=path):
                self.assertGhBlocked(method, path, "outlives the session")
        members = ("/repos/o/r/collaborators/eve", "/repositories/123/collaborators/eve",
                   "/orgs/acme/memberships/eve", "/organizations/9/memberships/eve",
                   "/orgs/acme/teams/devs/memberships/eve", "/organizations/9/teams/devs/memberships/eve",
                   "/teams/42/memberships/eve", "/organizations/9/team/42/memberships/eve",
                   # A team's access to a repository, and organization-wide roles.
                   "/orgs/acme/teams/devs/repos/o/r", "/organizations/9/team/42/repos/o/r",
                   "/organizations/9/teams/42/repos/o/r", "/teams/42/repos/o/r",
                   "/orgs/acme/organization-roles/users/eve/8", "/orgs/acme/organization-roles/teams/devs/8",
                   "/organizations/9/organization-roles/users/eve/8",
                   "/orgs/acme/security-managers/teams/devs", "/organizations/9/security-managers/teams/devs")
        for path in members:
            with self.subTest(path=path):
                self.assertGhBlocked("PUT", path, "adding collaborators")
        # A pending repository invitation's permission, and a team's settings
        # (a new parent team passes on the parent's repository access).
        for path in ("/repos/o/r/hooks/1", "/repos/o/r/hooks/1/config", "/orgs/acme/hooks/1/config",
                     "/repositories/123/hooks/1", "/organizations/9/hooks/1",
                     "/repos/o/r/invitations/7", "/repositories/123/invitations/7",
                     "/orgs/acme/teams/devs", "/organizations/9/team/42", "/teams/42"):
            with self.subTest(path=path):
                self.assertGhBlocked("PATCH", path, "changing a webhook")

    def test_gh_default_policy_covers_an_absolute_form_target(self):
        self._start()
        self.assertGhBlocked("POST", "https://api.github.com/user/keys", "outlives the session")

    def test_gh_default_policy_blocks_repository_and_organization_settings(self):
        self._start()
        for path in ("/repos/o/r", "/repos/o/r/", "/repositories/123", "/orgs/acme", "/organizations/9",
                     "/repos/o/r?visibility=public"):
            with self.subTest(path=path):
                self.assertGhBlocked("PATCH", path, "settings")
        self.assertEqual(self.gh("GET", "/repos/o/r")[0], 200)

    def test_gh_user_policy_extension_is_honoured(self):
        self._start(gh_policy=(
            "@no_ref_delete {\n\tmethod DELETE\n\tpath_regexp ^/repos/[^/]+/[^/]+/git/refs/.*\n}\n"
            'respond @no_ref_delete "blocked by user policy" 403\n'))
        self.assertEqual(self.gh("DELETE", "/repos/o/r/git/refs/heads/x"), (403, "blocked by user policy"))
        self.assertGhBlocked("POST", "/user/keys", "outlives the session")

    def test_gh_audit_log_has_no_token(self):
        self._start()
        self.assertGhBlocked("POST", "/user/keys", "outlives the session")
        self.assertEqual(self.gh("GET", "/user")[0], 200)
        log, _ = self.audit_log(lambda e: e["request"]["host"].startswith("api.github.com")
                                and e["request"]["uri"] == "/user/keys" and e["status"] == 403)
        self.assertNotIn("ghp-real", log)

    # -- glab --

    def test_glab_injects_per_path_class_and_strips_client_credentials(self):
        self._start()
        st, echo = self.glab("GET", "/api/v4/user", {"PRIVATE-TOKEN": "claude-docker-proxy"})
        self.assertEqual(st, 200)
        self.assertEqual(echo["headers"].get("authorization"), "Bearer glpat-real")
        self.assertNotIn("private-token", echo["headers"])
        for path in ("/g/p.git/info/refs?service=git-upload-pack", "/g/p.git/git-receive-pack"):
            with self.subTest(path=path):
                _, echo = self.glab("POST", path, {"Authorization": "Basic Y2xpZW50"})
                self.assertEqual(echo["headers"].get("authorization"), "Basic b2F1dGgyOmdscGF0LXJlYWw=")
        # LFS gets nothing: GitLab's batch response would echo the credential back.
        for path in ("/g/p.git/info/lfs/objects/batch", "/g/p.git/info/lfs/locks",
                     "/g/p.git/gitlab-lfs/objects/" + "0" * 64):
            with self.subTest(path=path):
                st, echo = self.glab("POST", path, {"Authorization": "Basic Y2xpZW50"})
                self.assertEqual(st, 200)
                self.assertNotIn("authorization", echo["headers"])
        _, echo = self.glab("GET", "/g/p/-/tree/main",
                            {"Authorization": "Bearer x", "PRIVATE-TOKEN": "x", "JOB-TOKEN": "x"})
        for h in ("authorization", "private-token", "job-token"):
            self.assertNotIn(h, echo["headers"])

    def test_glab_default_policy_blocks_project_and_group_deletion(self):
        self._start()
        for path in ("/api/v4/projects/123", "/api/v4/projects/123/", "/api/v4/projects/g%2Fsub%2Fp",
                     "/api/v4/projects/g%2fp?x=1", "//api/v4/groups/42", "/api/v4//projects/1",
                     "/api//v4/projects/1", "/api/v4/projects/1.json"):
            for method in ("DELETE", "POST"):  # POST: Rack::MethodOverride (_method=delete)
                with self.subTest(method=method, path=path):
                    st, body = self.glab(method, path)
                    self.assertEqual(st, 403)
                    self.assertIn("claude-docker glab-proxy policy", body)
        st, _ = self.glab("POST", "/api/v4/projects/123", {"X-HTTP-Method-Override": "DELETE"})
        self.assertEqual(st, 403)
        for path in ("/api/v4/projects/123/repository/branches/x", "/api/v4/projects/123/issues/1"):
            with self.subTest(path=path):
                self.assertEqual(self.glab("DELETE", path)[0], 200)
        # The imports are the only POSTs GitLab routes on a bare project or group path.
        for path in ("/api/v4/projects/user/5", "/api/v4/projects/import", "/api/v4/projects/remote-import",
                     "/api/v4/projects/remote-import-s3", "/api/v4/groups/import", "/api//v4/projects/import.json"):
            with self.subTest(path=path):
                self.assertEqual(self.glab("POST", path)[0], 200)

    def test_glab_default_policy_covers_an_absolute_form_target(self):
        # {http.request.uri} is origin-form even for an absolute-form request
        # line, so the anchored matches still apply.
        self._start()
        for method, target in (("DELETE", "https://gl.example.test/api/v4/projects/1"),
                               ("POST", "https://gl.example.test/api/v4/user/personal_access_tokens")):
            with self.subTest(method=method, target=target):
                st, body = self.glab(method, target)
                self.assertEqual(st, 403)
                self.assertIn("claude-docker glab-proxy policy", body)

    def test_glab_default_policy_refuses_escaped_unreserved_characters(self):
        # GitLab's router decodes these, so they could hide a blocked call.
        self._start()
        for method, path in (("DELETE", "/api/v4/%70rojects/123"), ("DELETE", "/%61pi/v4/groups/1"),
                             ("DELETE", "/api/v4/projects/%31%32%33"), ("DELETE", "/api/v4/gro%75ps/1"),
                             ("POST", "/api/v4/user/personal%5Faccess%5ftokens"),
                             ("POST", "/api/v4/personal_access_tokens/self/rotate%2Ejson"),
                             ("POST", "/g/p.git/git-%72eceive-pack"),
                             ("PUT", "/api/v4/personal_access_tokens/self/%72otate")):
            with self.subTest(method=method, path=path):
                st, body = self.glab(method, path)
                self.assertEqual(st, 403)
                self.assertIn("claude-docker glab-proxy policy", body)
        # Reads are not checked (GitLab's docs encode dots in file paths), nor
        # are reserved characters or the query string.
        for path in ("/api/v4/projects/g%2Fp/repository/files/a%20b.txt/raw",
                     "/api/v4/projects/1/repository/files/app%2Fmodels%2Fkey%2Erb?ref=main",
                     "/api/v4/projects/g%2fp/issues?search=%61"):
            with self.subTest(path=path):
                self.assertEqual(self.glab("GET", path)[0], 200)

    def test_glab_default_policy_blocks_project_and_group_settings_changes(self):
        self._start()
        for path in ("/api/v4/projects/123", "/api/v4/projects/g%2Fp?visibility=public",
                     "/api/v4/groups/42/", "//api/v4/projects/1.json"):
            with self.subTest(path=path):
                st, body = self.glab("PUT", path)
                self.assertEqual(st, 403)
                self.assertIn("claude-docker glab-proxy policy", body)
        self.assertEqual(self.glab("GET", "/api/v4/projects/123")[0], 200)

    def test_glab_default_policy_blocks_token_minting(self):
        self._start()
        blocked = (
            ("POST", "/api/v4/personal_access_tokens/self/rotate"),
            ("POST", "/api/v4/personal_access_tokens/17/rotate"),
            ("POST", "/api/v4/user/personal_access_tokens"),
            ("POST", "/api/v4/users/5/personal_access_tokens"),
            ("POST", "/api/v4/users/5/impersonation_tokens"),
            ("POST", "/api/v4/projects/123/access_tokens"),
            ("POST", "/api/v4/projects/g%2Fsub%2Fp/access_tokens"),
            ("POST", "/api/v4/projects/123/access_tokens/9/rotate"),
            ("POST", "/api/v4/groups/42/access_tokens/9/rotate"),
            ("POST", "/api/v4/projects/g%2fp/deploy_tokens?x=1"),
            ("POST", "/api/v4/groups/42/deploy_tokens"),
            ("POST", "/api/v4/deploy_tokens"),
            ("POST", "/api/v4/groups/42/service_accounts/7/personal_access_tokens"),
            ("POST", "//api/v4//personal_access_tokens/self/rotate"),
            ("POST", "/api/v4/projects/123//access_tokens/"),
            ("PUT", "/api/v4/personal_access_tokens/self/rotate"),
            ("POST", "/api//v4/user/personal_access_tokens"),
            ("POST", "/api/v4/user/personal_access_tokens.json"),
            ("POST", "/api/v4/personal_access_tokens/self/rotate.json"),
            ("POST", "/api/v4/projects/123/access_tokens.json?x=1"),
            ("POST", "/api/v4/deploy_tokens.json/"),
            ("POST", "/api/v4/user/keys"),
            ("POST", "/api/v4/user/gpg_keys"),
            ("POST", "/api/v4/user/emails"),
            ("POST", "/api/v4/users/5/emails"),
            ("POST", "/api/v4/users/5/keys"),
            ("POST", "/api/v4/users/5/gpg_keys"),
            ("POST", "/api/v4/projects/123/deploy_keys"),
            ("POST", "/api/v4/projects/g%2Fp/deploy_keys/9/enable"),
            ("POST", "/api/v4/user/runners"),
            ("POST", "/api/v4/runners"),
            ("POST", "/api/v4/runners/7/reset_authentication_token"),
            ("POST", "/api/v4/runners/reset_registration_token"),
            ("POST", "/api/v4/projects/123/runners/reset_registration_token"),
            ("POST", "/api/v4/groups/42/runners/reset_registration_token"),
            ("POST", "/api/v4/projects/123/triggers"),
            ("POST", "/api/v4/projects/123/cluster_agents/4/tokens"),
            ("POST", "/api/v4/deploy_keys"),
            ("POST", "/api/v4/projects/123/members"),
            ("POST", "/api/v4/groups/42/members"),
            ("PUT", "/api/v4/projects/g%2Fp/members/7"),
            ("POST", "/api/v4/groups/42/invitations"),
            ("PUT", "/api/v4/projects/123/invitations/a@b.example"),
            ("POST", "/api/v4/projects/123/share"),
            ("POST", "/api/v4/groups/42/share"),
            ("PUT", "/api/v4/projects/123/transfer"),
            ("POST", "/api/v4/groups/42/transfer"),
            ("POST", "/api/v4/projects/123/hooks"),
            ("PUT", "/api/v4/projects/123/hooks/9"),
            ("POST", "/api/v4/groups/42/hooks"),
            ("POST", "/api/v4/hooks"),
            ("POST", "/api/v4/projects/123/remote_mirrors"),
            ("PUT", "/api/v4/projects/g%2Fp/remote_mirrors/3"),
            ("PUT", "/api/v4/projects/123/mirror/pull"),
            ("POST", "/api/v4/projects/123/mirror/pull"),
            ("PUT", "/api/v4/groups/42/access_requests/7/approve"),
            ("POST", "/api/v4/projects/123/import_project_members/77"),
            ("PUT", "/api/v4/groups/42/members/7/approve"),
            ("PUT", "/api/v4/projects/123/members/7/approve"),
            ("POST", "/api/v4/groups/42/ldap_group_links"),
            ("POST", "/api/v4/groups/42/saml_group_links"),
            ("PUT", "/api/v4/projects/123/integrations/emails-on-push"),
            ("PUT", "/api/v4/groups/42/integrations/slack"),
            ("PUT", "/api/v4/projects/123/services/slack"),
            ("POST", "/api/v4/projects/123/pipeline_schedules"),
            ("PUT", "/api/v4/projects/123/pipeline_schedules/5"),
            ("POST", "/api/v4/projects/123/pipeline_schedules/5/take_ownership"),
            ("POST", "/api/v4/users"),
            ("PUT", "/api/v4/users/7"),
            ("POST", "/api/v4/applications"),
            ("PUT", "/api/v4/application/settings"),
        )
        for method, path in blocked:
            with self.subTest(method=method, path=path):
                st, body = self.glab(method, path)
                self.assertEqual(st, 403)
                self.assertIn("claude-docker glab-proxy policy", body)
                self.assertIn("CLAUDE_DOCKER_GLAB_POLICY", body)
        allowed = (
            ("GET", "/api/v4/personal_access_tokens"),
            ("GET", "/api/v4/personal_access_tokens/self"),
            ("GET", "/api/v4/projects/123/access_tokens"),
            ("GET", "/api/v4/user/keys"),
            ("GET", "/api/v4/user/emails"),
            ("GET", "/api/v4/projects/123/triggers"),
            ("POST", "/api/v4/projects/123/runners"),
            ("GET", "/api/v4/projects/123/members"),
            ("GET", "/api/v4/deploy_keys"),
            ("GET", "/api/v4/projects/123/hooks"),
            ("POST", "/api/v4/projects/123/hooks/9/test/push_events"),
            ("PUT", "/api/v4/projects/123/issues/1"),
            ("GET", "/api/v4/projects/123/integrations"),
            ("GET", "/api/v4/groups/42/ldap_group_links"),
            ("GET", "/api/v4/projects/123/pipeline_schedules"),
            ("POST", "/api/v4/projects/123/pipeline_schedules/5/play"),
            ("GET", "/api/v4/users"),
            ("POST", "/api/v4/projects/123/pipeline"),
            ("POST", "/api/v4/projects/1/issues"),
            ("POST", "/api/v4/projects/1/merge_requests"),
        )
        for method, path in allowed:
            with self.subTest(method=method, path=path):
                self.assertEqual(self.glab(method, path)[0], 200)

    def test_glab_user_policy_extension_is_honoured(self):
        self._start(glab_policy=(
            "@no_branch_delete {\n\tmethod DELETE\n\tpath_regexp ^/api/v4/projects/[^/]+/repository/branches/.*\n}\n"
            'respond @no_branch_delete "blocked by user policy" 403\n'))
        st, body = self.glab("DELETE", "/api/v4/projects/123/repository/branches/x")
        self.assertEqual((st, body), (403, "blocked by user policy"))

    def test_glab_audit_log_has_requests_but_no_secrets(self):
        self._start()
        self.assertEqual(self.glab("GET", "/api/v4/user", {"PRIVATE-TOKEN": "claude-docker-proxy"})[0], 200)
        log, entries = self.audit_log(lambda e: e["request"]["host"].startswith("gl.example.test")
                                      and e["request"]["uri"] == "/api/v4/user" and e["status"] == 200)
        self.assertTrue(all("headers" not in e["request"] for e in entries))
        self.assertNotIn("glpat-real", log)
        self.assertNotIn("claude-docker-proxy", log)

    # -- jira / confluence --

    def test_jira_token_replaces_what_the_client_sent_on_rest_and_attachments(self):
        self._start()
        for sent in ({"Authorization": "Basic bWVAZXhhbXBsZS5jb206Y2xhdWRlLWRvY2tlci1wcm94eQ=="},
                     {"Authorization": "Bearer other"}, {}):
            for method, path in (("GET", "/rest/api/3/issue/X-1?fields=summary"), ("POST", "/rest/api/3/issue/X-1/comment"),
                                 ("PUT", "/rest/api/3/issue/X-1"), ("GET", "/secure/attachment/10000/a.png"),
                                 ("GET", "/rest/agile/1.0/board")):
                with self.subTest(sent=sent, path=path):
                    st, echo = self.jira(method, path, sent)
                    self.assertEqual((st, echo["method"], echo["path"]), (200, method, "/jira" + path))
                    self.assertEqual(echo["headers"].get("authorization"), JIRA_BASIC)

    def test_confluence_token_is_set_byte_for_byte(self):
        self._start()
        for path in ("/rest/api/content/1", "/api/v2/pages/1", "/download/attachments/1/a.png"):
            with self.subTest(path=path):
                st, echo = self.confluence("GET", path, {"Authorization": "Bearer claude-docker-proxy"})
                self.assertEqual(st, 200)
                # No pattern is involved, so $1, ${x}, a backslash and a
                # Caddy placeholder in the token all arrive as they are.
                self.assertEqual(echo["headers"].get("authorization"), AWKWARD_TOKEN)

    def test_atlassian_other_paths_get_no_credential(self):
        self._start()
        sent = {"Authorization": "Bearer mine", "Cookie": "JSESSIONID=mine"}
        # /rest/* outside Jira's context path is not Jira's API.
        for site, path in ((self.jira, "/browse/X-1"), (self.jira, "/../rest/api/3/issue/X-1"),
                           (self.jira, "/rest/x/..%2f..%2f..%2frest/api/3/issue/X-1"),
                           (self.confluence, "/pages/viewpage.action"), (self.confluence, "/api/v1/x")):
            with self.subTest(path=path):
                st, echo = site("GET", path, sent)
                self.assertEqual(st, 200)
                self.assertNotIn("authorization", echo["headers"])
                self.assertNotIn("cookie", echo["headers"])
        # Nor does another site of the same sidecar get one.
        _, echo = self.glab("GET", "/g/p/-/tree/main")
        self.assertNotIn("authorization", echo["headers"])

    def test_atlassian_shared_site_keeps_each_token_on_its_own_paths(self):
        self._start(atlassian_shared=True)
        want = {"/rest/api/3/issue/X-1": JIRA_BASIC, "/secure/attachment/1/a": JIRA_BASIC,
                "/wiki/rest/api/content/1": AWKWARD_TOKEN, "/wiki/api/v2/pages/1": AWKWARD_TOKEN,
                "/wiki/spaces/X": None, "/gateway/api/graphql": None, "/api/v2/pages/1": None}
        for path, auth in want.items():
            with self.subTest(path=path):
                st, echo = self._site("atlassian.example.test", self.jira_port, "GET", path, {"Authorization": "Bearer x"})
                self.assertEqual(st, 200)
                self.assertEqual(echo["headers"].get("authorization"), auth)
        for path in ("/rest/api/3/group/user", "/wiki/rest/api/space/X/permission"):
            with self.subTest(path=path):
                self.assertEqual(self._site("atlassian.example.test", self.jira_port, "POST", path, {})[0], 403)

    def test_atlassian_trace_is_refused_and_never_forwarded(self):
        self._start()
        for site, path in ((self.jira, "/rest/api/3/myself"), (self.jira, "/"), (self.confluence, "/rest/api/user/current")):
            with self.subTest(path=path):
                st, body = site("TRACE", path)
                self.assertEqual(st, 405)
                self.assertIn("TRACE is refused", body)
                self.assertNotIn("amlyYS1yZWFs", str(body))

    def test_atlassian_delete_and_method_overrides_are_refused(self):
        self._start()
        for site, path in ((self.jira, "/rest/api/3/issue/X-1"), (self.jira, "/rest/api/3/issue/X-1/comment/7"),
                           (self.confluence, "/rest/api/content/1"), (self.confluence, "/api/v2/pages/1?purge=true")):
            with self.subTest(path=path):
                st, body = site("DELETE", path)
                self.assertEqual(st, 403)
                self.assertIn("DELETE is blocked", body)
        st, body = self.jira("POST", "/rest/api/3/issue/X-1?_method=DELETE")
        self.assertEqual(st, 403)
        self.assertIn("_method", body)
        st, echo = self.jira("POST", "/rest/api/3/issue/X-1/comment",
                             {"X-HTTP-Method-Override": "DELETE", "X-HTTP-Method": "DELETE", "X-Method-Override": "DELETE"})
        self.assertEqual((st, echo["method"]), (200, "POST"))
        for h in ("x-http-method-override", "x-http-method", "x-method-override"):
            self.assertNotIn(h, echo["headers"])

    def test_jira_policy_blocks_lasting_grants(self):
        self._start()
        blocked = ("/rest/pat/latest/tokens", "/rest/webhooks/1.0/webhook", "/rest/api/3/webhook", "/rest/api/2/user",
                   "/rest/api/3/group/user?groupId=1", "/rest/api/latest/role/1/actors",
                   "/rest/api/3/project/X/role/10002", "/rest/api/3/permissionscheme", "/rest/api/3/filter/1/permission",
                   "/rest/applinks/3.0/applicationlink", "/rest/auth/1/session",
                   "/rest/servicedeskapi/servicedesk/1/customer",
                   # Spellings a server may route the same way.
                   "/rest/api/3/%75ser", "/REST/API/3/USER", "/rest//api/3/user/", "/rest/api/3/./user",
                   "/rest/api;x=1/3/user", "/rest/api/3/user;x=1")
        for method in ("POST", "PUT", "PATCH"):
            for path in blocked:
                with self.subTest(method=method, path=path):
                    st, body = self.jira(method, path)
                    self.assertEqual(st, 403, body)
                    self.assertIn("claude-docker", body)
        allowed = (("GET", "/rest/api/3/user?accountId=1"), ("GET", "/rest/api/3/webhook"),
                   ("POST", "/rest/api/3/issue"), ("POST", "/rest/api/3/search/jql"), ("PUT", "/rest/api/3/issue/X-1"),
                   ("POST", "/rest/api/3/issue/X-1/transitions"), ("POST", "/rest/api/3/issue/X-1/attachments"),
                   ("PUT", "/rest/api/3/project/X"), ("POST", "/rest/api/3/userstory"),
                   ("GET", "/rest/api/3/issue/X-1;x=1"))
        for method, path in allowed:
            with self.subTest(method=method, path=path):
                st, echo = self.jira(method, path)
                self.assertEqual((st, echo["method"]), (200, method))
                self.assertEqual(echo["headers"].get("authorization"), JIRA_BASIC)

    def test_confluence_policy_blocks_lasting_grants(self):
        self._start()
        blocked = ("/rest/pat/latest/tokens", "/rest/api/user/watch/content/1", "/rest/api/group/x/member",
                   "/rest/api/admin/user", "/rest/api/webhooks", "/rest/api/space/X/permission",
                   "/rest/api/content/1/restriction/byOperation/read/user", "/api/v2/admin-key",
                   "/api/v2/spaces/1/role-assignments", "/rest/api/%73pace/X/permissions")
        for method in ("POST", "PUT", "PATCH"):
            for path in blocked:
                with self.subTest(method=method, path=path):
                    st, body = self.confluence(method, path)
                    self.assertEqual(st, 403, body)
                    self.assertIn("claude-docker confluence-proxy policy", body)
        for method, path in (("GET", "/rest/api/space/X/permission"), ("POST", "/rest/api/content"),
                             ("PUT", "/rest/api/content/1"), ("POST", "/api/v2/pages"), ("PUT", "/api/v2/pages/1"),
                             ("POST", "/rest/api/content/1/child/attachment"), ("POST", "/api/v2/spaces")):
            with self.subTest(method=method, path=path):
                st, echo = self.confluence(method, path)
                self.assertEqual((st, echo["method"]), (200, method))
                self.assertEqual(echo["headers"].get("authorization"), AWKWARD_TOKEN)

    def test_atlassian_session_cookie_never_reaches_the_client(self):
        self._start()
        for site, path in ((self.jira, "/rest/api/3/myself"), (self.confluence, "/rest/api/user/current"),
                           (self.jira, "/login.jsp")):
            with self.subTest(path=path):
                self.assertEqual(site("GET", path)[0], 200)
                self.assertNotIn("set-cookie", self.last_headers)
        # The mock does send one: another site passes it on.
        self.glab("GET", "/api/v4/user")
        self.assertIn("set-cookie", self.last_headers)

    def test_atlassian_audit_log_has_requests_but_no_secrets(self):
        self._start()
        self.assertEqual(self.jira("GET", "/rest/api/3/myself", {"Authorization": "Bearer client-sent"})[0], 200)
        self.assertEqual(self.confluence("POST", "/rest/api/content", {"Cookie": "JSESSIONID=client-sent"})[0], 200)
        self.assertEqual(self.jira("DELETE", "/rest/api/3/issue/X-1")[0], 403)
        log, entries = self.audit_log(lambda e: e["request"]["uri"] == "/jira/rest/api/3/issue/X-1" and e["status"] == 403)
        self.assertTrue(any(e["request"]["uri"] == "/jira/rest/api/3/myself" and e["status"] == 200 for e in entries))
        self.assertTrue(any(e["request"]["uri"] == "/rest/api/content" and e["request"]["method"] == "POST" for e in entries))
        self.assertTrue(all("headers" not in e["request"] for e in entries if e["request"]["host"].startswith("atlassian.")))
        for secret in ("amlyYS1yZWFs", AWKWARD_TOKEN, "client-sent"):
            self.assertNotIn(secret, log)

    # -- api --

    def test_api_keeps_prefix_sets_host_and_replaces_the_key(self):
        self._start(api_ca=True)
        st, echo = self.api("/v1/messages?beta=true",
                            {"x-api-key": "claude-docker-proxy", "Authorization": "Bearer oauth-from-volume"})
        self.assertEqual(st, 200)
        self.assertEqual(echo["path"], "/gw/v1/messages?beta=true")
        self.assertEqual(echo["headers"]["host"], self.api_up.split("://")[1])
        self.assertEqual(echo["headers"]["x-api-key"], "sk-real")
        self.assertNotIn("authorization", echo["headers"])

    def test_api_bearer_variant(self):
        self._start(api_ca=True, api_env={"ANTHROPIC_AUTH_TOKEN": "tok-real", "ANTHROPIC_BASE_URL": self.api_up})
        _, echo = self.api("/v1/messages", {"Authorization": "Bearer claude-docker-proxy", "x-api-key": "stray"})
        self.assertEqual(echo["path"], "/v1/messages")
        self.assertEqual(echo["headers"]["authorization"], "Bearer tok-real")
        self.assertNotIn("x-api-key", echo["headers"])

    def test_api_private_ca_upstream_needs_the_ca(self):
        self._start(api_ca=False)
        self.assertEqual(self.api("/v1/messages")[0], 502)

    def test_api_streams_events_incrementally(self):
        self._start(api_ca=True)
        conn = http.client.HTTPConnection("127.0.0.1", self.api_port, timeout=10)
        t0 = time.time()
        conn.request("POST", "/stream", body="{}", headers={"Host": f"claude-docker-api-proxy:{self.api_port}"})
        r = conn.getresponse()
        self.addCleanup(conn.close)
        first = r.read1(4096)
        self.assertIn(b"data: 0", first)
        self.assertLess(time.time() - t0, 0.5, "first event was buffered until the stream ended")

    def test_api_audit_log_has_no_secrets(self):
        self._start(api_ca=True)
        self.assertEqual(self.api("/v1/messages", {"x-api-key": "claude-docker-proxy", "X-Custom": "custom-secret"})[0], 200)
        log, _ = self.audit_log(lambda e: e["request"]["method"] == "POST" and e["status"] == 200)
        for secret in ("sk-real", "custom-secret"):
            self.assertNotIn(secret, log)


if __name__ == "__main__":
    unittest.main()
