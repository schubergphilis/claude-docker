# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
"""--secrets: a key for a host the user names stays in the auth-proxy sidecar.

Each CLAUDE_DOCKER_SECRET_<NAME>='<host>[:port] <scheme> <spec>' binds one key
to one host. run.sh hands the computed header value to the sidecar by bare
name and gives the agent container a placeholder. A stub `docker` records both
`run` invocations: their argv, the environment docker would read bare `-e
NAME` values from, and the config directory the sidecar gets.

The refusals run before container-runtime detection (one, the --glab host,
right after token discovery), so nothing may have been started when they
fire, and no message may repeat a value from the environment.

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


class SecretSitesCase(unittest.TestCase):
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


class SecretsProxied(SecretSitesCase):
    JIRA = {"JIRA_EMAIL": EMAIL, "JIRA_API_TOKEN": TOKEN,
            "CLAUDE_DOCKER_SECRET_JIRA": "api.example.com basic JIRA_EMAIL:JIRA_API_TOKEN"}

    def start(self, *flags, **env):
        r = self.launch("--secrets", *flags, **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.stderr = r.stderr
        return self.recorded("agent"), self.recorded("sidecar")

    def test_agent_gets_a_placeholder_and_the_sidecar_the_header(self):
        (argv, env), (side, side_env) = self.start(**self.JIRA)
        agent = container_env(argv, env)
        self.assertEqual(agent["JIRA_API_TOKEN"], "claude-docker-secret:JIRA")
        # The user half of basic auth is not a secret: forwarded as it is.
        self.assertEqual(agent["JIRA_EMAIL"], EMAIL)
        self.assertIn("api.example.com:10.0.0.2", argv)
        self.assertIn("secrets", agent["CLAUDE_DOCKER_FLAGS"].split(","))
        self.assertTrue(any(a.endswith(":/usr/local/share/ca-certificates/claude-docker-auth-proxy.crt:ro") for a in argv))
        sidecar = container_env(side, side_env)
        self.assertEqual(sidecar["SECRET_PROXY_JIRA_VALUE"], f"Basic {BASIC}")
        self.assertEqual(sidecar["SECRET_PROXY_JIRA_SITE"], "api.example.com")
        self.assertEqual(sidecar["SECRET_PROXY_JIRA_UPSTREAM"], "https://api.example.com")
        self.assertEqual(sidecar["SECRET_PROXY_JIRA_HEADER"], "Authorization")
        self.assertIn("active for secrets", self.stderr)

    def test_a_key_named_like_a_variable_of_the_build_is_read_from_the_environment(self):
        # secret_var is a local of the sidecar-building loop in run.sh.
        (argv, env), (side, side_env) = self.start(
            CLAUDE_DOCKER_SECRET_X="api.example.com bearer secret_var", secret_var=TOKEN)
        self.assertEqual(container_env(side, side_env)["SECRET_PROXY_X_VALUE"], f"Bearer {TOKEN}")

    def test_the_key_is_in_no_argv_no_agent_env_and_no_staged_file(self):
        (argv, env), (side, side_env) = self.start(**self.JIRA)
        for leak in (TOKEN, BASIC):
            for a in argv + side:
                self.assertNotIn(leak, a)
            for name, value in container_env(argv, env).items():
                self.assertNotIn(leak, value, name)
            for f in (self.log / "caddy").rglob("*"):
                if f.is_file():
                    self.assertNotIn(leak, f.read_text(), f.name)
            self.assertNotIn(leak, self.stderr)
        # The configuration itself stays on the host too.
        for cfg in (container_env(argv, env), container_env(side, side_env)):
            self.assertFalse([n for n in cfg if n.startswith("CLAUDE_DOCKER_SECRET_")])
        # Only the sidecar holds the value, and it got it by name.
        self.assertIn("SECRET_PROXY_JIRA_VALUE", side)
        self.assertNotIn("SECRET_PROXY_JIRA_VALUE", " ".join(argv))

    def test_bearer_and_custom_header_on_their_own_hosts(self):
        (argv, env), (side, side_env) = self.start(
            ONE_KEY="one-real", TWO_KEY="two$1-${x}",
            CLAUDE_DOCKER_SECRET_ONE="One.Example.com bearer ONE_KEY",
            CLAUDE_DOCKER_SECRET_TWO="two.example.com:8443 header=X-Api-Key TWO_KEY")
        agent, sidecar = container_env(argv, env), container_env(side, side_env)
        self.assertEqual(agent["ONE_KEY"], "claude-docker-secret:ONE")
        self.assertEqual(agent["TWO_KEY"], "claude-docker-secret:TWO")
        self.assertIn("one.example.com:10.0.0.2", argv)
        self.assertIn("two.example.com:10.0.0.2", argv)
        self.assertEqual(sidecar["SECRET_PROXY_ONE_VALUE"], "Bearer one-real")
        self.assertEqual(sidecar["SECRET_PROXY_ONE_SITE"], "one.example.com")
        self.assertEqual(sidecar["SECRET_PROXY_TWO_VALUE"], "two$1-${x}")
        self.assertEqual(sidecar["SECRET_PROXY_TWO_HEADER"], "X-Api-Key")
        self.assertEqual(sidecar["SECRET_PROXY_TWO_SITE"], "two.example.com:8443")
        self.assertEqual(sidecar["SECRET_PROXY_TWO_UPSTREAM"], "https://two.example.com:8443")
        self.assertEqual(sorted(p.name for p in (self.log / "caddy" / "sites").iterdir()),
                         ["secret-ONE.caddy", "secret-TWO.caddy"])
        for a in argv + side:
            self.assertNotIn("one-real", a)
            self.assertNotIn("two$1", a)

    def test_port_443_is_the_default(self):
        _, (side, side_env) = self.start(K="k", CLAUDE_DOCKER_SECRET_A="a.example.com:443 bearer K")
        self.assertEqual(container_env(side, side_env)["SECRET_PROXY_A_SITE"], "a.example.com")

    def test_one_sidecar_with_api(self):
        (argv, env), (side, side_env) = self.start(
            "--api", ANTHROPIC_AUTH_TOKEN="gw-token", ANTHROPIC_BASE_URL="https://llm.example.com", **self.JIRA)
        self.assertIn("active for api, secrets", self.stderr)
        sidecar = container_env(side, side_env)
        self.assertIn("API_PROXY_BEARER", sidecar)
        self.assertIn("SECRET_PROXY_JIRA_VALUE", sidecar)
        self.assertEqual(container_env(argv, env)["JIRA_API_TOKEN"], "claude-docker-secret:JIRA")

    def test_flag_without_a_variable_warns_and_starts(self):
        (argv, _), (side, _) = self.start()
        self.assertIn("no CLAUDE_DOCKER_SECRET_<NAME> variable is set", self.stderr)
        self.assertTrue(argv)
        self.assertEqual(side, [])


class SecretsNeedTheFlag(SecretSitesCase):
    def test_variables_are_ignored_without_the_flag(self):
        for spec in ("api.example.com bearer ACME_KEY", "not valid", "http://10.0.0.5 nope sk-live"):
            with self.subTest(spec=spec):
                r = self.launch(ACME_KEY=TOKEN, CLAUDE_DOCKER_SECRET_ACME=spec)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertNotIn("secret", r.stderr.lower())
                argv, env = self.recorded("agent")
                agent = container_env(argv, env)
                self.assertNotIn("ACME_KEY", agent)
                self.assertFalse([n for n in agent if n.startswith("CLAUDE_DOCKER_SECRET_")])
                self.assertNotIn("api.example.com:10.0.0.2", argv)
                self.assertFalse(any(TOKEN in a for a in argv))
                self.assertEqual(self.recorded("sidecar")[0], [])


class SecretsRefused(SecretSitesCase):
    """Every refusal: exit 1, a message naming the variable, nothing started, no value echoed."""

    VALUES = {"K": TOKEN, "USER_OK": EMAIL, "USER_COLON": "a:b", "EMPTY": ""}

    def assert_refused(self, words, *flags, name="X", **env):
        r = self.launch("--secrets", *flags, **{**self.VALUES, **env})
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn(f"claude-docker: --secrets: CLAUDE_DOCKER_SECRET_{name} ", r.stderr)
        self.assertIn(words, r.stderr)
        self.assertNotIn(TOKEN, r.stderr + r.stdout)
        self.assertEqual(list(self.log.iterdir()), [], "a container was started")
        return r.stderr

    def test_syntax(self):
        for spec, words in (
            ("", "does not have three fields"),
            ("api.example.com bearer", "does not have three fields"),
            ("api.example.com bearer K extra", "does not have three fields"),
            ("api.example.com\nbearer K\nx", "does not have three fields"),
            ("api.example.com bearer 9K", "key variable that is not a variable name"),
            ("api.example.com bearer K:K", "key variable that is not a variable name"),
            ("api.example.com basic K", "basic without USERVAR:VAR"),
            ("api.example.com basic :K", "user variable that is not a variable name"),
            ("api.example.com basic USER_OK:", "key variable that is not a variable name"),
            ("api.example.com header= K", "header name"),
            ("api.example.com header=X_Key K", "header name"),
            ("api.example.com header=-X K", "header name"),
        ):
            with self.subTest(spec=spec):
                self.assert_refused(words, CLAUDE_DOCKER_SECRET_X=spec)

    def test_unknown_scheme(self):
        for scheme in ("token", "Bearer", "header", "digest"):
            with self.subTest(scheme=scheme):
                self.assert_refused("unknown scheme", CLAUDE_DOCKER_SECRET_X=f"api.example.com {scheme} K")

    def test_bad_name(self):
        r = self.launch("--secrets", K=TOKEN, CLAUDE_DOCKER_SECRET_acme="api.example.com bearer K")
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("CLAUDE_DOCKER_SECRET_acme is not a valid name", r.stderr)
        self.assertEqual(list(self.log.iterdir()), [])
        r = self.launch("--secrets", K=TOKEN, CLAUDE_DOCKER_SECRET_="api.example.com bearer K")
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("is not a valid name", r.stderr)
        # No shell identifier, so bash holds no such variable: still refused,
        # next to a valid secret too.
        for extra in ({}, {"CLAUDE_DOCKER_SECRET_OK": "ok.example.com bearer K"}):
            with self.subTest(extra=extra):
                r = self.launch("--secrets", K=TOKEN, **extra, **{"CLAUDE_DOCKER_SECRET_MY-KEY": "api.example.com bearer K"})
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertIn("CLAUDE_DOCKER_SECRET_MY-KEY is not a valid name", r.stderr)
                self.assertEqual(list(self.log.iterdir()), [])

    def test_a_token_variable_is_refused_as_the_basic_user(self):
        for var in ("GH_TOKEN", "GITHUB_TOKEN", "GITLAB_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"):
            with self.subTest(var=var):
                r = self.launch("--secrets", K="k", **{var: TOKEN}, CLAUDE_DOCKER_SECRET_X=f"api.example.com basic {var}:K")
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertIn(f"names {var} as the user variable", r.stderr)
                self.assertNotIn(TOKEN, r.stderr + r.stdout)
                self.assertEqual(list(self.log.iterdir()), [])

    def test_unset_or_empty_variable(self):
        for spec, words in (
            ("api.example.com bearer UNSET_KEY", "key variable that is unset or empty"),
            ("api.example.com bearer EMPTY", "key variable that is unset or empty"),
            ("api.example.com header=X-Api-Key EMPTY", "key variable that is unset or empty"),
            ("api.example.com basic UNSET_USER:K", "user variable that is unset or empty"),
            ("api.example.com basic EMPTY:K", "user variable that is unset or empty"),
            ("api.example.com basic USER_OK:EMPTY", "key variable that is unset or empty"),
            ("api.example.com basic USER_COLON:K", "contains ':'"),
        ):
            with self.subTest(spec=spec):
                self.assert_refused(words, CLAUDE_DOCKER_SECRET_X=spec)

    def test_a_name_only_run_sh_uses_internally_is_not_a_set_variable(self):
        # host and keyvar are locals of parse_secret_sites, not environment
        # variables: a name that matches one of them is unset for --secrets.
        for spec, words in (
            ("api.example.com bearer host", "key variable that is unset or empty"),
            ("api.example.com basic host:K", "user variable that is unset or empty"),
            ("api.example.com bearer keyvar", "key variable that is unset or empty"),
        ):
            with self.subTest(spec=spec):
                self.assert_refused(words, CLAUDE_DOCKER_SECRET_X=spec)

    def test_the_key_written_where_its_variable_name_belongs_is_not_echoed(self):
        # (A key that happens to be a valid hostname in the host field can't be
        # told from a host; any other misplacement is caught unechoed.)
        for spec in (f"api.example.com bearer {TOKEN}", f"{TOKEN}_x bearer K", f"api.example.com {TOKEN} K",
                     f"api.example.com basic {TOKEN}:K", f"api.example.com header={TOKEN}! K", TOKEN):
            with self.subTest(spec=spec):
                r = self.launch("--secrets", K="k", CLAUDE_DOCKER_SECRET_X=spec)
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertNotIn(TOKEN, r.stderr + r.stdout)

    def test_host(self):
        for host, words in (
            ("http://api.example.com", "http:// URL"),
            ("HTTP://api.example.com:8080", "http:// URL"),
            ("https://api.example.com", "names a URL"),
            ("api.example.com/ex/jira", "names a URL"),
            ("10.0.0.5", "IP address"),
            ("10.0.0.5:8443", "IP address"),
            ("10.5", "IP address"),
            ("167772165", "IP address"),
            ("0x7f000001", "IP address"),
            ("[::1]", "IP address"),
            ("[2001:db8::1]:8443", "IP address"),
            ("2001:db8::1", "IP address"),
            ("api_x.example.com", "not a hostname"),
            ("-api.example.com", "not a hostname"),
            ("api.example.com.", "not a hostname"),
            ("*.example.com", "not a hostname"),
            ("user@api.example.com", "not a hostname"),
            ("api.example.com:0", "invalid port"),
            ("api.example.com:65536", "invalid port"),
            ("api.example.com:https", "invalid port"),
            ("api.example.com:", "invalid port"),
            ("api.example.com:80", "port 80"),
            ("api.example.com:080", "port 80"),
            ("localhost", "localhost"),
            ("api.anthropic.com", "model provider"),
            ("Claude.ai", "model provider"),
        ):
            with self.subTest(host=host):
                self.assert_refused(words, CLAUDE_DOCKER_SECRET_X=f"{host} bearer K")

    def test_host_already_proxied(self):
        two = {"CLAUDE_DOCKER_SECRET_A": "api.example.com bearer K"}
        self.assert_refused("CLAUDE_DOCKER_SECRET_A already has", name="B",
                            CLAUDE_DOCKER_SECRET_B="API.example.com:8443 header=X-Api-Key K", **two)
        for host in ("github.com", "api.github.com", "Uploads.GitHub.com:8443"):
            with self.subTest(host=host):
                self.assert_refused("--gh already proxies", "--gh", GH_TOKEN="gho",
                                    CLAUDE_DOCKER_SECRET_X=f"{host} bearer K")
        api = {"ANTHROPIC_AUTH_TOKEN": "gw", "ANTHROPIC_BASE_URL": "https://llm.example.com"}
        self.assert_refused("--api already proxies", "--api", **api,
                            CLAUDE_DOCKER_SECRET_X="claude-docker-api-proxy bearer K")
        self.assert_refused("port 8080", "--api", **api, CLAUDE_DOCKER_SECRET_X="api.example.com:8080 bearer K")
        # Known only after token discovery, and still before any container.
        self.assert_refused("--glab already proxies", "--glab", GITLAB_TOKEN="glpat",
                            GITLAB_HOST="GitLab.example.com:8443",
                            CLAUDE_DOCKER_SECRET_X="gitlab.example.com bearer K")

    def test_port_8080_is_fine_without_api(self):
        r = self.launch("--secrets", K="k", CLAUDE_DOCKER_SECRET_X="api.example.com:8080 bearer K")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_key_variable_never_goes_in_by_name(self):
        # As another secret's user variable ...
        self.assert_refused("user variable that holds the key of CLAUDE_DOCKER_SECRET_A", name="B",
                            CLAUDE_DOCKER_SECRET_A="a.example.com bearer K",
                            CLAUDE_DOCKER_SECRET_B="b.example.com basic K:USER_OK")
        # ... as its own ...
        self.assert_refused("user variable that holds the key", CLAUDE_DOCKER_SECRET_X="a.example.com basic K:K")
        # ... or through another opt-in that forwards it.
        self.assert_refused("another flag forwards into the session (NPM_TOKEN)", "--registry", NPM_TOKEN=TOKEN,
                            CLAUDE_DOCKER_SECRET_X="npm.example.com bearer NPM_TOKEN")
        self.assert_refused("another flag forwards into the session (GITLAB_TOKEN)", "--glab-direct",
                            GITLAB_TOKEN=TOKEN, GITLAB_HOST="gitlab.example.com",
                            CLAUDE_DOCKER_SECRET_X="api.example.com bearer GITLAB_TOKEN")


if __name__ == "__main__":
    unittest.main()
