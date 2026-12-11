#!/usr/bin/env bash
# `f5-cli update` and the daily auto-update, against a fake releases page on 127.0.0.1.
#
#   bash tests/update.test.sh
#
# Releases are built the way .github/workflows/release.yml builds them and installed into a
# scratch prefix with systemctl faked, so nothing of the machine's own install is touched.
# Needs python3 and curl. Written for bash 3.2, like f5-cli.

# ok and no always succeed, so `test && ok || no` never runs both.
# shellcheck disable=SC2015
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(cd "$(mktemp -d)" && pwd -P)
SERVER=
cleanup() {
  [ -n "$SERVER" ] && kill "$SERVER" 2>/dev/null && wait "$SERVER" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
no() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$CASE" "$1"
  [ -s "$T/out" ] && sed 's/^/     | /' "$T/out"
}

command -v python3 >/dev/null && command -v curl >/dev/null || { echo "skip: needs python3 and curl"; exit 0; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# source <dir> <version> — the shipped files, stamped as that version.
source_tree() {
  mkdir -p "$1"
  cp -R "$ROOT/bin" "$ROOT/install.sh" "$ROOT/systemd" "$ROOT/launchd" "$ROOT/config.example" "$1/"
  sed "s/^VERSION=dev\$/VERSION=$2/" "$ROOT/bin/f5-cli" >"$1/bin/f5-cli"
}

# release <version> — published under $T/rel, as the workflow would.
release() {
  local d=$T/build/f5-cli-$1 out=$T/rel/v$1
  source_tree "$d" "$1"
  mkdir -p "$out"
  cp "$d/bin/f5-cli" "$out/f5-cli"
  tar -czf "$out/f5-cli.tar.gz" -C "$T/build" "f5-cli-$1"
  (cd "$out" && sha256 f5-cli f5-cli.tar.gz >SHA256SUMS)
}

latest() { printf '%s\n' "$1" >"$T/latest"; }

PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
cat >"$T/server.py" <<'EOF'
import http.server, os, sys
root, port = sys.argv[1], int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        with open(os.path.join(root, "requests"), "a") as f:
            f.write(self.path + "\n")
    def reply(self, body):
        if self.path == "/r/latest":
            v = open(os.path.join(root, "latest")).read().strip()
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:%d/r/tag/v%s" % (port, v))
            self.end_headers()
            return
        p = os.path.join(root, "rel", self.path[len("/r/download/"):])
        if not self.path.startswith("/r/download/") or not os.path.isfile(p):
            self.send_error(404)
            return
        data = open(p, "rb").read()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if body:
            self.wfile.write(data)
    def do_HEAD(self): self.reply(False)
    def do_GET(self): self.reply(True)
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
EOF
python3 -I "$T/server.py" "$T" "$PORT" &
SERVER=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done

mkdir -p "$T/fakebin" "$T/home/.config/systemd/user"
printf '#!/bin/sh\nprintf "systemctl %%s\\n" "$*" >>"%s/systemctl.log"\nexit 1\n' "$T" >"$T/fakebin/systemctl"
chmod +x "$T/fakebin/systemctl"

f5() {
  env HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config" XDG_STATE_HOME="$T/state" XDG_RUNTIME_DIR="$T/run" \
    PATH="$T/fakebin:$PATH" F5_CLI_CONFIG=/dev/null F5_CLI_SERVICE= F5_IN_CONTAINER=0 \
    F5_CLI_RELEASES="http://127.0.0.1:$PORT/r" "$@" >"$T/out" 2>&1
}
installed() { "$T/prefix/bin/f5-cli" version 2>/dev/null; }
unit=$T/home/.config/systemd/user/f5-cli.service

# An install of 1.0.0, with its unit and an older copy of that unit in place.
source_tree "$T/src-old" 1.0.0
f5 /bin/bash "$T/src-old/install.sh" --prefix "$T/prefix"
printf '[Service]\nExecStart=old\n' >"$unit"

CASE="update"
release 1.2.0
latest 1.2.0
f5 "$T/prefix/bin/f5-cli" update
rc=$?
[ "$rc" -eq 0 ] && [ "$(installed)" = "f5-cli 1.2.0" ] && ok "$CASE installs the latest release" \
  || no "expected 1.2.0, got $(installed) (exit $rc)"
grep -qx "ExecStart=$T/prefix/bin/f5-cli watch" "$unit" && ok "$CASE refreshes the unit already installed" \
  || no "expected the unit rewritten for $T/prefix"
[ ! -e "$T/home/.config/systemd/user/f5-cli-bridge.service" ] && ! grep -q enable "$T/systemctl.log" \
  && ok "$CASE enables and installs nothing new" || no "expected no new unit and no enable"

CASE="update with the unit unchanged"
release 1.2.1
latest 1.2.1
: >"$T/systemctl.log"
printf '#!/bin/sh\nprintf "systemctl %%s\\n" "$*" >>"%s/systemctl.log"\ncase "$*" in *is-active*) exit 0 ;; esac\nexit 1\n' "$T" >"$T/fakebin/systemctl"
f5 "$T/prefix/bin/f5-cli" update
! grep -q 'has changed' "$T/out" && ok "$CASE says nothing about it" || no "expected no 'has changed'"
printf '[Service]\nExecStart=old\n' >"$unit"
release 1.2.2
latest 1.2.2
f5 "$T/prefix/bin/f5-cli" update
grep -q 'has changed' "$T/out" && ok "update with the unit changed says so" || no "expected 'has changed'"
printf '#!/bin/sh\nprintf "systemctl %%s\\n" "$*" >>"%s/systemctl.log"\nexit 1\n' "$T" >"$T/fakebin/systemctl"

CASE="update when current"
f5 "$T/prefix/bin/f5-cli" update
rc=$?
[ "$rc" -eq 0 ] && grep -q 'is the latest' "$T/out" && ok "$CASE says so" || no "expected 'is the latest'"

CASE="update to an older release"
latest 1.1.0
f5 "$T/prefix/bin/f5-cli" update
[ "$(installed)" = "f5-cli 1.2.2" ] && ok "$CASE does not downgrade" || no "got $(installed)"

CASE="update with a bad checksum"
release 1.3.0
printf '%064d  f5-cli.tar.gz\n' 0 >"$T/rel/v1.3.0/SHA256SUMS"
latest 1.3.0
f5 "$T/prefix/bin/f5-cli" update
rc=$?
[ "$rc" -ne 0 ] && grep -q 'does not match' "$T/out" && [ "$(installed)" = "f5-cli 1.2.2" ] \
  && ok "$CASE is refused" || no "expected a refusal and 1.2.2 kept (exit $rc, $(installed))"

CASE="update from a checkout"
if [ -e "$ROOT/.git" ]; then
  f5 /bin/bash "$ROOT/bin/f5-cli" update
  rc=$?
  [ "$rc" -ne 0 ] && grep -q 'git checkout' "$T/out" && ok "$CASE is refused" || no "expected a refusal (exit $rc)"
else
  echo "skip $CASE (not a checkout)"
fi

# `up` looks once a day, then carries on as the new version: with no client
# installed, that version's `up` stops at the client check.
CASE="auto-update"
release 1.4.0
latest 1.4.0
f5 env F5_AUTO_UPDATE=0 F5_CLIENT="$T/none" "$T/prefix/bin/f5-cli" up
[ "$(installed)" = "f5-cli 1.2.2" ] && ok "$CASE is off with F5_AUTO_UPDATE=0" || no "got $(installed)"
f5 env F5_CLIENT="$T/none" F5_CLI_RELEASES="http://127.0.0.1:1/r" "$T/prefix/bin/f5-cli" up
[ "$(installed)" = "f5-cli 1.2.2" ] && ! grep -q 'latest release' "$T/out" \
  && ok "$CASE quietly tries again when the releases page is unreachable" || no "got $(installed)"
f5 env F5_CLIENT="$T/none" "$T/prefix/bin/f5-cli" up
[ "$(installed)" = "f5-cli 1.4.0" ] && grep -q 'not found' "$T/out" \
  && ok "$CASE from up installs it and carries on" || no "expected 1.4.0 and the client check, got $(installed)"
release 1.5.0
latest 1.5.0
f5 env F5_CLIENT="$T/none" "$T/prefix/bin/f5-cli" up
[ "$(installed)" = "f5-cli 1.4.0" ] && ok "$CASE looks only once a day" || no "got $(installed)"

CASE="install from a tagged checkout"
if command -v git >/dev/null; then
  g=$T/tagged
  source_tree "$g" dev
  git -C "$g" init -q && git -C "$g" add -A \
    && git -C "$g" -c user.name=t -c user.email=t@t commit -qm t && git -C "$g" tag v9.9.9
  f5 /bin/bash "$g/install.sh" --prefix "$T/tagged-prefix"
  v=$("$T/tagged-prefix/bin/f5-cli" version)
  [ "${v#f5-cli 9.9.9-}" != "$v" ] && ok "$CASE is not a release" || no "got $v"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
