# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
"""--jira / --confluence: the Atlassian token stays in the auth-proxy sidecar.

JIRA_URL / CONFLUENCE_URL name the site, <NAME>_API_TOKEN holds the token and
<NAME>_EMAIL the account. run.sh hands the computed header value to the
sidecar by bare name and gives the agent container a placeholder. A stub `docker` records both
`run` invocations: their argv, the environment docker would read bare `-e
NAME` values from, and the config directory the sidecar gets.

The refusals run before container-runtime detection (one, the --glab host,
right after token discovery), so nothing may have been started when they
fire, and no message may repeat the token.

What Caddy does with the staged site is in tests/test_auth_proxy_caddyfile.py.

Stdlib only, so CI's unit-test step keeps running with no install step.
"""

import base64
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

RUN_SH = Path(__file__).resolve().parent.parent / "run.sh"
TOKEN = "jira-token-REAL-0123456789"
EMAIL = "me@example.com"
BASIC = base64.b64encode(f"{EMAIL}:{TOKEN}".encode()).decode()

# Readiness polls answer as a healthy sidecar would. Each `run` leaves its
# argv and its whole environment; the sidecar's also leaves /etc/caddy.
DOCKER = """#!/bin/sh
case "$1" in
  logs) echo '{"msg":"serving initial configuration"}'; exit 0 ;;
  cp) echo CA > "$3"; exit 0 ;;
  ps) [ "$2" = "-q" ] && echo cid; exit 0 ;;
  inspect) echo 10.0.0.2; exit 0 ;;
  run) ;;
  *) exit 0 ;;
esac
[ "$2" = "-d" ] && who=sidecar || who=agent
printf '%s\\n' "$@" > "$STUB_LOG/$who-argv"
env > "$STUB_LOG/$who-env"
if [ "$who" = sidecar ]; then
  for a; do case "$a" in *:/etc/caddy:ro) cp -R "${a%%:*}" "$STUB_LOG/caddy" ;; esac; done
fi
exit 0
"""


def container_env(argv, process_env):
    """The environment a container gets from `-e` arguments, as docker fills it in."""
    out = {}
    for flag, arg in zip(argv, argv[1:]):
        if flag != "-e":
            continue
        name, eq, value = arg.partition("=")
        if eq:
            out[name] = value
        elif name in process_env:
            out[name] = process_env[name]
    return out


class AtlassianCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = Path(self.tmp.name)
        self.bin, self.log, self.home, self.ws = (t / d for d in ("bin", "log", "home", "ws"))
        for d in (self.bin, self.log, self.home, self.ws):
            d.mkdir()
        (self.bin / "docker").write_text(DOCKER)
        (self.bin / "docker").chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def launch(self, *flags, **env):
        full = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.home), "STUB_LOG": str(self.log),
                "CLAUDE_DOCKER_RUNTIME": "docker", **env}
        return subprocess.run(["bash", str(RUN_SH), *flags, str(self.ws)],
                              env=full, capture_output=True, text=True, timeout=60)

    def recorded(self, who):
        argv = self.log / f"{who}-argv"
        if not argv.exists():
            return [], {}
        env = dict(line.split("=", 1) for line in (self.log / f"{who}-env").read_text().splitlines() if "=" in line)
        return argv.read_text().splitlines(), env


CLOUD = {"JIRA_URL": "https://Acme.atlassian.net/", "JIRA_EMAIL": EMAIL, "JIRA_API_TOKEN": TOKEN}
WIKI = {"CONFLUENCE_URL": "https://acme.atlassian.net/wiki", "CONFLUENCE_EMAIL": EMAIL,
        "CONFLUENCE_API_TOKEN": "wiki-token-REAL"}


class Proxied(AtlassianCase):
    def start(self, *flags, **env):
        r = self.launch(*flags, **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.stderr = r.stderr
        return self.recorded("agent"), self.recorded("sidecar")

    def staged(self):
        return sorted(str(f.relative_to(self.log / "caddy")) for f in (self.log / "caddy").rglob("*") if f.is_file())

    def test_agent_gets_a_placeholder_and_the_sidecar_the_header(self):
        (argv, env), (side, side_env) = self.start("--jira", **CLOUD)
        agent = container_env(argv, env)
        self.assertEqual(agent["JIRA_API_TOKEN"], "claude-docker-proxy")
        # The URL and the account are not secrets: forwarded as they are.
        self.assertEqual(agent["JIRA_URL"], "https://Acme.atlassian.net/")
        self.assertEqual(agent["JIRA_EMAIL"], EMAIL)
        self.assertIn("acme.atlassian.net:10.0.0.2", argv)
        self.assertIn("jira", agent["CLAUDE_DOCKER_FLAGS"].split(","))
        self.assertTrue(any(a.endswith(":/usr/local/share/ca-certificates/claude-docker-auth-proxy.crt:ro") for a in argv))
        sidecar = container_env(side, side_env)
        self.assertEqual(sidecar["JIRA_PROXY_AUTH"], f"Basic {BASIC}")
        self.assertEqual(sidecar["JIRA_PROXY_SITE"], "acme.atlassian.net")
        self.assertEqual(sidecar["JIRA_PROXY_UPSTREAM"], "https://acme.atlassian.net")
        self.assertEqual(sidecar["JIRA_PROXY_PREFIX"], "")
        self.assertIn("active for jira", self.stderr)
        self.assertEqual(self.staged(), ["Caddyfile", "atlassian-common.caddy", "jira-shared.caddy", "sites/jira.caddy"])
        self.assertEqual((self.log / "caddy" / "jira-shared.caddy").read_text(), "")

    def test_the_token_is_in_no_argv_no_agent_env_and_no_staged_file(self):
        (argv, env), (side, side_env) = self.start("--jira", **CLOUD)
        for leak in (TOKEN, BASIC):
            for a in argv + side:
                self.assertNotIn(leak, a)
            for name, value in container_env(argv, env).items():
                self.assertNotIn(leak, value, name)
            for f in (self.log / "caddy").rglob("*"):
                if f.is_file():
                    self.assertNotIn(leak, f.read_text(), f.name)
            self.assertNotIn(leak, self.stderr)
        # Only the sidecar holds the value, and it got it by name.
        self.assertIn("JIRA_PROXY_AUTH", side)
        self.assertNotIn("JIRA_PROXY_AUTH", " ".join(argv))

    def test_data_center_bearer_port_and_context_path(self):
        (argv, env), (side, side_env) = self.start(
            "--jira", JIRA_URL="https://Jira.Example.com:8443/jira/", JIRA_API_TOKEN="pat$1-${x}")
        agent, sidecar = container_env(argv, env), container_env(side, side_env)
        self.assertEqual(agent["JIRA_API_TOKEN"], "claude-docker-proxy")
        self.assertNotIn("JIRA_EMAIL", agent)
        self.assertIn("jira.example.com:10.0.0.2", argv)
        self.assertEqual(sidecar["JIRA_PROXY_AUTH"], "Bearer pat$1-${x}")
        self.assertEqual(sidecar["JIRA_PROXY_SITE"], "jira.example.com:8443")
        self.assertEqual(sidecar["JIRA_PROXY_UPSTREAM"], "https://jira.example.com:8443")
        self.assertEqual(sidecar["JIRA_PROXY_PREFIX"], "/jira")
        for a in argv + side:
            self.assertNotIn("pat$1", a)

    def test_port_443_is_the_default(self):
        _, (side, side_env) = self.start("--jira", JIRA_URL="https://jira.example.com:443", JIRA_API_TOKEN="k")
        self.assertEqual(container_env(side, side_env)["JIRA_PROXY_SITE"], "jira.example.com")

    def test_cloud_serves_both_products_from_one_site(self):
        (argv, env), (side, side_env) = self.start("--jira", "--confluence", **CLOUD, **WIKI)
        agent, sidecar = container_env(argv, env), container_env(side, side_env)
        self.assertEqual(agent["CONFLUENCE_API_TOKEN"], "claude-docker-proxy")
        self.assertEqual(agent["CONFLUENCE_URL"], WIKI["CONFLUENCE_URL"])
        self.assertEqual(argv.count("acme.atlassian.net:10.0.0.2"), 1)
        self.assertEqual(sidecar["CONFLUENCE_PROXY_PREFIX"], "/wiki")
        self.assertEqual(sidecar["CONFLUENCE_PROXY_AUTH"],
                         "Basic " + base64.b64encode(f"{EMAIL}:wiki-token-REAL".encode()).decode())
        self.assertIn("active for jira, confluence", self.stderr)
        self.assertEqual(self.staged(), ["Caddyfile", "atlassian-common.caddy", "confluence-routes.caddy",
                                         "jira-shared.caddy", "sites/jira.caddy"])
        self.assertEqual((self.log / "caddy" / "jira-shared.caddy").read_text(),
                         "import /etc/caddy/confluence-routes.caddy\n")
        self.assertEqual(set(agent["CLAUDE_DOCKER_FLAGS"].split(",")), {"jira", "confluence"})

    def test_confluence_alone_gets_its_own_site(self):
        self.start("--confluence", **WIKI)
        self.assertEqual(self.staged(), ["Caddyfile", "atlassian-common.caddy", "confluence-routes.caddy",
                                         "sites/confluence.caddy"])

    def test_two_hosts_get_a_site_each(self):
        (argv, _), (side, side_env) = self.start(
            "--jira", "--confluence", JIRA_URL="https://jira.example.com", JIRA_API_TOKEN="j",
            CONFLUENCE_URL="https://wiki.example.com", CONFLUENCE_API_TOKEN="c")
        self.assertIn("sites/confluence.caddy", self.staged())
        self.assertIn("sites/jira.caddy", self.staged())
        self.assertEqual((self.log / "caddy" / "jira-shared.caddy").read_text(), "")
        self.assertIn("jira.example.com:10.0.0.2", argv)
        self.assertIn("wiki.example.com:10.0.0.2", argv)
        self.assertEqual(container_env(side, side_env)["CONFLUENCE_PROXY_AUTH"], "Bearer c")

    def test_one_sidecar_with_api(self):
        (argv, env), (side, side_env) = self.start(
            "--api", "--jira", ANTHROPIC_AUTH_TOKEN="gw-token", ANTHROPIC_BASE_URL="https://llm.example.com", **CLOUD)
        self.assertIn("active for api, jira", self.stderr)
        sidecar = container_env(side, side_env)
        self.assertIn("API_PROXY_BEARER", sidecar)
        self.assertIn("JIRA_PROXY_AUTH", sidecar)

    def test_port_8080_is_fine_without_api(self):
        self.start("--jira", JIRA_URL="https://jira.example.com:8080", JIRA_API_TOKEN="k")


class NeedsTheFlag(AtlassianCase):
    def test_variables_are_ignored_without_the_flag(self):
        for env in ({**CLOUD, **WIKI}, {"JIRA_URL": "http://10.0.0.5", "JIRA_API_TOKEN": TOKEN}):
            with self.subTest(env=env):
                r = self.launch(**env)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertNotIn("jira", r.stderr.lower())
                argv, penv = self.recorded("agent")
                agent = container_env(argv, penv)
                self.assertFalse([n for n in agent if n.startswith(("JIRA_", "CONFLUENCE_"))])
                self.assertFalse(any("10.0.0.2" in a or TOKEN in a for a in argv))
                self.assertEqual(self.recorded("sidecar")[0], [])

    def test_one_flag_forwards_nothing_of_the_other_product(self):
        r = self.launch("--jira", **CLOUD, **WIKI)
        self.assertEqual(r.returncode, 0, r.stderr)
        argv, penv = self.recorded("agent")
        self.assertFalse([n for n in container_env(argv, penv) if n.startswith("CONFLUENCE_")])
        side, side_env = self.recorded("sidecar")
        self.assertFalse([n for n in container_env(side, side_env) if n.startswith("CONFLUENCE_")])


class Refused(AtlassianCase):
    """Every refusal: exit 1, a message naming the variable, nothing started, no token echoed."""

    def assert_refused(self, words, *flags, product="jira", **env):
        r = self.launch(f"--{product}", *flags, **{"JIRA_API_TOKEN": TOKEN, "CONFLUENCE_API_TOKEN": TOKEN, **env})
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn(f"claude-docker: --{product}: ", r.stderr)
        self.assertIn(words, r.stderr)
        self.assertNotIn(TOKEN, r.stderr + r.stdout)
        self.assertEqual(list(self.log.iterdir()), [], "a container was started")
        return r.stderr

    def test_url(self):
        for url, words in (
            ("", "JIRA_URL is not set"),
            ("http://jira.example.com", "http:// URL"),
            ("HTTP://jira.example.com:8080", "http:// URL"),
            ("jira.example.com", "not an https:// URL"),
            ("ftp://jira.example.com", "not an https:// URL"),
            (f"https://me:{TOKEN}@jira.example.com", "carries a user, query or fragment"),
            ("https://jira.example.com/?x=1", "carries a user, query or fragment"),
            ("https://jira.example.com/#x", "carries a user, query or fragment"),
            ("https://jira.example.com/a.b", "has a path with characters"),
            ("https://jira.example.com/a//b", "has a path with characters"),
            ("https://jira.example.com/a b", "has a path with characters"),
            ("https://jira.example.com/(x|y)", "has a path with characters"),
            ("https://10.0.0.5", "IP address"),
            ("https://10.0.0.5:8443/jira", "IP address"),
            ("https://10.5", "IP address"),
            ("https://167772165", "IP address"),
            ("https://0x7f000001", "IP address"),
            ("https://[::1]", "IP address"),
            ("https://[2001:db8::1]:8443", "IP address"),
            ("https://jira_x.example.com", "not a hostname"),
            ("https://-jira.example.com", "not a hostname"),
            ("https://jira.example.com.", "not a hostname"),
            ("https://*.example.com", "not a hostname"),
            ("https://", "not a hostname"),
            ("https://jira.example.com:0", "invalid port"),
            ("https://jira.example.com:65536", "invalid port"),
            ("https://jira.example.com:https", "invalid port"),
            ("https://jira.example.com:", "invalid port"),
            ("https://jira.example.com:80", "port 80"),
            ("https://jira.example.com:080/jira", "port 80"),
            ("https://localhost", "localhost"),
            ("https://api.anthropic.com", "model provider"),
            ("https://Claude.ai", "model provider"),
        ):
            with self.subTest(url=url):
                self.assert_refused(words, JIRA_URL=url)

    def test_the_token_pasted_into_the_url_is_not_echoed(self):
        for url in (TOKEN, f"https://{TOKEN}_x", f"https://jira.example.com/{TOKEN}!", f"https://jira.example.com:{TOKEN}"):
            with self.subTest(url=url):
                r = self.launch("--jira", JIRA_URL=url, JIRA_API_TOKEN="k")
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertNotIn(TOKEN, r.stderr + r.stdout)

    def test_token_and_email(self):
        url = {"JIRA_URL": "https://jira.example.com"}
        self.assert_refused("JIRA_API_TOKEN is not set", JIRA_API_TOKEN="", **url)
        self.assert_refused("JIRA_EMAIL contains ':'", JIRA_EMAIL="a:b", **url)
        self.assert_refused("CONFLUENCE_URL is not set", product="confluence")
        self.assert_refused("CONFLUENCE_API_TOKEN is not set", product="confluence",
                            CONFLUENCE_URL="https://wiki.example.com", CONFLUENCE_API_TOKEN="")
        # --jira's own variables don't stand in for Confluence's.
        self.assert_refused("CONFLUENCE_URL is not set", "--jira", product="confluence", **url)

    def test_host_already_proxied(self):
        for host in ("github.com", "api.github.com", "Uploads.GitHub.com:8443"):
            with self.subTest(host=host):
                self.assert_refused("--gh already proxies", "--gh", GH_TOKEN="gho", JIRA_URL=f"https://{host}")
        api = {"ANTHROPIC_AUTH_TOKEN": "gw", "ANTHROPIC_BASE_URL": "https://llm.example.com"}
        self.assert_refused("--api already proxies", "--api", **api, JIRA_URL="https://claude-docker-api-proxy")
        self.assert_refused("port 8080", "--api", **api, JIRA_URL="https://jira.example.com:8080")
        # Known only after token discovery, and still before any container.
        self.assert_refused("--glab already proxies", "--glab", GITLAB_TOKEN="glpat",
                            GITLAB_HOST="GitLab.example.com:8443", JIRA_URL="https://gitlab.example.com/jira")

    def test_both_products_on_one_site_need_different_paths(self):
        for jira, wiki in (("https://acme.atlassian.net", "https://ACME.atlassian.net/"),
                           ("https://x.example.com:8443/app", "https://x.example.com:8443/app/")):
            with self.subTest(jira=jira):
                self.assert_refused("are the same site and path", "--jira", product="confluence",
                                    JIRA_URL=jira, CONFLUENCE_URL=wiki)


if __name__ == "__main__":
    unittest.main()
