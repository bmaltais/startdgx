#!/usr/bin/env bash
# Tests startdgx against a fake ssh that records its arguments.
#
# The file is three independent parts, split at the "#@part" markers below: main, discover and demo. Run bare, it starts the parts at
# once (each in a temp dir of its own) and prints their results in order; CLI_PART=name runs one part. Everything before the first marker
# is the shared setup; the last line, after "#@part end", ends every part.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
if [ -z "${CLI_PART:-}" ]; then
  out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
  parts=$(sed -n 's/^#@part \([a-z]*\)$/\1/p' "$0" | grep -vx end | awk '!seen[$0]++')
  for part in $parts; do CLI_PART=$part bash "$0" >"$out/$part" 2>&1 & done; wait
  for part in $parts; do cat "$out/$part"; done | grep -v '^1\.\.'
  total=$(cat "$out"/* | grep -c -E '^(not )?ok - '); bad=$(cat "$out"/* | grep -c '^not ok - ')
  echo "1..$total"; exit $((bad > 0))
fi
if [ -z "${CLI_FILTERED:-}" ]; then
  mine=$(mktemp); trap 'rm -f "$mine"' EXIT
  awk -v want="$CLI_PART" '/^#@part /{cur=$2; next} cur=="" || cur==want || cur=="end"' "$0" >"$mine"
  CLI_FILTERED=1 CLI_HERE=$here bash "$mine"; exit
fi
here=$CLI_HERE
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export XDG_CONFIG_HOME=$tmp/config PATH=$tmp/bin:$PATH
mkdir -p "$tmp/bin"
# The fake host. The host user's home is $FAKE_HOST/home, which holds the manifest, and $FAKE_HOST/root stands
# in for / under /etc and /usr/local. startdgx's own scripts (the backup, uninstall's phases and its root part) run
# for real against those two, with stubs that only log for the host's tools. The read-only probe reports
# $FAKE_HOST/probe, with the root files and agent link it really finds in the fake root on top; probe.after replaces
# that file once the install's root script has run. That script, the engine's, is only recorded: in its place
# $FAKE_HOST/engine-root, if there, writes to the fake root (as $root), then it fails when FAKE_ROOT_FAIL is set.
cat >"$tmp/bin/ssh" <<'F'
#!/usr/bin/env bash
cmd=${*: -1}
printf '%s\n' "$cmd" >>"$FAKE_LOG"
printf '%s\n' "$*" >>"$FAKE_LOG.args"
if [ "${*: -2:1}" = me@newkey ]; then
  printf '%s\n' "No ED25519 host key is known for newkey and you have requested strict checking." "Host key verification failed." >&2; exit 255
fi
root=$FAKE_HOST/root; [ "$root" != /root ] || exit 99
rooted() { sed "s#/etc/#$root/etc/#g; s#/usr/local/#$root/usr/local/#g"; }
host() { HOME=$FAKE_HOST/home PATH=$FAKE_HOSTBIN:$PATH "$@"; }
case "$cmd" in
  "bash -s") found=$(rooted | host bash -s 2>/dev/null | sed "s#$root##g"); cat "$FAKE_HOST/probe"
    printf '%s\n' "$found" | grep -E '^file:.*=.'; printf '%s\n' "$found" | grep -qx link_kind=none || printf '%s\n' "$found" | grep '^link_';;
  "bash -s -- startdgx-"*) rooted | host bash -s;;
  # delete --dry-run's read-only probe, run against the fake home.
  "python3 -I -"*) host bash -c "$cmd";;
  "sudo bash -c "*" startdgx-uninstall") printf '%s\n' "$@" >"$FAKE_HOST/root-call"; if [ -n "${FAKE_ROOT_FAIL:-}" ]; then exit 1; fi
    script=$(printf '%s' "${cmd#sudo }" | rooted); FAKE_AS_ROOT=1 host eval "$script";;
  "sudo bash -c "*) printf '%s\n' "$@" >"$FAKE_HOST/root-call"; if [ -f "$FAKE_HOST/engine-root" ]; then root=$root bash "$FAKE_HOST/engine-root"; fi
    if [ -n "${FAKE_ROOT_ESC:-}" ]; then printf 'root\033]52;c;ZXZpbA==\007says\n'; fi
    if [ -f "$FAKE_HOST/probe.after" ]; then cp "$FAKE_HOST/probe.after" "$FAKE_HOST/probe"; fi
    if [ -n "${FAKE_ROOT_FAIL:-}" ]; then exit 1; fi;;
  # fugue-helper install's upload of a local file: base64 text into the fake home.
  *"base64 -d > "*) host bash -c "$cmd";;
  *"cat > "*manifest*) mkdir -p "${FAKE_MANIFEST%/*}"; cat >"$FAKE_MANIFEST";;
  *"cat "*manifest.json*) cat "$FAKE_MANIFEST" 2>/dev/null; true;;
  *"profile"*) echo '{"ram_class":128,"gpus":[]}';;
  # A host that prints terminal controls: an OSC 52 clipboard write, a C1 CSI, a byte that isn't UTF-8.
  *"logs ctlerr"*) printf 'Error: bad\033[2Jthing\n' >&2; exit 1;;
  *"logs ctl"*) printf 'a\033]52;c;ZXZpbA==\007b\302\233c\td\n\377e\n';;
  *"start slow-load"*) sleep 2; echo "Started slow-load";;
  *"start hang-load"*) echo $$ >"$FAKE_HOST.ssh-pid"; exec sleep 30;;
  # The engine's detach_use: it starts one setup unit per model and says so, or that it's already running.
  *" use "*" --detach") rid=${cmd% --detach}; rid=${rid% --yes}; rid=${rid##* }; echo "Recipe $rid: 3 file(s)"
    if [ -e "$FAKE_HOST.use-$rid" ]; then echo "$rid is already being set up; follow it with: journalctl"
    else : >"$FAKE_HOST.use-$rid"; echo "Setting up $rid in the background; follow it with: journalctl"; fi;;
  # update of a recipe of yours: the stub engine's own answer, refusal included.
  *" update mine "*) host sh -c "$cmd";;
  # status's own command runs for real, in zsh where there is one (the hosts' login shell), against a stub engine in the fake home.
  *"status --json"*"'#manifest'"*) shell=bash; command -v zsh >/dev/null && shell=zsh; host "$shell" -c "$cmd";;
  *"status --json"*) echo '{"models":{}}';;
  # recipe validate and add make a temp folder, copy stdin into it and run the engine on it: run for real.
  *"mktemp -d"*"recipe "*) shell=bash; command -v zsh >/dev/null && shell=zsh; host "$shell" -c "$cmd";;
  *"recipe remove "*|*"recipe list"*|*"recipe confirm "*|*" measure "*) host sh -c "$cmd";;
  # The engine's share when tailscale serve refuses: it has already saved the share, and says why over several lines.
  *"share serve-off --off"*) echo "serve-off is no longer shared";;
  *"share serve-off"*) printf '%s\n' "Error: tailscale serve /local-ai/serve-off: Serve is not enabled on your tailnet." "To enable, visit:" "  https://login.tailscale.com/f/serve?node=n1" >&2; exit 1;;
  # The engine's share when tailscale serve hangs (a tailnet without Serve makes it wait for a click): it only says so.
  *"share serve-hang"*) echo "Error: tailscale serve didn't answer" >&2; exit 1;;
  *"fail"*) echo "Error: boom" >&2; exit 1;;
esac
F
cat >"$tmp/bin/rsync" <<'F'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_HOST/rsync.log"
if [ -n "${FAKE_RSYNC_FAIL:-}" ]; then echo "rsync: connection unexpectedly closed" >&2; exit 12; fi
F
chmod +x "$tmp/bin/ssh" "$tmp/bin/rsync"; export FAKE_LOG=$tmp/log FAKE_HOST=$tmp/host
export FAKE_MANIFEST=$FAKE_HOST/home/.local/share/startdgx/manifest.json FAKE_HOSTBIN=$tmp/hostbin
# The host's tools, as uninstall's scripts see them: each logs its arguments to $FAKE_HOST/calls; podman's
# networks, secrets, images and containers are files in $FAKE_HOST/podman (where busy makes network rm fail),
# tailscale's serve config is
# $FAKE_HOST/serve.json.
mkdir -p "$FAKE_HOSTBIN"
cat >"$tmp/stub" <<'F'
#!/usr/bin/env bash
printf '%s\n' "${0##*/} $*" >>"$FAKE_HOST/calls"
F
for tool in loginctl sudo; do cp "$tmp/stub" "$FAKE_HOSTBIN/$tool"; done
# systemctl logs like the others, and answers is-active with what a running-UNIT file in the fake host holds (inactive without one).
cat >"$FAKE_HOSTBIN/systemctl" <<'F'
#!/usr/bin/env bash
if [ "$*" != "${*/is-active/}" ]; then st=$(cat "$FAKE_HOST/running-${*: -1}" 2>/dev/null || echo inactive); echo "$st"; [ "$st" = active ]; exit; fi
printf '%s\n' "${0##*/} $*" >>"$FAKE_HOST/calls"
F
cat >"$FAKE_HOSTBIN/id" <<'F'
#!/usr/bin/env bash
echo "${FAKE_ID:-me}"
F
# The user's systemd manager is running.
{ cat "$tmp/stub"; echo 'echo 4242'; } >"$FAKE_HOSTBIN/pgrep"
# apt-get -s prints what apt would remove: the named packages, those in $FAKE_HOST/apt-also, and as root those in
# apt-also-root (what changed since a check as the user).
cat >"$FAKE_HOSTBIN/apt-get" <<'F'
#!/usr/bin/env bash
printf '%s\n' "apt-get $*" >>"$FAKE_HOST/calls"
if [ "$1" = -s ]; then
  echo "NOTE: This is only a simulation!"
  for pkg in "${@:3}" $(cat "$FAKE_HOST/apt-also" ${FAKE_AS_ROOT:+"$FAKE_HOST/apt-also-root"} 2>/dev/null); do [ "$pkg" = -- ] || echo "Remv $pkg [1.0-1]"; done
fi
F
cat >"$FAKE_HOSTBIN/podman" <<'F'
#!/usr/bin/env bash
printf '%s\n' "podman $*" >>"$FAKE_HOST/calls"
p=$FAKE_HOST/podman; key() { printf '%s' "${1//[\/:@]/_}"; }
case "$1 $2" in
  "network exists") [ -e "$p/network" ];;
  "network rm") if [ -e "$p/busy" ]; then echo "Error: network is in use" >&2; exit 2; fi; rm "$p/network";;
  "secret inspect") [ -e "$p/secret" ];;
  "secret rm") rm "$p/secret";;
  "image exists") [ -e "$p/image-$(key "$3")" ];;
  "image rm") rm "$p/image-$(key "$3")";;
  "ps -a") if [ -e "$p/used-$(key "${5#ancestor=}")" ]; then echo c0ffee; fi;;
esac
F
cat >"$FAKE_HOSTBIN/tailscale" <<'F'
#!/usr/bin/env bash
printf '%s\n' "tailscale $*" >>"$FAKE_HOST/calls"
case "$*" in
  "serve status --json") cat "$FAKE_HOST/serve.json" 2>/dev/null || echo '{}';;
  "ip -4") cat "$FAKE_HOST/tailnet-ip" 2>/dev/null || echo 100.64.0.10;;
  "debug prefs") printf '{"OperatorUser": "%s"}\n' "$(cat "$FAKE_HOST/operator" 2>/dev/null)";;
  "set --operator="*) printf '%s' "${2#--operator=}" >"$FAKE_HOST/operator";;
  "serve --yes --set-path "*" off") python3 -c '
import json, sys
path, file = sys.argv[1:]
config = json.load(open(file))
handlers = [web["Handlers"] for web in config.get("Web", {}).values() if path in web.get("Handlers", {})]
if not handlers:
  sys.exit(print("Error: handler Not Found", file=sys.stderr) or 1)
for found in handlers:
  del found[path]
json.dump(config, open(file, "w"))' "$4" "$FAKE_HOST/serve.json";;
esac
F
# The engine, whose share --off drops its route, and the listing with the last one, as publish_shares does.
cat >"$tmp/engine-stub" <<'F'
#!/usr/bin/env bash
printf '%s\n' "engine $*" >>"$FAKE_HOST/calls"
if [ "$1 $3" = "share --off" ]; then python3 -c '
import json, sys
rid, file = sys.argv[1:]
config = json.load(open(file))
for web in config.get("Web", {}).values():
  web["Handlers"].pop("/local-ai/" + rid, None)
  if not [path for path in web["Handlers"] if path.startswith("/local-ai/") and path != "/local-ai/models.json"]:
    web["Handlers"].pop("/local-ai/models.json", None)
json.dump(config, open(file, "w"))' "$2" "$FAKE_HOST/serve.json"; fi
F
chmod +x "$FAKE_HOSTBIN"/*
# A Spark's probe, plain DGX OS with Podman 4; later key=value arguments override earlier ones.
spark() {
  printf '%s\n' user=me home=/home/me "gpu=NVIDIA GB10" "dgx_name=DGX Spark" podman=yes rsync=yes python3=yes \
    linger=no podman_major=4 var_cdi_gids=yes memlock_limits=no link_kind=none link_target= engine= "$@"
}
fresh_host() { rm -rf "$FAKE_HOST"; mkdir -p "$FAKE_HOST/home" "$FAKE_HOST/root"; spark "$@" >"$FAKE_HOST/probe"; }
# put PATH CONTENT: writes a file in the fake root.
put() { mkdir -p "$FAKE_HOST/root${1%/*}"; printf '%s\n' "$2" >"$FAKE_HOST/root$1"; }
sha() { sha256sum <"$FAKE_HOST/root$1" | cut -c1-64; }
after() { spark "$@" >"$FAKE_HOST/probe.after"; }
engine=$tmp/engine; mkdir -p "$engine"
cat >"$engine/agent_local.py" <<'F'
HOST_SETUP = r'''
echo engine-host-setup "$1" @CDI_COMPAT@
'''
CDI_COMPAT = 'engine-cdi-compat'
MACHINE_SETUP_TAIL = 'ln -sf "$2" /usr/local/bin/omarchy-models\n'
F
n=0; bad=0
ok() { n=$((n+1)); if [ "$1" = 0 ]; then echo "ok - $2"; else bad=$((bad+1)); echo "not ok - $2"; fi; }
s() { "$here/bin/startdgx" "$@"; }
none_of() { local f; for f; do [ ! -e "$f" ] || return 1; done; }
present() { local f; for f; do [ -e "$f" ] || return 1; done; }
same() { [ "$1" = "$2" ]; }
# The engine's contract tests need the fork's own code at the tag startdgx pins: STARTDGX_ENGINE if set, else that tag exported
# from the checkout at ~/StartFS/github/omarchy-local-ai (whatever branch it sits on), else none and those cases are skipped.
engine_checkout=${STARTDGX_ENGINE:-}
if [ -z "$engine_checkout" ]; then
  pinned_tag=$("$here/bin/startdgx" engine | cut -d' ' -f2)
  if git -C "$HOME/StartFS/github/omarchy-local-ai" rev-parse -q --verify "refs/tags/$pinned_tag" >/dev/null 2>&1; then
    mkdir -p "$tmp/engine-pin" && git -C "$HOME/StartFS/github/omarchy-local-ai" archive "$pinned_tag" | tar -x -C "$tmp/engine-pin" && engine_checkout=$tmp/engine-pin
  fi
fi
# The fake terminal launcher, which records how many arguments it got, then each one.
cat >"$tmp/bin/omarchy-launch-floating-terminal-with-presentation" <<'F'
#!/usr/bin/env bash
{ echo "$#"; printf '%s\n' "$@"; } >>"$FAKE_LAUNCH"
F
chmod +x "$tmp/bin/omarchy-launch-floating-terminal-with-presentation"; export FAKE_LAUNCH=$tmp/launch.log
cli=$(realpath "$here/bin/startdgx")
launched() { : >"$FAKE_LAUNCH"; s launch "$@" >/dev/null 2>&1 && cat "$FAKE_LAUNCH"; }
tf=TensorFold/Qwen3.8-27B-MLX-4bit
vl=TensorFold/Qwen3.8-VL-27B-MLX-4bit

#@part main
s status me@dgx >/dev/null 2>&1; ok $((!$?)) "an unknown host is refused"
s add me@dgx >/dev/null; ok $? "add records the host"
grep -q '"ram_class": 128' "$XDG_CONFIG_HOME/startdgx/hosts.json"; ok $? "add keeps the host's profile"
s hosts --json | grep -q me@dgx; ok $? "hosts lists it"
eng=$FAKE_HOST/home/.local/share/omarchy-local-ai; mkdir -p "$eng"; cat >"$eng/omarchy-local-ai" <<'F'
#!/bin/sh
# The engine's recipe commands, as the fork's: validate prints its errors on stdout and exits 1, add's rejection is an
# Error: on stderr, and remove refuses a recipe a model uses, naming the model.
if [ "$1" = recipe ]; then
  case "$2" in
    validate) if grep -q CLAIM "$3"; then printf '%s\n' "recipes/claim.variant[0].source: a recipe of yours can't claim measured numbers (only \`measure\` writes them); set source = \"estimated\" or source = \"drafted\"" "recipes/claim.variant[1].source: a recipe of yours can't claim measured numbers (only \`measure\` writes them); set source = \"estimated\" or source = \"drafted\""; exit 1; fi
      if grep -q BAD "$3"; then printf '%s\n' "recipes/bad: no name" "recipes/bad: no runtime"; exit 1; fi; echo "Recipe $(basename "$3" .toml) is valid";;
    add) if grep -q BAD "$3"; then printf '%s\n' "Error: recipes/bad: no name" "recipes/bad: no runtime" >&2; exit 1; fi
      cp "$3" "$HOME/added.toml"; basename "$3" >"$HOME/added.name"; echo "Added recipe $(basename "$3" .toml)";;
    remove) if [ "$3" = used ]; then echo "Error: Recipe used is used by the model used (Used) set up here; remove it first with: omarchy models remove used" >&2; exit 1; fi; echo "Removed recipe $3";;
    list) echo '[{"id":"mine","user":true,"source":"drafted"}]';;
    confirm) if [ "$3" = none ]; then echo "Error: Recipe none has no estimated variant to confirm" >&2; exit 1; fi; echo "Confirmed 1 estimated variant(s) of $3";;
  esac
  exit
fi
# update: a recipe of yours is refused without --yes, with the engine's own two lines.
if [ "$1" = update ] && [ "$2" = mine ]; then
  case " $* " in *" --yes "*) echo "Updating mine in the background";; *)
    printf '%s\n' "Error: mine is a recipe of yours, so it isn't set up without your say-so." "Review it, then run: omarchy models use mine --yes" >&2; exit 1;; esac
  exit
fi
if [ "$1" = measure ]; then
  printf '%s\n' "Measure $2 at context $4 (now a drafted variant)" "  download: 3.5 GiB to download (3.5 GiB in 2 file(s))" "  load: Mine on tensorfold, context $4"
  if [ "$5" = --yes ]; then echo "Measured $2 at context $4: 61.2 GiB RAM"; echo "$2" >"$HOME/measured"; else echo "Nothing was changed. Run again with --yes to do it."; fi
  exit
fi
if [ -f "$HOME/fake-status.json" ] && [ "$1 $2" = "status --json" ]; then cat "$HOME/fake-status.json"; exit; fi
if [ "$1 $2" = "memory --json" ]; then if [ -f "$HOME/fake-memory.json" ]; then cat "$HOME/fake-memory.json"; exit; fi; echo "usage: no memory" >&2; exit 2; fi
echo '{"models":{}}'
F
chmod +x "$eng/omarchy-local-ai"
s status me@dgx | grep -q models; ok $? "status passes the engine's JSON through"
# status says when the host's engine is older than the pin (the manifest records its tag), and only then
pin=$(s engine | cut -d' ' -f2)
st() { s status me@dgx | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ($1))"; }
settag() { mkdir -p "${FAKE_MANIFEST%/*}"; printf '{\n  "engine": {\n    "tag": "%s",\n    "repo": "r"\n  }\n}\n' "$1" >"$FAKE_MANIFEST"; }
rm -f "$FAKE_MANIFEST"; st '"engine_update" not in d and d["models"] == {}'; ok $? "status adds nothing where the host records no engine tag"
# what a running model holds now rides on it too (the engine's memory --json); an engine without it adds nothing
st '"live_ram_gib" not in str(d)'; ok $? "status adds no live memory where the engine has no memory command"
echo '{"models":{"a":{"recipe":"a","unit":"active"},"b":{"recipe":"b","unit":"inactive"}}}' >"$FAKE_HOST/home/fake-status.json"; echo '{"a": 12.4, "zzz": 1.0}' >"$FAKE_HOST/home/fake-memory.json"
st 'd["models"]["a"]["live_ram_gib"] == 12.4 and "live_ram_gib" not in d["models"]["b"] and "zzz" not in str(d)'; ok $? "status puts each running model's live memory on its row"
rm -f "$FAKE_HOST/home/fake-status.json" "$FAKE_HOST/home/fake-memory.json"
st 'isinstance(d["ram_available_gib"], float) and d["ram_available_gib"] > 0'; ok $? "status carries the host's available memory, which counts what programs outside the engine hold"
settag v0.6.3-dgx.1; st 'd["engine_update"] == {"from": "v0.6.3-dgx.1", "to": "'"$pin"'"}'; ok $? "status says an older engine can be updated to the pin"
settag "$pin"; st '"engine_update" not in d'; ok $? "and nothing where the host has the pin"
st 'd["engine_tag"] == "'"$pin"'"'; ok $? "status says the host's engine tag"
settag v9.9.9-dgx.9; st '"engine_update" not in d'; ok $? "and nothing where the host is newer, which an update would downgrade"
settag 'not a tag'; st '"engine_update" not in d and "engine_tag" not in d'; ok $? "and nothing for a tag it can't read"
rm -f "$FAKE_MANIFEST"
s start me@dgx qwen3.8-27b-tensorfold >/dev/null; ok $? "start runs on the host"
tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai start qwen3.8-27b-tensorfold'; ok $? "start sends the recipe to the engine"
tail -1 "$FAKE_LOG" | grep -q -- '--make-room'; ok $((!$?)) "and no --make-room unless asked"
s start me@dgx qwen3.8-27b-tensorfold --make-room >/dev/null; ok $? "start --make-room runs on the host"
tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai start qwen3.8-27b-tensorfold --make-room'; ok $? "and passes --make-room to the engine"
s stop me@dgx >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai stop$'; ok $? "stop without a model stops every one"
s delete me@dgx qwen3.8-27b-tensorfold >/dev/null; tail -3 "$FAKE_LOG" | grep -q 'remove qwen3.8-27b-tensorfold'; ok $? "delete maps to the engine's remove"
s share me@dgx qwen3.8-27b-tensorfold >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai share qwen3.8-27b-tensorfold$'; ok $? "share sends the recipe to the engine's share"
s share me@dgx qwen3.8-27b-tensorfold --off >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai share qwen3.8-27b-tensorfold --off$'; ok $? "share --off stops sharing it"
before=$(wc -l <"$FAKE_LOG"); s share me@dgx '--off;x' >/dev/null 2>&1; ok $((!$?)) "share refuses what is no recipe id"
same "$(wc -l <"$FAKE_LOG")" "$before"; ok $? "and sends the engine nothing"
err=$(s share me@dgx serve-off 2>&1 >/dev/null); ok $((!$?)) "a share the engine refuses fails"
same "$(echo "$err" | wc -l)" 1 && echo "$err" | grep -q '^Error: serve-off is not shared: tailscale serve /local-ai/serve-off: Serve is not enabled on your tailnet. To enable, visit: https://login.tailscale.com/f/serve?node=n1$'
ok $? "with the engine's whole message on one line, saying the model is not shared"
tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai share serve-off --off$'; ok $? "and the share the engine had already saved is taken back"
s share me@dgx serve-off --off >/dev/null; ok $? "so that unsharing it works"
err=$(s share me@dgx serve-hang 2>&1 >/dev/null)
same "$err" "Error: serve-hang is not shared: tailscale serve didn't answer. Serve may not be enabled on the tailnet: enable it at https://login.tailscale.com/f/serve, then share again"
ok $? "a share whose tailscale serve hangs says Serve may not be enabled, and where to enable it"
s update me@dgx qwen3.8-27b-tensorfold >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai update qwen3.8-27b-tensorfold --detach$'; ok $? "update asks the engine for a detached update, without --yes"
s update me@dgx mine | grep -q "Updating mine"; ok $? "update of a recipe of yours is retried with --yes when the engine asks for it"
tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai update mine --detach --yes$'; ok $? "and the retry is the engine's own update with --yes"
# use --ctx, and variants: the context sizes a recipe has measured, read from the recipe file on the host
s use me@dgx qwen3.8-27b-tensorfold --detach --ctx 65536 >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai use qwen3.8-27b-tensorfold --ctx 65536 --detach$'; ok $? "use --ctx sends the context to the engine"
s use me@dgx qwen3.8-27b-tensorfold --ctx abc >/dev/null 2>&1; ok $((!$?)) "use --ctx refuses what isn't a number"
mkdir -p "$FAKE_HOST/home/.local/share/omarchy-local-ai/recipes"
cat >"$FAKE_HOST/home/.local/share/omarchy-local-ai/recipes/vr.toml" <<'F'
name = "VR"
[[variant]]
ctx = 65536
peak_ram_gib = 60
peak_gpu_gib = 58
[[variant]]
ctx = 262144
peak_ram_gib = 91.5
peak_gpu_gib = 90
source = "estimated"
F
s variants me@dgx vr --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d == [{'ctx': 262144, 'peak_ram_gib': 91.5, 'peak_gpu_gib': 90, 'source': 'estimated', 'confirmed': False}, {'ctx': 65536, 'peak_ram_gib': 60, 'peak_gpu_gib': 58, 'source': 'measured', 'confirmed': False}]))"
ok $? "variants lists a recipe's contexts, largest first, each with its source (measured unless the recipe says otherwise)"
s variants me@dgx vr | grep -q '262144.*91.5'; ok $? "and as text without --json"
s variants me@dgx nope --json >/dev/null 2>&1; ok $((!$?)) "a recipe the host doesn't have is an error"
s variants me@dgx '../x' --json >/dev/null 2>&1; ok $((!$?)) "variants refuses what is no recipe id"
# Recipes: a .toml on this computer goes over ssh on stdin to the engine's recipe commands, in a folder of its own, named
# for its id (the engine takes the id from the file name).
rd=$tmp/recipes; mkdir -p "$rd"
printf 'name = "Mine"\n' >"$rd/mine.toml"; printf 'BAD = 1\n' >"$rd/bad.toml"
out=$(s recipe validate me@dgx "$rd/mine.toml"); ok $? "recipe validate accepts a good file"
same "$out" "Recipe mine is valid"; ok $? "and says what the engine said"
grep -qF "recipe validate \"\$d\"/mine.toml" "$FAKE_LOG"; ok $? "it asks the engine to validate a copy named for the id"
out=$(s recipe validate me@dgx "$rd/bad.toml" 2>&1 >/dev/null); ok $((!$?)) "recipe validate refuses a bad file"
same "$out" "$(printf 'recipes/bad: no name\nrecipes/bad: no runtime')"; ok $? "and prints each of the engine's errors on its own line"
s recipe validate me@dgx "$rd/bad.toml" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d == {"ok": False, "id": "bad", "errors": ["recipes/bad: no name", "recipes/bad: no runtime"], "message": ""}))'
ok $? "recipe validate --json gives the errors as a list, and exits 0, since the machine answered"
printf 'CLAIM = 1\n' >"$rd/claim.toml"
out=$(s recipe validate me@dgx "$rd/claim.toml" 2>&1 >/dev/null); ok $((!$?)) "a recipe the engine rejects for claiming measured numbers is refused"
same "$(echo "$out" | wc -l)" 2 && echo "$out" | sed -n 1p | grep -q 'variant\[0\]' && echo "$out" | sed -n 2p | grep -q 'variant\[1\]'; ok $? "with each of the engine's lines shown on its own line"
rm -f "$FAKE_HOST/home/added.toml"
s recipe validate me@dgx "$rd/mine.toml" >/dev/null; none_of "$FAKE_HOST/home/added.toml"; ok $? "validating changes nothing on the host"
out=$(s recipe add me@dgx "$rd/mine.toml"); same "$out" "Added recipe mine"; ok $? "recipe add installs it under its id"
cmp -s "$rd/mine.toml" "$FAKE_HOST/home/added.toml" && same "$(cat "$FAKE_HOST/home/added.name")" mine.toml; ok $? "the engine got the file's text on stdin, named mine.toml"
s recipe add me@dgx "$rd/bad.toml" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["ok"] is False and d["errors"] == ["recipes/bad: no name", "recipes/bad: no runtime"]))'
ok $? "a rejected add lists the engine's errors, one each, without its Error: prefix"
s recipe add me@dgx "$rd/mine.toml" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d == {"ok": True, "id": "mine", "errors": [], "message": "Added recipe mine"}))'
ok $? "recipe add --json says it was added"
before=$(wc -l <"$FAKE_LOG")
printf 'x' >"$rd/Not_An_Id.toml"; printf 'x' >"$rd/notes.txt"
for f in "$rd/Not_An_Id.toml" "$rd/notes.txt" "$rd/missing.toml" "$rd"; do s recipe validate me@dgx "$f" >/dev/null 2>&1; ok $((!$?)) "recipe validate refuses $(basename "$f") without asking the host"; done
same "$(wc -l <"$FAKE_LOG")" "$before"; ok $? "and sends the host nothing"
head -c 300000 /dev/zero | tr '\0' 'a' >"$rd/huge.toml"; s recipe validate me@dgx "$rd/huge.toml" >/dev/null 2>&1; ok $((!$?)) "a file too big to be a recipe is refused"
tilde='~'; (cd "$rd" && HOME=$rd s recipe validate me@dgx "$tilde/mine.toml" >/dev/null); ok $? "a leading ~ is this computer's home"
s recipe list me@dgx --json | grep -q '"user":true'; ok $? "recipe list --json passes the engine's listing through"
out=$(s recipe remove me@dgx mine); same "$out" "Removed recipe mine"; ok $? "recipe remove removes an unused recipe"
out=$(s recipe remove me@dgx used 2>&1); ok $((!$?)) "recipe remove of one a model uses fails"
same "$out" "Error: Recipe used is used by the model used (Used) set up here; remove it first with: omarchy models remove used"; ok $? "with the engine's message"
s recipe remove me@dgx '../x' >/dev/null 2>&1; ok $((!$?)) "recipe remove refuses what is no recipe id"
printf 'name = "Dash"\n' >"$rd/-dash.toml"
(cd "$rd" && s recipe validate me@dgx -- -dash.toml >/dev/null 2>&1); ok $((!$?)) "a path that starts with - is a path after --, and is then refused as a name that can't be an id"
printf 'name = "Dash"\n' >"$rd/dash.toml"; (cd "$rd" && s recipe validate me@dgx -- dash.toml >/dev/null); ok $? "recipe validate takes -- before the file"
(cd "$rd" && s recipe add me@dgx -- dash.toml >/dev/null); ok $? "and so does recipe add"
s recipe validate me@dgx -x >/dev/null 2>&1; ok $((!$?)) "a path that starts with - without -- is an unknown option, not a file"
s recipe validate nobody@else "$rd/mine.toml" >/dev/null 2>&1; ok $((!$?)) "recipe commands refuse a machine that isn't added"
# measure and confirm: the engine's own, over ssh. Without --yes measure says what it would download and changes nothing.
rm -f "$FAKE_HOST/home/measured"
out=$(s recipe measure me@dgx mine --ctx 65536); ok $? "recipe measure without --yes succeeds"
echo "$out" | grep -q '3.5 GiB to download' && echo "$out" | grep -q 'Nothing was changed'; ok $? "and shows the engine's dry-run text: the download, what it loads"
tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai measure mine --ctx 65536$' && none_of "$FAKE_HOST/home/measured"; ok $? "asking the engine without --yes, which changes nothing"
out=$(s recipe measure me@dgx mine --ctx 65536 --yes); ok $? "recipe measure --yes runs it"
tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai measure mine --ctx 65536 --yes$' && present "$FAKE_HOST/home/measured"; ok $? "with the engine's --yes"
s recipe measure me@dgx mine >/dev/null 2>&1; ok $((!$?)) "recipe measure needs --ctx"
s recipe measure me@dgx mine --ctx abc >/dev/null 2>&1; ok $((!$?)) "and a number for it"
s recipe measure me@dgx '../x' --ctx 1 >/dev/null 2>&1; ok $((!$?)) "recipe measure refuses what is no recipe id"
out=$(s recipe confirm me@dgx mine); same "$out" "Confirmed 1 estimated variant(s) of mine"; ok $? "recipe confirm accepts a recipe's estimated numbers"
out=$(s recipe confirm me@dgx none 2>&1); ok $((!$?)) "recipe confirm of a recipe with nothing to confirm fails"
same "$out" "Error: Recipe none has no estimated variant to confirm"; ok $? "with the engine's message"
# recipe context: a drafted variant added to the host's copy of a recipe of yours, put back through the engine's recipe add.
st=$FAKE_HOST/home/.local/state/omarchy/agent-local/recipes; mkdir -p "$st"
printf 'name = "Mine"\nsummary = "s"\nruntime = "tensorfold"\n\n[[variant]]\nctx = 8192\npeak_ram_gib = 6.4\npeak_gpu_gib = 6.0\nsource = "drafted"\n' >"$st/ctxr.toml"
rm -f "$FAKE_HOST/home/added.toml"
out=$(s recipe context me@dgx ctxr --ctx 262144); same "$out" "Added a 256K context to ctxr, drafted: measure it before it counts as fitting"; ok $? "recipe context adds a drafted context"
python3 - "$FAKE_HOST/home/added.toml" <<'PY'
import sys, tomllib
v = tomllib.load(open(sys.argv[1], "rb"))["variant"]
sys.exit(not (len(v) == 2 and v[0]["ctx"] == 8192 and v[1] == {"ctx": 262144, "peak_ram_gib": 6.4, "peak_gpu_gib": 6.0, "source": "drafted"}))
PY
ok $? "through the engine's recipe add: the old variant kept, the new one drafted with the biggest one's numbers"
same "$(cat "$FAKE_HOST/home/added.name")" ctxr.toml; ok $? "named for the recipe's id"
rm -f "$FAKE_HOST/home/added.toml"
out=$(s recipe context me@dgx ctxr --ctx 8192 2>&1); ok $((!$?)) "a context the recipe has already is refused"
same "$out" "Error: ctxr: it has a 8K context already"; ok $? "saying so"
none_of "$FAKE_HOST/home/added.toml"; ok $? "and nothing is written"
s recipe context me@dgx nosuch --ctx 65536 >/dev/null 2>&1; ok $((!$?)) "a recipe of yours that isn't there is refused"
s recipe context me@dgx ctxr --ctx 12 >/dev/null 2>&1; ok $((!$?)) "a context under 1024 is refused"
printf 'name = "Mine"\nsummary = "s"\nruntime = "tensorfold"\n\n[[variant]]\nctx = 8192\npeak_ram_gib = 6.4\npeak_gpu_gib = 6.0\nsource = "drafted"\n\n[[variant]]\nctx = 65536\npeak_ram_gib = 20.0\npeak_gpu_gib = 18.0\nsource = "estimated"\n\n[[hardware]]\ngpu = "nvidia-gb10"\n' >"$st/ctxr.toml"
rm -f "$FAKE_HOST/home/added.toml"
out=$(s recipe context me@dgx ctxr --ctx 8192 --remove); same "$out" "Removed the 8K context from ctxr"; ok $? "recipe context --remove takes a context away"
python3 - "$FAKE_HOST/home/added.toml" <<'PY'
import sys, tomllib
d = tomllib.load(open(sys.argv[1], "rb"))
sys.exit(not ([v["ctx"] for v in d["variant"]] == [65536] and d["hardware"] == [{"gpu": "nvidia-gb10"}]))
PY
ok $? "through the engine's recipe add, the other variant and the other tables kept"
rm -f "$FAKE_HOST/home/added.toml"
out=$(s recipe context me@dgx ctxr --ctx 12288 --remove 2>&1); ok $((!$?)) "a context it hasn't can't be removed"
same "$out" "Error: ctxr: it has no 12K context"; ok $? "saying so"
printf 'name = "Mine"\nsummary = "s"\nruntime = "tensorfold"\n\n[[variant]]\nctx = 8192\npeak_ram_gib = 6.4\npeak_gpu_gib = 6.0\nsource = "drafted"\n' >"$st/ctxr1.toml"
s recipe context me@dgx ctxr1 --ctx 8192 --remove >/dev/null 2>&1; ok $((!$?)) "the only context stays"
none_of "$FAKE_HOST/home/added.toml"; ok $? "and nothing is written"
s recipe context me@dgx ctxr >/dev/null 2>&1; ok $((!$?)) "recipe context needs --ctx"
s recipe context me@dgx '../x' --ctx 65536 >/dev/null 2>&1; ok $((!$?)) "recipe context refuses what is no recipe id"
# use of a recipe of yours: the engine wants --yes, which is sent only when asked for.
s use me@dgx mine --detach --yes >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai use mine --yes --detach$'; ok $? "use --yes passes the confirmation to the engine"
s use me@dgx mine --detach --ctx 65536 --yes >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai use mine --ctx 65536 --yes --detach$'; ok $? "with a context too"
s use me@dgx mine --yes >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai use mine --yes$'; ok $? "use --yes without --detach passes it on too"
s use me@dgx mine >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai use mine$'; ok $? "use never adds --yes by itself, even for a recipe of yours: only the person's say-so sends it"
s use me@dgx mine --detach --ctx 65536 >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'use mine --ctx 65536 --detach$'; ok $? "a context change doesn't send it either"
s use me@dgx q-noyes --detach >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'use q-noyes --detach$'; ok $? "and is not sent when not asked for"
# variants reads the recipes of yours, in the engine's state dir, as well as the curated ones
mkdir -p "$FAKE_HOST/home/.local/state/omarchy/agent-local/recipes"
cat >"$FAKE_HOST/home/.local/state/omarchy/agent-local/recipes/ur.toml" <<'F'
name = "UR"
[[variant]]
ctx = 32768
peak_ram_gib = 12.3456781
peak_gpu_gib = 18
source = "estimated"
[[variant]]
ctx = 65536
peak_ram_gib = 30
peak_gpu_gib = 28
source = "drafted"
F
s variants me@dgx ur --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ([(v['ctx'], v['source']) for v in d] == [(65536, 'drafted'), (32768, 'estimated')]))"
ok $? "variants reads a recipe of yours from the engine's state dir, with each variant's source"
echo '{"ur": ["32768/12.3456781/18.0"], "other": ["65536/30/28"]}' >"$FAKE_HOST/home/.local/state/omarchy/agent-local/recipes-confirmed.json"
s variants me@dgx ur --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ([(v['ctx'], v['source'], v['confirmed']) for v in d] == [(65536, 'drafted', False), (32768, 'estimated', True)]))"
ok $? "variants marks an estimated variant the person confirmed (the engine's confirmations file keys it by id and its ctx/ram/gpu numbers, written as the float's repr: 12.3456781 and 18.0)"
# Contract with the engine: when the fork at the pinned tag is there (see engine_checkout at the top), its own variant_key
# must give the key the fixture above holds, so a change to the engine's key format fails here and not on a host.
fork_engine=$engine_checkout
if [ -f "$fork_engine/agent_local.py" ]; then
  engine_key=$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import agent_local as a; print(a.variant_key({"ctx": 32768, "peak_ram_gib": 12.3456781, "peak_gpu_gib": 18}))' "$fork_engine" 2>/dev/null)
  matches=1; if [ "$engine_key" = "32768/12.3456781/18.0" ]; then matches=0; fi
  ok $matches "the engine's variant_key gives the key variants reads (a fork checkout is present)"
else
  ok 0 "the engine's variant_key contract is skipped: no fork checkout at the pinned tag (set STARTDGX_ENGINE)"
fi
rm -rf "$FAKE_HOST/home/.local/state/omarchy/agent-local/recipes" "$FAKE_HOST/home/.local/state/omarchy/agent-local/recipes-confirmed.json"
# delete --dry-run: what a removal would free, read from the engine's files and changing none. Model m1 links its own
# blob and one it shares with m2; m3 is a setup in progress with a half-downloaded file in staging.
ed=$FAKE_HOST/home/.local/share/omarchy/agent-local es=$FAKE_HOST/home/.local/state/omarchy/agent-local
mkdir -p "$ed/blobs/sha256" "$ed/models/m1" "$ed/models/m2" "$ed/staging" "$es/models" "$es/installing"
head -c 3000 /dev/zero >"$ed/blobs/sha256/own"; head -c 500 /dev/zero >"$ed/blobs/sha256/shared"
ln "$ed/blobs/sha256/own" "$ed/models/m1/weights"; ln "$ed/blobs/sha256/shared" "$ed/models/m1/tokenizer"; ln "$ed/blobs/sha256/shared" "$ed/models/m2/tokenizer"
echo '{}' >"$es/models/m1.json"; echo '{}' >"$es/models/m2.json"
part=$(printf 'a%.0s' {1..64}).part; head -c 700 /dev/zero >"$ed/staging/$part"
printf '{"phase": "downloading", "partials": ["%s", "../../escape.part"]}\n' "$part" >"$es/installing/m3.json"
: >"$FAKE_LOG"
same "$(s delete --dry-run --json me@dgx m1)" '{"recipe": "m1", "setting_up": false, "bytes": 3000}'; ok $? "delete --dry-run --json counts what only that model links"
same "$(s delete --dry-run --json me@dgx m2)" '{"recipe": "m2", "setting_up": false, "bytes": 0}'; ok $? "and nothing for weights another model shares"
same "$(s delete --dry-run --json me@dgx m3)" '{"recipe": "m3", "setting_up": true, "bytes": 700}'; ok $? "a setup in progress frees what it downloaded so far"
same "$(s delete --dry-run me@dgx m1)" "Removing m1 would free 2.9 KiB"; ok $? "delete --dry-run says it in one line"
same "$(s delete --dry-run me@dgx m3)" "Cancelling the setup of m3 would delete the 700 B downloaded so far"; ok $? "and for a setup, that it cancels it"
out=$(s delete --dry-run me@dgx m4 2>&1); ok $((!$?)) "delete --dry-run refuses a model that isn't set up"
same "$out" "Error: m4 isn't set up on me@dgx"; ok $? "and says so"
! grep -q remove "$FAKE_LOG" && present "$ed/blobs/sha256/own" "$ed/models/m1/weights" "$es/models/m1.json" "$ed/staging/$part"; ok $? "delete --dry-run removes nothing"
s delete --dry-run me@dgx 'x;reboot' >/dev/null 2>&1; ok $((!$?)) "delete --dry-run refuses a recipe id with shell characters"
s start me@dgx 'x; rm -rf ~' >/dev/null 2>&1; ok $((!$?)) "a recipe id with shell characters is refused"
s add -oProxyCommand=x >/dev/null 2>&1; ok $((!$?)) "a host that looks like an ssh option is refused"
out=$(s add me@newkey 2>&1); ok $((!$?)) "add refuses a machine whose host key ssh hasn't seen"
same "$out" "Error: ssh hasn't seen me@newkey's host key yet: Add machine's tailnet list saves it, or run ssh me@newkey once"; ok $? "and says how to get it"
: >"$FAKE_LOG"; s add me@dgx:x >/dev/null 2>&1; ok $((!$?)) "a host with a colon is refused"
s install --dry-run me@spark:x --engine-path /nonexistent >/dev/null 2>&1; ok $((!$?)) "install refuses a host with a colon, which rsync would read as a daemon or path"
same "$(wc -l <"$FAKE_LOG")" 0; ok $? "a host with a colon never reaches ssh"
out=$(s start me@dgx slow-load --timeout 1 2>&1); ok $((!$?)) "start gives up after --timeout seconds"
echo "$out" | grep -qx "Error: me@dgx didn't answer in time"; ok $? "and says the host didn't answer in time"
s start --help | grep -q 'default: 600'; ok $? "start waits 600 seconds by default, for the model to load"
tail -1 "$FAKE_LOG.args" | grep -q -- '-o ServerAliveInterval=15 -o ServerAliveCountMax=3 '; ok $? "ssh sends keepalives, so a host that went away is noticed in 45 s"
# storage: the disks a host could keep its models on, read from lsblk (stubbed here) and changing nothing. A disk
# qualifies when it is mounted and isn't the root device, the efi partition or a snap's loop; it is usable when its
# filesystem handles symlinks and permissions.
cat >"$FAKE_HOSTBIN/lsblk" <<'F'
#!/usr/bin/env bash
cat <<J
{"blockdevices":[
 {"name":"loop0","type":"loop","tran":null,"fstype":"squashfs","mountpoint":"/snap/core22/1","fssize":"73400320","fsavail":"0"},
 {"name":"nvme0n1","type":"disk","tran":"nvme","fstype":null,"mountpoint":null,"children":[
  {"name":"nvme0n1p1","type":"part","tran":"nvme","fstype":"vfat","mountpoint":"/boot/efi","fssize":"535822336","fsavail":"528482304"},
  {"name":"nvme0n1p2","type":"part","tran":"nvme","fstype":"ext4","mountpoint":"/","fssize":"982000000000","fsavail":"424000000000"}]},
 {"name":"sda","type":"disk","tran":"usb","fstype":null,"mountpoint":null,"children":[
  {"name":"sda1","type":"part","tran":"usb","fstype":null,"mountpoint":null},
  {"name":"sda2","type":"part","tran":"usb","fstype":"ext4","mountpoint":"$FAKE_HOST/media/usbdisk","fssize":"1966000000000","fsavail":"492000000000"}]},
 {"name":"sdb","type":"disk","tran":"usb","fstype":"exfat","mountpoint":"$FAKE_HOST/media/stick","fssize":"64000000000","fsavail":"60000000000"}
]}
J
F
chmod +x "$FAKE_HOSTBIN/lsblk"
mkdir -p "$FAKE_HOST/media/usbdisk" "$FAKE_HOST/media/stick"
# shellcheck disable=SC2016 # $FAKE_HOST in the expected text is replaced on the next line
exp='{"store": null, "disks": [{"mount": "$FAKE_HOST/media/usbdisk", "bus": "usb", "fstype": "ext4", "size": 1966000000000, "free": 492000000000, "usable": true, "reason": ""}, {"mount": "$FAKE_HOST/media/stick", "bus": "usb", "fstype": "exfat", "size": 64000000000, "free": 60000000000, "usable": false, "reason": "exfat cannot hold symlinks and permissions; use ext4, xfs or btrfs"}], "models": []}'
exp=${exp//\$FAKE_HOST/$FAKE_HOST}
same "$(s storage me@dgx --json)" "$exp"; ok $? "storage lists the mounted disks other than the root device, and says which a model store can use"
# storage --set: the folder is made on a usable disk and marked, then remembered on the host; --unset forgets it, but not
# while a model's weights are linked into it.
cfg=$FAKE_HOST/home/.local/share/startdgx/store.json store=$FAKE_HOST/media/usbdisk/startdgx-models
out=$(s storage me@dgx --set "$FAKE_HOST/media/stick/models" 2>&1); ok $((!$?)) "storage --set refuses a disk whose filesystem can't hold symlinks"
same "$out" "Error: $FAKE_HOST/media/stick: exfat cannot hold symlinks and permissions; use ext4, xfs or btrfs"; ok $? "and says why"
out=$(s storage me@dgx --set "$FAKE_HOST/home/models" 2>&1); ok $((!$?)) "storage --set refuses a folder that is on the root disk"
same "$out" "Error: $FAKE_HOST/home/models isn't on an external disk; the root disk is where the models already are"; ok $? "and says so"
out=$(s storage me@dgx --set "$FAKE_HOST/media/usbdisk/../stick/x" 2>&1); ok $((!$?)) "storage --set refuses a path that climbs out of its disk"
same "$out" "Error: Give the store as an absolute path without .. or a trailing slash"; ok $? "and says what it wants"
[ ! -e "$cfg" ] && none_of "$FAKE_HOST/media/stick/models" "$FAKE_HOST/home/models"; ok $? "a refused --set changes nothing"
s storage me@dgx --set "$store" >/dev/null; ok $? "storage --set takes a folder on a usable disk"
present "$store/.startdgx-store" && grep -q "$store" "$cfg"; ok $? "and marks the folder and remembers it on the host"
s storage me@dgx --json | grep -q '"store": {"path": "'"$store"'", "present": true}'; ok $? "storage then names the store, present"
rm "$store/.startdgx-store"
s storage me@dgx --json | grep -q '"present": false'; ok $? "a store whose marker is gone (the disk isn't mounted) is not present"
touch "$store/.startdgx-store"
ed=$FAKE_HOST/home/.local/share/omarchy/agent-local; mkdir -p "$ed/blobs/sha256"; : >"$store/w"; ln -s "$store/w" "$ed/blobs/sha256/w"
s storage me@dgx --unset >/dev/null 2>&1; ok $((!$?)) "storage --unset refuses while a model's weights are linked into the store"
present "$cfg"; ok $? "and keeps the setting"
mkdir -p "$FAKE_HOST/media/usbdisk/other"
out=$(s storage me@dgx --set "$FAKE_HOST/media/usbdisk/other" 2>&1); ok $((!$?)) "storage --set refuses to switch stores while weights are linked into the current one"
same "$out" "Error: 1 model file(s) are on the current store, $store; move those models back first"; ok $? "and says which"
grep -q "$store" "$cfg" && [ ! -e "$FAKE_HOST/media/usbdisk/other/.startdgx-store" ]; ok $? "and changes nothing"
s storage me@dgx --set "$store" >/dev/null; ok $? "storage --set of the store already in use is not a switch"
rm "$ed/blobs/sha256/w"
s storage me@dgx --unset >/dev/null; ok $? "storage --unset forgets the store"
[ ! -e "$cfg" ] && present "$store/w"; ok $? "and leaves the disk's contents alone"
# move --to usb: the model's weights go to the store and the model's folder becomes a link to them, which the container's
# bind mount follows (a link to each file would dangle inside it). The engine's blobs link to the store's files too, so a
# later use finds them. Only a model that isn't running, and only once the copy is verified.
ed=$FAKE_HOST/home/.local/share/omarchy/agent-local store=$FAKE_HOST/media/usbdisk/startdgx-models
rm -rf "$ed"; mkdir -p "$ed/blobs/sha256" "$ed/models/big/fs1/target" "$ed/models/big/fs1.rank0" "$ed/models/frag/fs1"
head -c 3000 /dev/urandom >"$ed/blobs/sha256/aaa"; head -c 500 /dev/urandom >"$ed/blobs/sha256/bbb"; head -c 70 /dev/urandom >"$ed/blobs/sha256/ccc"
ln "$ed/blobs/sha256/aaa" "$ed/models/big/fs1/target/w1"; ln "$ed/blobs/sha256/bbb" "$ed/models/big/fs1/tok"; ln "$ed/blobs/sha256/ccc" "$ed/models/frag/fs1/w"
echo state >"$ed/models/big/fs1.rank0/s"; cp "$ed/blobs/sha256/aaa" "$tmp/aaa"; cp "$ed/blobs/sha256/bbb" "$tmp/bbb"
rm -f "$cfg"
out=$(s move me@dgx big --to usb 2>&1); ok $((!$?)) "move refuses without a model store"
same "$out" "Error: No model store is set; set one with: startdgx storage me@dgx --set PATH"; ok $? "and says how to set one"
s storage me@dgx --set "$store" >/dev/null
out=$(s move me@dgx nope --to usb 2>&1); ok $((!$?)) "move refuses a model that isn't set up"
same "$out" "Error: nope isn't set up"; ok $? "and says so"
 echo active >"$FAKE_HOST/running-omarchy-agent-local-model-big.service"
out=$(s move me@dgx big --to usb 2>&1); ok $((!$?)) "move refuses a model that is running"
same "$out" "Error: big is running; stop it first"; ok $? "and says to stop it"
echo activating >"$FAKE_HOST/running-omarchy-agent-local-model-big.service"
s move me@dgx big --to usb >/dev/null 2>&1; ok $((!$?)) "move refuses a model that is loading too"
rm "$FAKE_HOST/running-omarchy-agent-local-model-big.service"
rm "$store/.startdgx-store"
out=$(s move me@dgx big --to usb 2>&1); ok $((!$?)) "move refuses when the store's disk isn't mounted"
same "$out" "Error: The model store $store isn't mounted"; ok $? "and says so"
touch "$store/.startdgx-store"
mkdir -p "$store/frag"; chmod 555 "$store/frag"
s move me@dgx frag --to usb >/dev/null 2>&1; ok $((!$?)) "a move whose copy fails is an error"
[ -d "$ed/models/frag/fs1" ] && [ ! -L "$ed/models/frag/fs1" ] && present "$ed/blobs/sha256/ccc"; ok $? "and leaves the model as it was"
chmod 755 "$store/frag"
out=$(s move me@dgx big --to usb 2>&1); ok $? "move --to usb moves a stopped model"
same "$out" "big: on the store (3.4 KiB)"; ok $? "and says how much"
[ -L "$ed/models/big/fs1" ] && same "$(readlink "$ed/models/big/fs1")" "$store/big/fs1"; ok $? "the model's folder is now a link to the store"
cmp -s "$store/big/fs1/target/w1" "$tmp/aaa" && cmp -s "$store/big/fs1/tok" "$tmp/bbb"; ok $? "the store holds the weights, byte for byte"
[ -L "$ed/blobs/sha256/aaa" ] && cmp -s "$ed/blobs/sha256/aaa" "$tmp/aaa"; ok $? "the engine's blob links to the store's copy"
[ -d "$ed/models/big/fs1.rank0" ] && [ ! -L "$ed/models/big/fs1.rank0" ] && present "$ed/models/big/fs1.rank0/s"; ok $? "the model's state stays where it was"
same "$(s move me@dgx big --to usb)" "big: already on the store"; ok $? "moving a model that is on the store again changes nothing"
# move --to nvme: the reverse. The weights come back as the engine lays them out (a blob, with the model's file hard-linked
# to it); the store's copy stays, so the model is on both and moving it to the store again is only a check and a link.
rm "$store/.startdgx-store"
out=$(s move me@dgx big --to nvme 2>&1); ok $((!$?)) "move --to nvme refuses when the store's disk isn't mounted"
touch "$store/.startdgx-store"
out=$(s move me@dgx big --to nvme 2>&1); ok $? "move --to nvme brings a model back"
same "$out" "big: on the internal disk (3.4 KiB)"; ok $? "and says how much"
[ -d "$ed/models/big/fs1" ] && [ ! -L "$ed/models/big/fs1" ] && cmp -s "$ed/models/big/fs1/target/w1" "$tmp/aaa" && cmp -s "$ed/models/big/fs1/tok" "$tmp/bbb"; ok $? "the model's folder holds the weights again, byte for byte"
same "$(stat -c '%F %h' "$ed/blobs/sha256/aaa")" "regular file 2"; ok $? "each linked to the engine's blob as before"
cmp -s "$store/big/fs1/target/w1" "$tmp/aaa"; ok $? "the store keeps its copy"
same "$(s move me@dgx big --to nvme)" "big: already on the internal disk"; ok $? "moving a model that is on the internal disk again changes nothing"
out=$(s move me@dgx big --to usb 2>&1); ok $? "a model on both goes back to the store"
[ -L "$ed/models/big/fs1" ] && cmp -s "$ed/blobs/sha256/aaa" "$tmp/aaa" && [ -L "$ed/blobs/sha256/aaa" ]; ok $? "by link again, with the store's copy checked"
# storage lists where each model's weights are: on the internal disk, on the store, on both, or on a store that isn't mounted.
loc() { s storage me@dgx --json | python3 -c 'import json,sys; print(" ".join(f"{m['"'"'id'"'"']}={m['"'"'location'"'"']}:{m['"'"'bytes'"'"']}" for m in json.load(sys.stdin)["models"]))'; }
same "$(loc)" "big=usb:3500 frag=nvme:70"; ok $? "storage lists each model with where its weights are, and how big"
s move me@dgx big --to nvme >/dev/null; same "$(loc)" "big=both:3500 frag=nvme:70"; ok $? "a model on both disks is both"
s move me@dgx big --to usb >/dev/null; rm "$store/.startdgx-store"; same "$(loc)" "big=usb-missing:None frag=nvme:70"; ok $? "a model whose store isn't mounted is usb-missing, its size unknown"
touch "$store/.startdgx-store"
# delete also removes the model's folder on the store, which the engine doesn't know about.
s delete me@dgx big >/dev/null; ok $? "delete removes a model"
rm -rf "$ed/models/big" "$ed/blobs/sha256/aaa" "$ed/blobs/sha256/bbb"   # the engine's remove does these; the fake one doesn't
[ ! -e "$store/big" ] && present "$store/.startdgx-store"; ok $? "and its copy on the store, not the store"
# The cases a move can be left in: a crash between its steps, a store that is unmounted, and what depends on the store.
mkdir -p "$ed/models/crashy/fs1.moving" "$ed/models/c2/fs1.returning" "$store/c2/fs1"
echo old >"$ed/models/crashy/fs1.moving/w"; echo new >"$ed/models/c2/fs1.returning/w"; echo new >"$store/c2/fs1/w"
s move me@dgx crashy --to usb >/dev/null; ok $? "a move after a crash between its rename and its link finds the model's files again"
[ -L "$ed/models/crashy/fs1" ] && same "$(cat "$store/crashy/fs1/w")" old && [ ! -e "$ed/models/crashy/fs1.moving" ]; ok $? "and finishes the move"
mkdir -p "$ed/models/crashy/fs1.moving"; echo stale >"$ed/models/crashy/fs1.moving/w"
s move me@dgx crashy --to usb >/dev/null; [ ! -e "$ed/models/crashy/fs1.moving" ] && same "$(cat "$store/crashy/fs1/w")" old; ok $? "a leftover copy beside a finished move is deleted, the store's copy kept"
s move me@dgx c2 --to nvme >/dev/null; ok $? "a move back after a crash between its two last steps finds the new folder"
[ -d "$ed/models/c2/fs1" ] && [ ! -L "$ed/models/c2/fs1" ] && same "$(cat "$ed/models/c2/fs1/w")" new && [ ! -e "$ed/models/c2/fs1.returning" ]; ok $? "and puts it in place"
mkdir -p "$ed/models/zz"; ln -s "$store/zz" "$ed/models/zz/fs1"; mkdir -p "$store/zz"
out=$(s storage me@dgx --unset 2>&1); ok $((!$?)) "storage --unset refuses while a model's folder links into the store, blobs or not"
rm "$ed/models/zz/fs1"
mkdir -p "$ed/models/st" "$store/st/fs1"; ln -s "$store/st/fs1" "$ed/models/st/fs1"
rm "$store/.startdgx-store"
out=$(s start me@dgx st 2>&1); ok $((!$?)) "start refuses a model whose weights are on a store that isn't mounted"
same "$out" "Error: st's weights are on the model store, whose disk isn't mounted"; ok $? "and says so"
out=$(s delete me@dgx frag 2>&1); ok $? "delete with the store unmounted still removes the model"
echo "$out" | grep -q "^The model store isn't mounted; what it holds of frag stays there"; ok $? "and says what stays on the store"
touch "$store/.startdgx-store"
s start me@dgx st >/dev/null 2>&1; ok $? "start goes ahead once the store is mounted"
rm -rf "$ed/models/st" "$store/st" "$ed/models/zz" "$ed/models/crashy" "$ed/models/c2" "$store/zz" "$store/crashy" "$store/c2"
# A model that shares a blob with another frees less than it moves: the move says so, and the second one frees the rest.
mkdir -p "$ed/models/sh1/fs1" "$ed/models/sh2/fs1"
head -c 100 /dev/urandom >"$ed/blobs/sha256/own1"; head -c 40 /dev/urandom >"$ed/blobs/sha256/shared"
ln "$ed/blobs/sha256/own1" "$ed/models/sh1/fs1/w"; ln "$ed/blobs/sha256/shared" "$ed/models/sh1/fs1/tok"; ln "$ed/blobs/sha256/shared" "$ed/models/sh2/fs1/tok"
same "$(s move me@dgx sh1 --to usb)" "sh1: on the store (140 B), freeing 100 B on the internal disk; 40 B is shared with another model and stays there"; ok $? "move says how much a shared blob keeps on the internal disk"
same "$(s move me@dgx sh2 --to usb)" "sh2: on the store (40 B)"; ok $? "and the model that shares it frees it"
same "$(stat -c %F "$ed/blobs/sha256/shared")" "symbolic link"; ok $? "whose blob then links to the store"
rm -rf "$ed/models/sh1" "$ed/models/sh2" "$store/sh1" "$store/sh2" "$ed/blobs/sha256/own1" "$ed/blobs/sha256/shared"
# startdgx stopped (a shell restart kills the panel's processes) takes its ssh with it.
for sig in TERM INT HUP; do
  # startdgx itself in the background (a function there would be a subshell, which the signal wouldn't pass through).
  rm -f "$FAKE_HOST.ssh-pid"; "$here/bin/startdgx" start me@dgx hang-load >/dev/null 2>&1 & cli_pid=$!
  for _ in $(seq 50); do [ -s "$FAKE_HOST.ssh-pid" ] && break; sleep 0.1; done
  kill -"$sig" "$cli_pid"; wait "$cli_pid"; code=$?
  ssh_pid=$(cat "$FAKE_HOST.ssh-pid" 2>/dev/null); sleep 0.3
  [ -n "$ssh_pid" ] && ! kill -0 "$ssh_pid" 2>/dev/null && [ "$code" -ne 0 ]; ok $? "SIG$sig to startdgx ends its ssh too"
  [ -z "$ssh_pid" ] || kill "$ssh_pid" 2>/dev/null
done
out=$(s use --detach me@dgx q-detach); ok $? "use --detach succeeds"
same "$out" "Setting up q-detach in the background; follow it with: journalctl"; ok $? "use --detach prints a single line"
out=$(s use --detach me@dgx q-detach); ok $? "a second use --detach of the same model succeeds"
same "$out" "q-detach is already being set up; follow it with: journalctl"; ok $? "and says, in one line, that it's already being set up"
s use me@dgx q-plain >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai use q-plain$'; ok $? "use without --detach waits for the setup"
s logs me@dgx q-detach >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai logs q-detach$'; ok $? "logs shows a model's logs from the engine"
s logs me@dgx >/dev/null; tail -1 "$FAKE_LOG" | grep -q 'omarchy-local-ai logs$'; ok $? "logs without a model shows the last one started"
out=$(s logs me@dgx ctl | od -An -c | tr -s ' \n' ' '); ok $? "logs passes on output with terminal controls in it, and output that isn't UTF-8"
same "$out" " a ] 5 2 ; c ; Z X Z p b A = = b c \t d \n 357 277 275 e \n "; ok $? "with the controls taken out (C0 and C1, but newline and tab), and bad bytes shown as such"
out=$(s logs me@dgx ctlerr 2>&1 | od -An -c | tr -s ' \n' ' '); same "$out" " E r r o r : b a d [ 2 J t h i n g \n "; ok $? "and an error line from the host is cleaned too"
# launch, against a fake terminal launcher that records how many arguments it got, then each one.
same "$(launched install me@spark)" "$(printf '1\n%s\n' "$cli install me@spark")"; ok $? "launch install opens a terminal running startdgx install"
same "$(launched install me@spark --replace-engine)" "$(printf '1\n%s\n' "$cli install me@spark --replace-engine")"; ok $? "launch install --replace-engine passes it on"
same "$(launched uninstall me@spark)" "$(printf '1\n%s\n' "$cli uninstall me@spark")"; ok $? "launch uninstall opens a terminal running startdgx uninstall"
same "$(launched uninstall me@spark --delete-recipes)" "$(printf '1\n%s\n' "$cli uninstall me@spark --delete-recipes")"; ok $? "launch uninstall passes on --delete-recipes"
same "$(launched uninstall me@spark --delete-models --remove-packages)" "$(printf '1\n%s\n' "$cli uninstall me@spark --delete-models --remove-packages")"; ok $? "launch uninstall passes on --delete-models and --remove-packages"
same "$(launched logs me@dgx q1)" "$(printf '1\n%s\n' "$cli logs me@dgx q1")"; ok $? "launch logs opens a terminal on a model's logs"
same "$(launched logs me@dgx)" "$(printf '1\n%s\n' "$cli logs me@dgx")"; ok $? "launch logs without a model shows the last one started"
for refused in "delete me@dgx q1" "start me@dgx q1" "install me@spark q1" "uninstall me@spark q1" "uninstall me@spark --replace-engine" \
               "logs me@dgx q1 --replace-engine" "install me@spark --delete-models" "logs me@dgx --remove-packages" "install me@spark --delete-recipes"; do
  read -ra words <<<"$refused"; : >"$FAKE_LAUNCH"; s launch "${words[@]}" >/dev/null 2>&1; ok $((!$?)) "launch refuses: $refused"
  same "$(cat "$FAKE_LAUNCH")" ""; ok $? "and opens no terminal: $refused"
done
# shellcheck disable=SC2016 # the shell in these names is meant to stay unexpanded
for host in 'me@x;reboot' '$(reboot)' '-oProxyCommand=x' 'me@x:y' 'me@x y' "me@x'y" 'me@x`id`'; do
  : >"$FAKE_LAUNCH"; s launch install "$host" >/dev/null 2>&1; ok $((!$?)) "launch refuses the host $host"
  same "$(cat "$FAKE_LAUNCH")" ""; ok $? "and opens no terminal for it"
done
# shellcheck disable=SC2016 # as above
for model in 'q1;reboot' '$(reboot)' '-q1' 'q1 x' 'q1&' "q'1"; do
  : >"$FAKE_LAUNCH"; s launch logs me@dgx "$model" >/dev/null 2>&1; ok $((!$?)) "launch refuses the model $model"
  same "$(cat "$FAKE_LAUNCH")" ""; ok $? "and opens no terminal for it"
done
mkdir -p "$tmp/empty"; out=$(PATH=$tmp/empty s launch install me@spark 2>&1); ok $((!$?)) "launch fails without the Omarchy terminal launcher"
echo "$out" | grep -q '^Error: '; ok $? "and says so in one line"
s use --help | tr -s ' \n' ' ' | grep -q 'default: 3600, or 120 with --detach'; ok $? "use --detach waits only for the setup to start"
s forget me@dgx >/dev/null; s hosts --json | grep -q me@dgx; ok $((!$?)) "forget drops the host"
# Adds and forgets run at once (the panel's forget doesn't wait behind an add): none may lose another's change.
for i in $(seq 1 12); do s add "me@par$i" >/dev/null & done; s forget me@nothing >/dev/null 2>&1 & wait
same "$(s hosts | grep -c '^me@par')" 12; ok $? "adds at the same time all land in hosts.json"
for i in $(seq 1 12); do s forget "me@par$i" >/dev/null & done; wait
same "$(s hosts | grep -c '^me@par')" 0; ok $? "and so do forgets"
s engine | grep -Eq '^https://github.com/bmaltais/omarchy-local-ai v[0-9]+\.[0-9]+\.[0-9]+-dgx\.[0-9]+$'; ok $? "engine prints the pinned repo and tag"
s engine --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["repo"].startswith("https://") and "-dgx." in d["tag"]))'; ok $? "engine --json gives repo and tag"
s engine --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["comfyui_repo"].startswith("https://") and d["comfyui_tag"].startswith("v")))'; ok $? "and the dgx-comfyui release it pins"

# install, against the fake host
fresh_host "gpu=AMD Radeon" dgx_name=
out=$(s install me@pc --engine-path "$engine" 2>&1); ok $((!$?)) "install refuses a host that isn't a DGX Spark"
echo "$out" | grep -q "isn't a DGX Spark"; ok $? "install says why it refused"
none_of "$FAKE_HOST/root-call" "$FAKE_HOST/rsync.log"; ok $? "a refused install changes nothing"

fresh_host 'user=me;x'; s install --dry-run me@spark --engine-path "$engine" 2>&1 | grep -q 'unexpected user'; ok $? "install refuses a host that reports an odd user"
fresh_host podman=no; : >"$FAKE_LOG"
out=$(s install --dry-run me@spark --engine-path "$engine"); ok $? "install --dry-run succeeds"
none_of "$FAKE_HOST/root-call" "$FAKE_HOST/rsync.log" "$FAKE_MANIFEST" \
  && ! grep -q me@spark "$XDG_CONFIG_HOME/startdgx/hosts.json" && ! grep -q 'mkdir' "$FAKE_LOG"; ok $? "install --dry-run writes nothing"
echo "$out" | grep -q 'install podman' && echo "$out" | grep -q 'enable linger for me' \
  && echo "$out" | grep -q '/etc/security/limits.d/99-rdma-memlock.conf' \
  && echo "$out" | grep -q 'link /usr/local/bin/omarchy-models -> /home/me/.local/share/omarchy-local-ai/omarchy-local-ai' && ! echo "$out" | grep -q 'install rsync'; ok $? "install --dry-run lists what it would change"

# m 'python condition': checks the fake host's manifest; item(kind, path or name) is one of its items.
m() {
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); its={(i['kind'], i.get('path') or i.get('name')): i for i in d['items']}
item=lambda k, n: its[(k, n)]
sys.exit(not ($1))" "$FAKE_MANIFEST"
}
limits=/etc/security/limits.d/99-rdma-memlock.conf entry=/home/me/.local/share/omarchy-local-ai/omarchy-local-ai
fresh_host linger=yes podman=no podman_major= link_kind=symlink link_target=/opt/old/agent
after linger=yes podman_major=4 "file:$limits=abc123 engine" link_kind=symlink "link_target=$entry" engine=e1
s install me@spark --engine-path "$engine" >/dev/null; ok $? "install succeeds on a Spark"
grep -qx -- -t "$FAKE_HOST/root-call"; ok $? "the root script runs with a terminal, for sudo's password prompt"
out=$(FAKE_ROOT_ESC=1 s install me@spark --engine-path "$engine" 2>&1); echo "$out" | grep -q 'root]52;c;ZXZpbA==says' && ! echo "$out" | grep -q $'\033'
ok $? "what the root script prints reaches this terminal without its terminal controls"
grep -q engine-host-setup "$FAKE_HOST/root-call" && grep -q engine-cdi-compat "$FAKE_HOST/root-call" \
  && grep -q "ln -sf \"\$2\" /usr/local/bin/omarchy-models" "$FAKE_HOST/root-call"; ok $? "the root script is the engine's own HOST_SETUP and MACHINE_SETUP_TAIL"
tail -1 "$FAKE_HOST/root-call" | grep -q "startdgx-install me $entry\$"; ok $? "the root script gets the user and the engine path"
grep -q -- "-a --delete .*$engine/ me@spark:.local/share/omarchy-local-ai/" "$FAKE_HOST/rsync.log"; ok $? "install copies the engine with rsync"
m 'd["schema_version"] == 1 and d["installed_at"]'; ok $? "the manifest has a schema version and install time"
m 'not item("linger", "me")["created_by_us"] and item("linger", "me")["previous"] == {"linger": "yes"}'; ok $? "linger that was already on isn't marked ours"
m 'item("package", "podman")["created_by_us"] and not item("package", "rsync")["created_by_us"]'; ok $? "only the packages that were missing are marked ours"
m 'item("file", "'$limits'")["created_by_us"] and item("file", "'$limits'")["previous"]["exists"] is False'; ok $? "a root file the install created is marked ours"
m 'not item("file", "/etc/cdi/nvidia.yaml")["created_by_us"]'; ok $? "an unchanged root file isn't marked ours"
link=/usr/local/bin/omarchy-models
m 'item("symlink", "'$link'")["previous"]["target"] == "/opt/old/agent" and item("symlink", "'$link'")["changed_by_us"] and not item("symlink", "'$link'")["created_by_us"]'
ok $? "a re-pointed agent link keeps its previous target, and is marked changed, not created"
m 'item("engine", "/home/me/.local/share/omarchy-local-ai")["created_by_us"]'; ok $? "the engine copy is marked ours"
grep -q '"me@spark"' "$XDG_CONFIG_HOME/startdgx/hosts.json"; ok $? "install adds the host"

items() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps([d["installed_at"], d["pre_state"], d["items"]], sort_keys=True))' "$FAKE_MANIFEST"; }
first=$(items)
s install me@spark --engine-path "$engine" >/dev/null; ok $? "a second install succeeds"
same "$(items)" "$first"; ok $? "a second install keeps the manifest's items, pre-state and install time"

fresh_host
after linger=yes "file:$limits=abc123 engine"
FAKE_ROOT_FAIL=1 s install me@spark --engine-path "$engine" >/dev/null 2>&1; ok $((!$?)) "install fails when the root script fails"
m 'item("linger", "me")["previous"] == {"linger": "no"} and item("linger", "me")["created_by_us"]'; ok $? "a failed install records what was there before and what its root script changed"
s install me@spark --engine-path "$engine" >/dev/null; m 'item("linger", "me")["previous"] == {"linger": "no"} and item("linger", "me")["created_by_us"]'; ok $? "a rerun after a failure keeps both"
fresh_host; after linger=yes
FAKE_RSYNC_FAIL=1 s install me@spark --engine-path "$engine" >/dev/null 2>&1; ok $((!$?)) "install fails when copying the engine fails"
m 'item("linger", "me")["created_by_us"]'; ok $? "a failed copy still records what the root script changed"

# The tailscale operator: without it tailscale serve refuses the user the engine shares as. The install sets it when the host
# runs tailscale and records what it was; uninstall puts that back only while it is still ours.
fresh_host operator=; after operator=me
out=$(s install --dry-run me@spark --engine-path "$engine"); echo "$out" | grep -q 'set the tailscale operator to me'; ok $? "install --dry-run lists setting the tailscale operator"
s install me@spark --engine-path "$engine" >/dev/null
# shellcheck disable=SC2016 # the $1 is the root script's, meant to stay unexpanded
grep -q 'tailscale set --operator="\$1"' "$FAKE_HOST/root-call"; ok $? "the root script sets the tailscale operator to the user"
m 'item("operator", "tailscale")["created_by_us"] and item("operator", "tailscale")["previous"] == {"operator": ""}'; ok $? "an operator that was unset is marked ours"
fresh_host operator=bob; after operator=me
out=$(s install --dry-run me@spark --engine-path "$engine"); echo "$out" | grep -q 'set the tailscale operator to me (now bob)'; ok $? "the plan says whose operator it replaces"
s install me@spark --engine-path "$engine" >/dev/null
m 'item("operator", "tailscale")["changed_by_us"] and item("operator", "tailscale")["previous"] == {"operator": "bob"}'; ok $? "another user's operator is recorded and marked changed"
fresh_host operator=me; after operator=me
out=$(s install --dry-run me@spark --engine-path "$engine"); ! echo "$out" | grep -q operator; ok $? "an operator that is already the user needs no step"
s install me@spark --engine-path "$engine" >/dev/null
! grep -q 'tailscale set' "$FAKE_HOST/root-call" && m 'not item("operator", "tailscale")["created_by_us"] and not item("operator", "tailscale")["changed_by_us"]'; ok $? "and is not marked ours"
fresh_host; s install me@spark --engine-path "$engine" >/dev/null
! grep -q 'tailscale' "$FAKE_HOST/root-call" && m '("operator", "tailscale") not in its'; ok $? "a host without tailscale gets no operator step and no item"
fresh_host operator='?'; after operator=me
s install me@spark --engine-path "$engine" >/dev/null
grep -q 'tailscale set --operator' "$FAKE_HOST/root-call" && m '("operator", "tailscale") not in its'; ok $? "an operator the user can't read is set but not recorded, so uninstall leaves it"

cdi=/etc/cdi/nvidia.yaml compat=/usr/local/sbin/nvidia-cdi-podman-compat bk=$FAKE_HOST/home/.local/share/startdgx/backup
fresh_host; put $cdi 'cdiVersion: 0.6.0'; put $compat '#!/bin/sh'; put /etc/other 'not ours'
spark "file:$cdi=$(sha $cdi) other" "file:$compat=$(sha $compat) other" >"$FAKE_HOST/probe"; : >"$FAKE_LOG"
s install me@spark --engine-path "$engine" >/dev/null
cmp -s "$FAKE_HOST/root$cdi" "$bk/etc_cdi_nvidia.yaml" && cmp -s "$FAKE_HOST/root$compat" "$bk/usr_local_sbin_nvidia-cdi-podman-compat" \
  && same "$(ls "$bk")" "$(printf '%s\n' etc_cdi_nvidia.yaml usr_local_sbin_nvidia-cdi-podman-compat)"; ok $? "install backs up the root files that were there before, and only those"
m 'item("file", "'$cdi'")["previous"]["backup"] == "/home/me/.local/share/startdgx/backup/etc_cdi_nvidia.yaml" and not item("file", "'$cdi'")["created_by_us"]'
ok $? "a root file that was there before is recorded with its backup, and isn't marked ours"
fresh_host "file:$cdi=$(printf '%064d' 1) other" "file:$limits=$(printf '%064d' 2) engine"
after "file:$cdi=$(printf '%064d' 3) engine" "file:$limits=$(printf '%064d' 2) engine"
s install me@spark --engine-path "$engine" >/dev/null
m 'not item("file", "'$cdi'")["created_by_us"] and item("file", "'$cdi'")["changed_by_us"] and not item("file", "'$limits'")["changed_by_us"]'
ok $? "a root file that was there before and that the install changed is marked changed, not created"
fresh_host; put $cdi 'cdiVersion: 0.6.0'; spark "file:$cdi=$(sha $cdi) other" >"$FAKE_HOST/probe"; s install me@spark --engine-path "$engine" >/dev/null
put $cdi 'changed since'; s install me@spark --engine-path "$engine" >/dev/null
same "$(cat "$bk/etc_cdi_nvidia.yaml")" 'cdiVersion: 0.6.0'; ok $? "a second install keeps the first backup"
first_line() { grep -n -m1 -e "$1" "$FAKE_LOG" | cut -d: -f1; }
earlier() { [ -n "$1" ] && [ -n "$2" ] && [ "$1" -lt "$2" ]; }
earlier "$(first_line startdgx-backup)" "$(first_line '^sudo bash -c')"; ok $? "the backup is taken before the root script runs"

# An engine that was there before startdgx: install replaces it only when told to, keeping a copy.
old_engine=$FAKE_HOST/home/.local/share/omarchy-local-ai
engine_there() { fresh_host; mkdir -p "$old_engine"; echo "old engine" >"$old_engine/agent_local.py"
  spark "engine=$(sha256sum <"$old_engine/agent_local.py" | cut -c1-64)" >"$FAKE_HOST/probe"; after "engine=$(printf '%064d' 9)"; : >"$FAKE_LOG"; }
engine_there
out=$(s install me@spark --engine-path "$engine" 2>&1); ok $((!$?)) "install refuses to overwrite an engine it didn't install"
echo "$out" | grep -q 'omarchy-local-ai' && echo "$out" | grep -q -- '--replace-engine'; ok $? "it says why, and how to replace it"
none_of "$FAKE_HOST/root-call" "$FAKE_HOST/rsync.log" "$FAKE_MANIFEST" "$bk"; ok $? "a refused replacement changes nothing"
out=$(s install --dry-run me@spark --engine-path "$engine" 2>&1); ok $((!$?)) "install --dry-run refuses it too"
echo "$out" | grep -q -- '--replace-engine'; ok $? "and says so"
out=$(s install --dry-run --replace-engine me@spark --engine-path "$engine"); echo "$out" | grep -q "back up the engine"
ok $? "install --dry-run --replace-engine says it backs the engine up"
s install --replace-engine me@spark --engine-path "$engine" >/dev/null; ok $? "install --replace-engine succeeds"
same "$(cat "$bk/engine/agent_local.py" 2>/dev/null)" "old engine"; ok $? "it backs the old engine up first"
m 'item("engine", "/home/me/.local/share/omarchy-local-ai")["previous"]["backup"] == "/home/me/.local/share/startdgx/backup/engine" and item("engine", "/home/me/.local/share/omarchy-local-ai")["changed_by_us"] and not item("engine", "/home/me/.local/share/omarchy-local-ai")["created_by_us"]'
ok $? "the manifest records the backup, and the engine as changed, not created"
echo "newer" >"$old_engine/agent_local.py"; s install me@spark --engine-path "$engine" >/dev/null; ok $? "a second install needs no --replace-engine"
same "$(cat "$bk/engine/agent_local.py")" "old engine"; ok $? "and keeps the first backup"

# Without --engine-path, the pinned tag is cloned here (a fake git, on this test's PATH only, copies $engine).
mkdir -p "$tmp/fakegit"
cat >"$tmp/fakegit/git" <<F
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"\$FAKE_HOST/git.log"; cp -r "$engine" "\${*: -1}"
F
chmod +x "$tmp/fakegit/git"; fresh_host
tag=$(s engine --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag"])')
PATH=$tmp/fakegit:$PATH s install me@spark >/dev/null; ok $? "install clones the pinned engine by default"
grep -q -- "clone -q --depth 1 --branch $tag -- https://github.com/bmaltais/omarchy-local-ai " "$FAKE_HOST/git.log"; ok $? "the clone is shallow, of the pinned tag"
m 'd["engine"]["tag"] == "'"$tag"'" and d["engine"]["repo"] == "https://github.com/bmaltais/omarchy-local-ai"'; ok $? "the manifest records the engine's repo and tag"
grep -q engine-host-setup "$FAKE_HOST/root-call"; ok $? "the root script comes from the cloned engine"

# uninstall, against the fake host
fresh_host; : >"$FAKE_LOG"
out=$(s uninstall me@spark 2>&1); ok $((!$?)) "uninstall refuses a host without an install manifest"
echo "$out" | grep -q 'No install manifest' && echo "$out" | grep -q 'startdgx install'; ok $? "uninstall says the manifest is missing"
same "$(wc -l <"$FAKE_LOG")" 1 && none_of "$FAKE_HOST/root-call" "$FAKE_HOST/calls"; ok $? "uninstall without a manifest only reads it"

# installed [probe overrides]: a host startdgx installed, with $before_root in the fake root before it, where the
# engine's root script enabled linger, wrote the limits file and the agent link, and ran $engine_root (with
# ${changed[@]} on top of the probe after it), and where the engine then set up two models on one image, shared
# one, and left 1 MiB of weights.
h=$FAKE_HOST/home q=$FAKE_HOST/home/.config/containers/systemd
fentry=$h/.local/share/omarchy-local-ai/omarchy-local-ai
img=ghcr.io/omacom/tensorfold@sha256:$(printf '%064d' 7)
rdma='# RDMA between paired DGX Sparks registers large buffers as locked memory.'
before_root='' engine_root='' changed=() install_flags=()
installed() {
  fresh_host "home=$h" "$@"; eval "$before_root"
  after "home=$h" "$@" linger=yes engine=e1 "${changed[@]}"
  cat >"$FAKE_HOST/engine-root" <<E
mkdir -p "\$root/etc/security/limits.d" "\$root/usr/local/bin"
printf '%s\\n' '$rdma' >"\$root$limits"
ln -sfn '$fentry' "\$root/usr/local/bin/omarchy-models"
$engine_root
E
  s install "${install_flags[@]}" me@spark --engine-path "$engine" >/dev/null || echo "installed: install failed" >&2
  mkdir -p "$q" "$h/.config/omarchy/agent-local" "$h/.config/omarchy/other" "$h/.local/state/omarchy/agent-local" \
    "$h/.local/share/omarchy/agent-local/models/q1" "$h/.config/systemd/user" "$FAKE_HOST/podman" "${fentry%/*}"
  cp "$tmp/engine-stub" "$fentry"; chmod +x "$fentry"
  for rid in q1 q2; do
    printf '# Generated by omarchy-models use; changes are overwritten.\n[Container]\nImage=%s\n' "$img" >"$q/omarchy-agent-local-model-$rid.container"
  done
  printf '[Quadlet]\nDefaultDependencies=false\n\n[Network]\nNetworkName=omarchy-agent-local\nInternal=true\n' >"$q/omarchy-agent-local.network"
  printf '[Container]\nImage=docker.io/library/mine\n' >"$q/mine.container"
  echo '{"recipes": ["q1"]}' >"$h/.config/omarchy/agent-local/shares.json"; echo k >"$h/.config/omarchy/agent-local/key"
  echo '{}' >"$h/.local/state/omarchy/agent-local/status.json"; : >"$h/.config/systemd/user/omarchy-agent-local-share.service"
  head -c 1048576 /dev/zero >"$h/.local/share/omarchy/agent-local/models/q1/blob"
  : >"$FAKE_HOST/podman/network"; : >"$FAKE_HOST/podman/secret"; : >"$FAKE_HOST/podman/image-${img//[\/:@]/_}"
  printf '{"Web": {"spark.ts.net:443": {"Handlers": {"/local-ai/q1": {"Proxy": "http://127.0.0.1:11430/q1"}, "/local-ai/models.json": {"Text": "{}"}, "/mine": {"Proxy": "http://127.0.0.1:8080"}}}}}' >"$FAKE_HOST/serve.json"
  : >"$FAKE_LOG"; rm -f "$FAKE_HOST/calls" "$FAKE_HOST/root-call"
}
tree() { (cd "$FAKE_HOST" && find . -path ./calls -prune -o -print | sort && find . -type f ! -name calls -exec md5sum {} + | sort); }
installed; before=$(tree)
out=$(s uninstall --dry-run me@spark); ok $? "uninstall --dry-run succeeds"
same "$(tree)" "$before" && none_of "$FAKE_HOST/root-call" && ! grep -qv -e 'status --json$' -e ' exists ' -e ' inspect ' "$FAKE_HOST/calls" \
  && grep -q '"me@spark"' "$XDG_CONFIG_HOME/startdgx/hosts.json"; ok $? "uninstall --dry-run writes nothing"
echo "$out" | grep -q 'share q1 --off' && echo "$out" | grep -q '/local-ai/models.json' && ! echo "$out" | grep -q '/mine' \
  && echo "$out" | grep -q 'omarchy-agent-local-model-q2.container' && ! echo "$out" | grep -q 'mine.container' \
  && [ "$(echo "$out" | grep -c "$img")" = 1 ] && echo "$out" | grep -q 'disable linger for me' \
  && echo "$out" | grep -q "keep .*1.0 MiB" && echo "$out" | grep -q 'omarchy models forget'; ok $? "uninstall --dry-run lists what it would change and keep"

uj() { s uninstall --dry-run --json "$@" me@spark | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ($cond))"; }
cond='sorted(d) == ["host", "kept", "manual", "models_bytes", "packages", "recipes", "steps"] and d["host"] == "me@spark" and d["recipes"] == 0 and d["models_bytes"] == 1048576 and d["packages"] == []'
uj; ok $? "uninstall --dry-run --json says the plan, the weights' size and the packages it could remove"
cond='any("share q1 --off" in step for step in d["steps"]) and any("1.0 MiB" in k for k in d["kept"]) and any("forget" in m for m in d["manual"])'
uj; ok $? "with the same steps, what it keeps and what is left for you, as the text plan"
cond='any("delete ~/.local/share/omarchy/agent-local" in step for step in d["steps"]) and not any("1.0 MiB" in k for k in d["kept"])'
uj --delete-models; ok $? "and with --delete-models, the weights go in the steps"
same "$(tree)" "$before" && none_of "$FAKE_HOST/root-call"; ok $? "uninstall --dry-run --json writes nothing"
mkdir -p "$FAKE_HOST/home/.local/share/startdgx"; printf '{"installs": [{"path": "/x/dgx-comfyui"}, {"path": "/y/dgx-comfyui"}]}\n' >"$FAKE_HOST/home/.local/share/startdgx/comfyui.json"
cond='any("2 ComfyUI install(s)" in k and "forget" in k for k in d["kept"]) and not any("comfyui" in step.lower() for step in d["steps"])'
uj; ok $? "uninstall says it keeps the ComfyUI installs startdgx manages, and removes nothing of theirs"
rm -f "$FAKE_HOST/home/.local/share/startdgx/comfyui.json"
# A Fugue helper startdgx installed: its binary and unit are ours, its key was there before.
fh=$FAKE_HOST/home; mkdir -p "$fh/.local/lib/fugue" "$fh/.config/fugue" "$fh/.config/systemd/user"; : >"$fh/.local/lib/fugue/fugue-helper-cuda"; : >"$fh/.config/systemd/user/fugue-helper.service"
echo mykey >"$fh/.config/fugue/helper.key"; echo mine >"$fh/.config/fugue/notes"
printf '{"schema": 1, "created_binary": true, "created_unit": true, "created_key": false, "created_dirs": []}\n' >"$fh/.local/share/startdgx/fugue-helper.json"
cond='any("Fugue helper" in step for step in d["steps"])'
uj; ok $? "uninstall --dry-run --json lists removing the Fugue helper startdgx installed"
s uninstall --dry-run me@spark | grep -q 'Fugue helper'; ok $? "and so does the text plan"
present "$fh/.local/lib/fugue/fugue-helper-cuda"; ok $? "(the dry run removed nothing)"
out=$(FAKE_ID='me;x' s uninstall --dry-run me@spark 2>&1); ok $((!$?)) "uninstall refuses a host that reports an odd user"
echo "$out" | grep -q 'unexpected user'; ok $? "and says so, before comparing it with the manifest's"
call() { grep -n -m1 -F -e "$1" "$FAKE_HOST/calls" | cut -d: -f1; }
out=$(s uninstall me@spark 2>&1); ok $? "uninstall succeeds"
earlier "$(call 'engine share q1 --off')" "$(call 'systemctl --user stop')" && earlier "$(call 'systemctl --user stop')" "$(call 'tailscale serve --yes')" \
  && earlier "$(call 'tailscale serve --yes')" "$(call 'podman network rm')" && earlier "$(call 'podman network rm')" "$(call 'podman image rm')"
ok $? "uninstall unshares, then stops the units, then removes routes, network and image"
python3 -c 'import json,sys; h=json.load(open(sys.argv[1]))["Web"]["spark.ts.net:443"]["Handlers"]; sys.exit(list(h) != ["/mine"])' "$FAKE_HOST/serve.json"
ok $? "uninstall removes only the /local-ai serve routes"
grep -q 'serve reset' "$FAKE_HOST/calls" "$FAKE_HOST/root-call" || grep -q 'prune' "$FAKE_HOST/calls" "$FAKE_HOST/root-call"; ok $((!$?)) "uninstall never resets serve or prunes images"
none_of "$q"/omarchy-agent-local* "$h/.config/omarchy/agent-local" "$h/.local/state/omarchy" "$h/.config/systemd/user/omarchy-agent-local-share.service" \
  "$h/.local/share/omarchy-local-ai" "$FAKE_HOST/podman/network" "$FAKE_HOST/podman/secret" "$FAKE_HOST/podman/image-${img//[\/:@]/_}"
ok $? "uninstall removes the engine, its quadlets, state, config, network, secret and image"
present "$q/mine.container" "$h/.config/omarchy/other"; ok $? "uninstall keeps what isn't the engine's"
[ -f "$h/.local/share/omarchy/agent-local/models/q1/blob" ] && echo "$out" | grep -q 'keep .*1.0 MiB'; ok $? "uninstall keeps the model weights by default and says how much"
echo "$out" | grep -q 'omarchy models forget' && echo "$out" | grep -q 'authorized_keys'
ok $? "uninstall says to forget the host on paired Omarchy machines, and that its authorized_keys entry stays"
s uninstall --help | grep -q 'kept by default'; ok $? "uninstall --help says the models are kept by default"
r=$FAKE_HOST/root
grep -q 'loginctl disable-linger me' "$FAKE_HOST/calls" && none_of "$r$limits" "$r$link"; ok $? "uninstall undoes as root what the install created"
grep -qx -- -t "$FAKE_HOST/root-call" && tail -1 "$FAKE_HOST/root-call" | grep -q " startdgx-uninstall$"; ok $? "the root part is one sudo script run with a terminal"
none_of "$h/.local/share/startdgx" && ! grep -q me@spark "$XDG_CONFIG_HOME/startdgx/hosts.json"; ok $? "uninstall deletes the manifest and forgets the host"
none_of "$fh/.local/lib/fugue/fugue-helper-cuda" "$fh/.config/systemd/user/fugue-helper.service"; ok $? "uninstall removes the Fugue helper's binary and unit, which startdgx made"
present "$fh/.config/fugue/helper.key" "$fh/.config/fugue/notes"; ok $? "and keeps its key (it was there before) and what isn't the helper's"
grep -q 'systemctl --user disable --now fugue-helper.service' "$FAKE_HOST/calls"; ok $? "after stopping and disabling it"

before_root="put $cdi 'cdiVersion: 0.6.0'; put /etc/systemd/user.conf.d/99-rdma-memlock.conf '$rdma'"; installed; before_root=''
echo '{bad' >"$h/.local/share/startdgx/fugue-helper.json"
out=$(s uninstall me@spark 2>&1); ok $? "a corrupt Fugue helper record doesn't stop the machine's uninstall"
echo "$out" | grep -q 'skipped the Fugue helper'; ok $? "which says it skipped the helper"
same "$(cat "$h/.local/share/startdgx/fugue-helper.json")" '{bad'; ok $? "and leaves the record"
same "$(cat "$r$cdi")" 'cdiVersion: 0.6.0' && present "$r/etc/systemd/user.conf.d/99-rdma-memlock.conf" && ! grep -q apt-get "$FAKE_HOST/calls"
ok $? "uninstall leaves the root files and packages the install didn't change, even with the engine's header"

before_root="put $cdi 'cdiVersion: 0.6.0'; mkdir -p $r/usr/local/bin; ln -s /opt/old/agent $r$link"
engine_root="printf 'cdiVersion: 0.7.0\\n' >\"\$root$cdi\""; changed=(podman=yes)
installed linger=yes podman=no; before_root='' engine_root='' changed=()
out=$(s uninstall me@spark 2>&1); ok $? "uninstall succeeds where the install changed what was there"
! grep -q disable-linger "$FAKE_HOST/calls"; ok $? "linger that was already on stays on"
same "$(cat "$r$cdi")" 'cdiVersion: 0.6.0'; ok $? "a CDI spec the install overwrote is restored from its backup"
same "$(readlink "$r$link")" /opt/old/agent; ok $? "the agent link goes back to its previous target"
! grep -q apt-get "$FAKE_HOST/calls" && echo "$out" | grep -q 'keep the packages podman'; ok $? "packages the install added are kept by default"

before_root="put $cdi 'cdiVersion: 0.6.0'"; engine_root="printf 'cdiVersion: 0.7.0\\n' >\"\$root$cdi\""
installed; before_root='' engine_root=''
echo tampered >"$h/.local/share/startdgx/backup/etc_cdi_nvidia.yaml"
out=$(s uninstall me@spark 2>&1); ok $((!$?)) "uninstall fails when a backup to restore has changed"
same "$(cat "$r$cdi")" 'cdiVersion: 0.7.0' && echo "$out" | grep -q "backup .* is missing or changed" && none_of "$r$limits"
ok $? "it leaves that file, says why, and still reverts the rest"
present "$FAKE_MANIFEST" "$h/.local/share/startdgx/backup/etc_cdi_nvidia.yaml" && grep -q '"me@spark"' "$XDG_CONFIG_HOME/startdgx/hosts.json"
ok $? "a failed restore keeps the manifest, the backups and the host"

FAKE_ROOT_FAIL=1 installed 2>/dev/null
s uninstall me@spark >/dev/null 2>&1; ok $? "uninstall after a failed install succeeds"
grep -q 'loginctl disable-linger me' "$FAKE_HOST/calls" && none_of "$r$limits" "$r$link" "$FAKE_MANIFEST"; ok $? "it undoes what the failed install's root script did"

uconf=/etc/systemd/user.conf.d/99-rdma-memlock.conf
engine_root="mkdir -p \"\$root${uconf%/*}\"; printf '%s\\n' '$rdma' >\"\$root$uconf\""; installed; engine_root=''
s uninstall me@spark >/dev/null 2>&1; none_of "$r$uconf" && grep -qx 'systemctl --user -M me@ daemon-reexec' "$FAKE_HOST/calls"
ok $? "removing the user services' memlock default re-executes the user's systemd, to drop it"

changed=(operator=me); installed operator=; changed=(); echo me >"$FAKE_HOST/operator"
s uninstall --dry-run me@spark | grep -q 'as root: clear the tailscale operator'; ok $? "uninstall --dry-run lists clearing an operator the install set"
s uninstall me@spark >/dev/null 2>&1; same "$(cat "$FAKE_HOST/operator")" ""; ok $? "uninstall clears the operator the install set"
changed=(operator=me); installed operator=; changed=(); echo carol >"$FAKE_HOST/operator"
s uninstall me@spark >/dev/null 2>&1; same "$(cat "$FAKE_HOST/operator")" carol; ok $? "and leaves one someone else set since"
changed=(operator=me); installed operator=bob; changed=(); echo me >"$FAKE_HOST/operator"
s uninstall --dry-run me@spark | grep -q 'as root: set the tailscale operator back to bob'; ok $? "uninstall --dry-run lists putting back the operator the install replaced"
s uninstall me@spark >/dev/null 2>&1; same "$(cat "$FAKE_HOST/operator")" bob; ok $? "uninstall puts back the operator the install replaced"
installed operator=me; echo me >"$FAKE_HOST/operator"
s uninstall me@spark >/dev/null 2>&1; same "$(cat "$FAKE_HOST/operator")" me; ok $? "uninstall leaves an operator that was already the user's"

# A host whose engine was there before the install, which --replace-engine replaced.
eng=$h/.local/share/omarchy-local-ai
replaced() {
  before_root="mkdir -p $eng; echo 'old engine' >$eng/agent_local.py"; install_flags=(--replace-engine)
  installed "engine=$(echo 'old engine' | sha256sum | cut -c1-64)"; before_root='' install_flags=()
  echo 'new engine' >"$eng/agent_local.py"
}
setrecipes() { local d=$h/.local/state/omarchy/agent-local; mkdir -p "$d/recipes"; echo 'name = "m"' >"$d/recipes/mine.toml"; echo '{}' >"$d/recipes-confirmed.json"; }
replaced; setrecipes; before=$(cd "$h" && find . -path ./.local/share/startdgx -prune -o -path ./.local/share/omarchy-local-ai -prune -o -print | sort)
out=$(s uninstall --dry-run me@spark); echo "$out" | grep -q "put back the engine" && echo "$out" | grep -q "was there before" && ! echo "$out" | grep -q 'share q1 --off'
ok $? "uninstall --dry-run of a replaced engine says it puts it back and leaves the engine's setup"
s uninstall --dry-run --json --delete-recipes me@spark | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["recipes"] == 0 and not any("recipes" in x for x in d["steps"] + d["kept"])))'
ok $? "where the engine was there before, the plan has no recipes of ours to keep or delete"
out=$(s uninstall me@spark 2>&1); ok $? "uninstall succeeds where the install replaced an engine"
! echo "$out" | grep -q 'Removing what the engine set up'; ok $? "and doesn't say it removes the engine's setup"
same "$(ls "$eng")" agent_local.py && same "$(cat "$eng/agent_local.py")" 'old engine'; ok $? "it puts the old engine back"
same "$(cd "$h" && find . -path ./.local/share/startdgx -prune -o -path ./.local/share/omarchy-local-ai -prune -o -print | sort)" "$before" \
  && present "$FAKE_HOST/podman/network" "$FAKE_HOST/podman/secret" "$FAKE_HOST/podman/image-${img//[\/:@]/_}" \
  && ! grep -q -e 'systemctl --user stop' -e 'share q1' -e 'tailscale serve --yes' "$FAKE_HOST/calls"
ok $? "it leaves the engine's units, quadlets, network, secret, images, state, config and models"
echo "$out" | grep -q "left .*units.*was there before"; ok $? "and says what it left and why"
grep -q 'loginctl disable-linger me' "$FAKE_HOST/calls" && none_of "$r$limits" "$r$link" "$FAKE_MANIFEST" "$h/.local/share/startdgx"
ok $? "it still undoes as root what the install changed, and finishes"
replaced; rm -rf "$h/.local/share/startdgx/backup/engine"
s uninstall me@spark >/dev/null 2>&1; ok $((!$?)) "uninstall fails when the replaced engine's backup is gone"
present "$FAKE_MANIFEST" && same "$(cat "$eng/agent_local.py")" 'new engine'; ok $? "and keeps the manifest and the engine there"

# Recipes of yours live in the engine's state dir, which uninstall deletes: they are kept unless --delete-recipes says
# otherwise, and the install manifest records nothing for them (they are never created by startdgx).
installed; setrecipes
m 'not any("recipes" in str(i) for i in d["items"])'; ok $? "the install manifest records nothing for the recipe folder"
cond='d["recipes"] == 1 and any("keep" in k and "your recipes" in k and "--delete-recipes" in k for k in d["kept"]) and any("except your recipes" in st for st in d["steps"])'
uj; ok $? "uninstall --dry-run --json counts the recipes of yours and says it keeps them"
cond='any("with your recipes" in st for st in d["steps"]) and not any("keep" in k and "your recipes" in k for k in d["kept"])'
uj --delete-recipes; ok $? "and with --delete-recipes, they go in the steps"
before=$(tree); s uninstall --dry-run me@spark >/dev/null; same "$(tree)" "$before"; ok $? "the dry run changes nothing"
out=$(s uninstall me@spark 2>&1); ok $? "uninstall succeeds where there are recipes of yours"
present "$h/.local/state/omarchy/agent-local/recipes/mine.toml" "$h/.local/state/omarchy/agent-local/recipes-confirmed.json"; ok $? "your recipes (and what you confirmed) are kept"
none_of "$h/.local/state/omarchy/agent-local/status.json" "$h/.config/omarchy/agent-local"; ok $? "the rest of the engine's state still goes"
echo "$out" | grep -q 'keep your recipes'; ok $? "and it says it kept them"
installed; setrecipes
s uninstall --delete-recipes me@spark >/dev/null 2>&1; ok $? "uninstall --delete-recipes succeeds"
none_of "$h/.local/state/omarchy"; ok $? "and deletes them"
before_root="put $link '#!/bin/sh old agent'"; installed; before_root=''
m 'item("symlink", "'$link'")["changed_by_us"] and item("symlink", "'$link'")["previous"]["type"] == "file"'; ok $? "a plain file where the agent link goes is recorded as changed"
s uninstall me@spark >/dev/null 2>&1; ok $? "uninstall succeeds where the agent link replaced a plain file"
[ ! -L "$r$link" ] && same "$(cat "$r$link")" '#!/bin/sh old agent'; ok $? "the plain file is restored from its backup"

for previous in "put $link '#!/bin/sh old agent'" "mkdir -p $r/usr/local/bin; ln -s /opt/old/agent $r$link"; do
  before_root=$previous engine_root="ln -sfn /opt/someone-else \"\$root$link\""; installed; before_root='' engine_root=''
  out=$(s uninstall me@spark 2>&1); ok $((!$?)) "uninstall fails when it can't put back an agent link that was there (${previous%% *})"
  same "$(readlink "$r$link")" /opt/someone-else && present "$FAKE_MANIFEST" && echo "$out" | grep -q "left .*$link: it no longer points at the engine; put back"; ok $? "it leaves the link, says what to do, and keeps the manifest and backups"
done

compat_header='# Written by omarchy-local-ai link setup'
dropin=/etc/systemd/system/nvidia-cdi-refresh.service.d/podman-compat.conf
engine_root="mkdir -p \"\$root/usr/local/sbin\" \"\$root${dropin%/*}\" \"\$root/etc/cdi\"
printf '#!/usr/bin/python3\\n%s\\n' '$compat_header' >\"\$root$compat\"
printf '[Service]\\nExecStartPost=%s\\n' \"\$root$compat\" >\"\$root$dropin\"
echo 'cdiVersion: 0.6.0' >\"\$root$cdi\""
installed; engine_root=''
s uninstall me@spark >/dev/null 2>&1; ok $? "uninstall succeeds where the install wrote the Podman 4 CDI compat"
none_of "$r$compat" "$r$dropin" "$r${dropin%/*}" "$r$cdi" && grep -qx 'systemctl daemon-reload' "$FAKE_HOST/calls"; ok $? "it removes the compat script, its drop-in and the CDI spec, and reloads systemd"
engine_root="mkdir -p \"\$root$(dirname $dropin)\"; printf '[Service]\\nExecStartPost=/opt/mine\\n' >\"\$root$dropin\""; installed; engine_root=''
s uninstall me@spark >/dev/null 2>&1; present "$r$dropin"; ok $? "a drop-in that no longer runs the compat script is left"

engine_root="ln -sfn /opt/someone-else \"\$root$link\""; installed; engine_root=''
printf '# mine now\n' >"$r$limits"
s uninstall me@spark >/dev/null 2>&1; ok $? "uninstall succeeds where files it created were changed since"
present "$r$limits" && same "$(readlink "$r$link")" /opt/someone-else; ok $? "a created file without the engine's header, and an agent link not at the engine, are left"
changed=(podman=yes python3=yes); installed podman=no python3=no; changed=()
out=$(s uninstall --delete-models --remove-packages me@spark 2>&1); ok $? "uninstall --delete-models --remove-packages succeeds"
none_of "$h/.local/share/omarchy"; ok $? "--delete-models deletes the model weights"
grep -qx 'apt-get remove -y -qq podman' "$FAKE_HOST/calls"; ok $? "--remove-packages removes the packages the install added"
! grep -q 'apt-get remove.*python3' "$FAKE_HOST/calls" && echo "$out" | grep -q 'keep python3'; ok $? "--remove-packages never removes python3, and says so"
changed=(podman=yes); installed podman=no; changed=()
cond='d["packages"] == ["podman"]'; uj; ok $? "uninstall --dry-run --json names the packages --remove-packages would remove"

changed=(podman=yes); installed podman=no; changed=(); echo podman-docker >"$FAKE_HOST/apt-also"; before=$(tree)
out=$(s uninstall --dry-run --remove-packages me@spark 2>&1); ok $((!$?)) "uninstall --dry-run --remove-packages refuses when apt would remove more"
echo "$out" | grep -q podman-docker; ok $? "and names what else apt would remove"
out=$(s uninstall --remove-packages me@spark 2>&1); ok $((!$?)) "uninstall --remove-packages refuses when apt would remove more"
same "$(tree)" "$before" && none_of "$FAKE_HOST/root-call" && echo "$out" | grep -q podman-docker; ok $? "and changes nothing"
changed=(podman=yes); installed podman=no; changed=(); echo podman-docker >"$FAKE_HOST/apt-also-root"
out=$(s uninstall --remove-packages me@spark 2>&1); ok $((!$?)) "the root part also refuses a removal that would take more"
! grep -qx 'apt-get remove -y -qq podman' "$FAKE_HOST/calls" && present "$FAKE_MANIFEST" && none_of "$r$limits" && echo "$out" | grep -q podman-docker
ok $? "it keeps the packages and the manifest, and reverts the rest"

installed; : >"$FAKE_HOST/podman/used-${img//[\/:@]/_}"
out=$(s uninstall me@spark 2>&1); [ -e "$FAKE_HOST/podman/image-${img//[\/:@]/_}" ] && echo "$out" | grep -qF "kept $img"; ok $? "an image a container still uses is kept"

installed; : >"$FAKE_HOST/podman/busy"
s uninstall me@spark >/dev/null 2>&1; ok $((!$?)) "uninstall stops at the first step that fails"
[ -f "$FAKE_MANIFEST" ] && grep -q '"me@spark"' "$XDG_CONFIG_HOME/startdgx/hosts.json" && none_of "$FAKE_HOST/root-call" "$q/omarchy-agent-local-model-q1.container" \
  && [ -e "$FAKE_HOST/podman/image-${img//[\/:@]/_}" ]; ok $? "a stopped uninstall keeps the manifest and the host, and goes no further"
rm "$FAKE_HOST/podman/busy"; s uninstall me@spark >/dev/null; ok $? "a rerun after a failed step succeeds"
none_of "$FAKE_HOST/podman/image-${img//[\/:@]/_}" "$FAKE_HOST/podman/network" "$FAKE_MANIFEST"; ok $? "the rerun removes the image its removed quadlets named, and finishes"

installed
FAKE_ROOT_FAIL=1 s uninstall me@spark >/dev/null 2>&1; ok $((!$?)) "uninstall fails when the root part fails"
[ -f "$FAKE_MANIFEST" ] && grep -q '"me@spark"' "$XDG_CONFIG_HOME/startdgx/hosts.json"; ok $? "a failed root part keeps the manifest and the host"
rm "$FAKE_HOST/root-call"; s uninstall me@spark >/dev/null; ok $? "a rerun after a failed root part succeeds"
grep -q 'disable-linger me' "$FAKE_HOST/root-call" && none_of "$FAKE_MANIFEST"; ok $? "the rerun runs the root part again and finishes"

# release-engine, against a throwaway fork checkout with a bare origin
rel=$here/scripts/release-engine
fork=$tmp/fork
g() { git -C "$fork" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare -b master "$tmp/origin.git"; git init -q --bare "$tmp/fork-remote.git"
git clone -q "$tmp/origin.git" "$fork" 2>/dev/null
mkdir "$fork/tests"; printf '#!/usr/bin/env bash\nexit 0\n' >"$fork/tests/engine-test.sh"; chmod +x "$fork/tests/engine-test.sh"
g add -A; g commit -qm base; g push -q origin HEAD:master; g tag v0.6.3; g push -q origin v0.6.3; g fetch -q origin
g remote add fork "$tmp/fork-remote.git"
"$rel" v1.0 "$fork" >/dev/null 2>&1; ok $((!$?)) "release-engine refuses a malformed tag"
echo x >"$fork/dirty"; "$rel" v0.6.3-dgx.2 "$fork" >/dev/null 2>&1; ok $((!$?)) "release-engine refuses a dirty checkout"
rm "$fork/dirty"
printf '#!/usr/bin/env bash\nexit 1\n' >"$fork/tests/engine-test.sh"; g commit -qam failing
"$rel" v0.6.3-dgx.2 "$fork" >/dev/null 2>&1; ok $((!$?)) "release-engine refuses when the engine tests fail"
printf '#!/usr/bin/env bash\nexit 0\n' >"$fork/tests/engine-test.sh"; g commit -qam passing
other=$tmp/other; git clone -q "$tmp/origin.git" "$other" 2>/dev/null
up() { git -C "$other" -c user.name=t -c user.email=t@t "$@"; }
up commit -q --allow-empty -m upstream; up tag v0.6.4; up push -q origin HEAD:master v0.6.4
"$rel" v0.6.4-dgx.1 "$fork" >/dev/null 2>&1; ok $((!$?)) "release-engine fetches origin, and refuses when its newest release is not merged"
up commit -q --allow-empty -m unreleased; up push -q origin HEAD:master
g fetch -q --tags origin; g merge -q v0.6.4 -m merge
out=$("$rel" v0.6.4-dgx.1 "$fork" 2>&1); ok $? "release-engine accepts a fork with the newest release merged, though master moved past it"
g rev-parse -q --verify refs/tags/v0.6.4-dgx.1 >/dev/null; ok $? "release-engine creates the tag"
echo "$out" | grep -q 'git push fork v0.6.4-dgx.1'; ok $? "release-engine prints the push command"
echo "$out" | grep -q "$(g rev-parse 'v0.6.4-dgx.1^{commit}')"; ok $? "release-engine prints the tag's commit"
git -C "$tmp/fork-remote.git" tag | grep -q .; ok $((!$?)) "release-engine never pushes to fork"
git -C "$tmp/origin.git" tag | grep -q -- '-dgx'; ok $((!$?)) "release-engine never pushes to origin"
# The tag names the upstream release it contains (v0.6.3-dgx.3 once held v0.6.4 and was cut anyway)
out=$("$rel" v0.6.3-dgx.3 "$fork" 2>&1); ok $((!$?)) "release-engine refuses a tag that names an older upstream release than HEAD contains"
echo "$out" | grep -q 'tag it v0.6.4-dgx.N'; ok $? "release-engine says which release to name the tag for"
g rev-parse -q --verify refs/tags/v0.6.3-dgx.3 >/dev/null; ok $((!$?)) "release-engine creates no tag when it refuses"
"$rel" v0.6.4-dgx.2 "$fork" >/dev/null 2>&1; ok $? "release-engine accepts the tag named for the upstream release HEAD contains"

# self-update: the plugin's own folder, a git checkout of a repository (here a local one). Omarchy's validator and its shell restart are stubs.
cat >"$tmp/bin/omarchy-plugin-validate" <<'F'
#!/usr/bin/env bash
[ -z "${FAKE_VALIDATE_FAIL:-}" ]
F
cat >"$tmp/bin/omarchy-restart-shell" <<'F'
#!/usr/bin/env bash
echo restarted >>"$FAKE_RESTART"
F
chmod +x "$tmp/bin/omarchy-plugin-validate" "$tmp/bin/omarchy-restart-shell"
export FAKE_RESTART=$tmp/restart
su_git() { git -c user.email=t@t -c user.name=t -c commit.gpgsign=false "$@"; }
# su_commit PATH CONTENT: a commit on the origin that writes that one file.
su_commit() { mkdir -p "$(dirname "$su_origin/$1")"; echo "$2" >"$su_origin/$1"; su_git -C "$su_origin" add -A; su_git -C "$su_origin" commit -q -m "change $1"; }
su_origin=$tmp/su-origin su_plugin=$tmp/su-plugin
mkdir -p "$su_origin/bin"; cp "$here/bin/startdgx" "$su_origin/bin/startdgx"
su_git -C "$su_origin" init -q -b main && su_git -C "$su_origin" add -A && su_git -C "$su_origin" commit -q -m "first"
su_git clone -q "$su_origin" "$su_plugin"
sj() { python3 "$su_plugin/bin/startdgx" self-update "$@"; }
sj --check --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["managed"] and d["behind"] == 0 and not d["updated"]))'
ok $? "self-update --check: a plugin at its repository's HEAD is up to date"
echo change >"$su_origin/new.txt"; su_git -C "$su_origin" add -A; su_git -C "$su_origin" commit -q -m "a newer thing"
sj --check --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["behind"] == 1 and d["changes"] == ["a newer thing"] and not d["updated"]))'
ok $? "self-update --check sees a newer commit and its subject, and changes nothing"
if [ ! -e "$su_plugin/new.txt" ]; then su_ok=0; else su_ok=1; fi
ok "$su_ok" "self-update --check leaves the folder as it was"
echo local >"$su_plugin/mine.txt"; su_git -C "$su_plugin" add mine.txt
sj --json 2>"$tmp/su-err" >/dev/null; su_code=$?
[ "$su_code" -ne 0 ] && grep -q "local changes" "$tmp/su-err" && [ ! -e "$su_plugin/new.txt" ]; su_ok=$?
ok "$su_ok" "self-update refuses a folder with local changes, and says so"
su_git -C "$su_plugin" reset -q --hard; rm -f "$su_plugin/mine.txt"
FAKE_VALIDATE_FAIL=1 sj --json 2>"$tmp/su-err" >/dev/null; su_code=$?
[ "$su_code" -ne 0 ] && grep -q "rolled back" "$tmp/su-err" && [ ! -e "$su_plugin/new.txt" ]; su_ok=$?
ok "$su_ok" "self-update rolls back a version that fails Omarchy's validation"
sj --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["updated"] and d["behind"] == 0 and not d["restarting"]))'
ok $? "self-update fast-forwards the folder, and does not restart the shell unless asked"
if [ -e "$su_plugin/new.txt" ] && [ ! -e "$FAKE_RESTART" ]; then su_ok=0; else su_ok=1; fi
ok "$su_ok" "the new file is there and the shell was not restarted"
su_commit More.qml more
sj --restart --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (d["updated"] and d["restarting"]))'
ok $? "self-update --restart says it is restarting the shell"
for _ in 1 2 3 4 5 6 7 8; do [ -e "$FAKE_RESTART" ] && break; sleep 1; done
if [ -e "$FAKE_RESTART" ]; then su_ok=0; else su_ok=1; fi
ok "$su_ok" "the shell was restarted, a moment later"
# Restart only when needed: only what the shell loads itself (root QML, JS, qmldir, manifest.json, assets/, or a file not known to run fresh).
suj() { local cond=$1; shift; sj "$@" --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ($cond))"; }
rm -f "$FAKE_RESTART"
suj 'len(d["head"]) == 40 and d["behind"] == 0 and not d["restart_needed"]' --local; ok $? "self-update --local says the folder's HEAD without a fetch"
su_loaded=$(su_git -C "$su_plugin" rev-parse HEAD)
sed -i 's/^ENGINE_TAG = .*/ENGINE_TAG = "v98.0.0-dgx.1"/' "$su_origin/bin/startdgx"; su_git -C "$su_origin" commit -q -am "pin a newer engine"
su_commit docs/notes.md doc; su_commit tests/x.js test; su_commit demo/x.json '{}'; su_commit README.md readme
suj 'd["behind"] == 5 and d["restart_needed"] is False and d["repo_pin"] == "v98.0.0-dgx.1" and d["pin"] != d["repo_pin"]' --check --loaded "$su_loaded"
ok $? "self-update --check: only bin, docs, tests and demo changed needs no restart, and the repository's pin is read from the fetched commit"
suj 'd["updated"] and not d["restart_needed"] and not d["restarting"] and d["pin"] == "v98.0.0-dgx.1"' --restart --loaded "$su_loaded"
ok $? "self-update --restart restarts nothing when nothing the shell loads changed"
sleep 3; if [ ! -e "$FAKE_RESTART" ]; then su_ok=0; else su_ok=1; fi
ok "$su_ok" "and the shell was left alone"
for su_file in manifest.json qmldir assets/icon.svg Model.js Panel.qml something-new; do
  su_commit "$su_file" "$su_file"
  suj 'd["restart_needed"] is True' --check --loaded "$su_loaded"; ok $? "self-update --check: a change to $su_file needs a restart"
  su_git -C "$su_plugin" merge -q --ff-only FETCH_HEAD; su_loaded=$(su_git -C "$su_plugin" rev-parse HEAD)
done
su_git -C "$su_origin" mv Panel.qml docs/panel.txt; su_git -C "$su_origin" commit -q -m "move a view away"
suj 'd["restart_needed"] is True' --check --loaded "$su_loaded"; ok $? "a file the shell loads that is renamed away needs a restart"
sj --json >/dev/null
# Pulled but not restarted: the shell still runs su_loaded.
su_commit bin/other "a bin-only change on top"
suj 'd["behind"] == 1 and d["restart_needed"] is True' --check --loaded "$su_loaded"; ok $? "a bin-only pull on top of a pulled, not restarted, change still needs the restart"
suj 'd["behind"] == 1 and d["restart_needed"] is False' --check; ok $? "without --loaded, the folder's HEAD counts as loaded"
sj --json >/dev/null
suj 'd["behind"] == 0 and d["restart_needed"] is True' --check --loaded "$su_loaded"; ok $? "nothing to pull, and the restart still waits"
su_commit bin/later "not pulled by a restart"
su_head=$(su_git -C "$su_plugin" rev-parse HEAD)
mv "$su_origin" "$su_origin.away"
suj 'not d["updated"] and d["restarting"]' --local --restart --loaded "$su_loaded"; ok $? "self-update --local --restart restarts for what was pulled before, with the repository out of reach"
mv "$su_origin.away" "$su_origin"
if [ "$(su_git -C "$su_plugin" rev-parse HEAD)" = "$su_head" ]; then su_ok=0; else su_ok=1; fi
ok "$su_ok" "and pulls nothing"
suj 'not d["restarting"]' --local --restart; ok $? "and restarts nothing when no restart waits"
suj 'not d["restarting"] and not d["updated"]' --check --restart --loaded "$su_loaded"; ok $? "self-update --check never restarts"
for _ in 1 2 3 4 5 6 7 8; do [ -e "$FAKE_RESTART" ] && break; sleep 1; done
suj 'd["restart_needed"] is True' --check --loaded 0000000000000000000000000000000000000000; ok $? "a loaded commit git doesn't know needs a restart"
sj --check --loaded 'HEAD;x' >/dev/null 2>"$tmp/su-err"; su_code=$?
[ "$su_code" -ne 0 ] && grep -q -- "--loaded" "$tmp/su-err"; ok $? "self-update refuses a --loaded that isn't a commit id"
# The fetched pin is read as text: nothing in the fetched file runs, and a pin that isn't a release is no pin.
su_commit bin/startdgx "ENGINE_TAG = __import__('os').system('touch $tmp/su-ran')"
suj 'd["repo_pin"] == ""' --check; ok $? "a fetched pin that isn't a release tag is no pin"
if [ ! -e "$tmp/su-ran" ]; then su_ok=0; else su_ok=1; fi
ok "$su_ok" "and nothing from the fetched commit ran"
su_copy=$tmp/su-copy; mkdir -p "$su_copy/bin"; cp "$here/bin/startdgx" "$su_copy/bin/startdgx"
python3 "$su_copy/bin/startdgx" self-update --check --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (not d["managed"] and "omarchy plugin add" in d["why"]))'
ok $? "self-update says a plain copy (not a git checkout) can't update itself"

#@part discover
# discover, against a fake tailscale and a fake ssh that answers per peer from $tmp/disco/peers
disco=$tmp/disco; mkdir -p "$disco/bin" "$disco/peers"
cat >"$disco/bin/tailscale" <<'F'
#!/usr/bin/env bash
printf '%s\n' "tailscale $*" >>"$DISCO_LOG"
[ "$*" = "status --json" ] || exit 2
cat "$DISCO_STATUS"
F
cat >"$disco/bin/ssh" <<'F'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DISCO_LOG"
host=${*: -2:1}; peer=$DISCO_PEERS/$host
case "$*" in "-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -- "*) ;; *) exit 99;; esac
[ -e "$peer" ] || { echo "ssh: Could not resolve hostname" >&2; exit 255; }
case "$(head -1 "$peer")" in
  refuse) echo "$host: Permission denied (publickey)." >&2; exit 255;;
  rekeyed) printf '%s\n' "@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@" "Host key verification failed." >&2; exit 255;;
  hang) echo $$ >>"$DISCO_PIDS"; exec sleep 30;;
  *) cat >/dev/null; cat "$peer";;
esac
F
chmod +x "$disco/bin/"*
export DISCO_LOG=$disco/log DISCO_STATUS=$disco/status.json DISCO_PEERS=$disco/peers DISCO_PIDS=$disco/pids
python3 - "$DISCO_STATUS" <<'F'
import json, sys
def peer(name, os="linux", online=True):
  return {"HostName": name, "DNSName": f"{name}.tail1234.ts.net.", "OS": os, "Online": online}
peers = [peer("gx10-spark"), peer("gx10-fresh"), peer("pc-linux"), peer("locked-down"), peer("sleepy"), peer("rekeyed"),
         peer("gone", online=False), peer("laptop", os="macOS"), peer("phone", os="iOS"), peer("-oProxyCommand=x")]
json.dump({"Self": peer("this-machine"), "Peer": {f"nodekey:{i}": p for i, p in enumerate(peers)}}, open(sys.argv[1], "w"))
F
{ spark startdgx=yes engine=abc; } >"$disco/peers/me@gx10-spark"
spark >"$disco/peers/me@gx10-fresh"
spark "gpu=AMD Radeon" dgx_name= >"$disco/peers/me@pc-linux"
echo refuse >"$disco/peers/me@locked-down"
echo hang >"$disco/peers/me@sleepy"
echo rekeyed >"$disco/peers/me@rekeyed"
mkdir -p "$tmp/empty" "$XDG_CONFIG_HOME/startdgx"; echo '{"me@gx10-fresh": {}}' >"$XDG_CONFIG_HOME/startdgx/hosts.json"
hosts_before=$(cat "$XDG_CONFIG_HOME/startdgx/hosts.json")
d() { PATH=$disco/bin:$PATH s discover --user me "$@"; }
# The probes (one peer never answers: 2 s) run once; dj reads that one answer, so each case below does not wait again.
disco_out=$(PATH=$disco/bin:$PATH s discover --json --user me --timeout 2)
dj() { printf '%s' "$disco_out" | python3 -c "import json,sys; d={p['name']: p for p in json.load(sys.stdin)}; sys.exit(not ($1))"; }
: >"$DISCO_LOG"
out=$(d --json --user me --timeout 2); ok $? "discover --json succeeds with dead and refusing peers"
echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (isinstance(d, list) and [p["name"] for p in d] == sorted(p["name"] for p in d)))'; ok $? "discover --json is a list sorted by name"
dj 'set(d) == {"gx10-spark", "gx10-fresh", "pc-linux", "locked-down", "sleepy", "rekeyed", "-oProxyCommand=x"}'; ok $? "discover leaves out offline and non-Linux peers and this machine"
dj 'all(set(p) == {"name", "target", "reachable", "reason", "spark", "installed", "engine", "added"} for p in d.values())'; ok $? "every peer has exactly the documented keys"
dj 'd["gx10-spark"]["target"] == "me@gx10-spark" and d["gx10-spark"]["spark"] is True and d["gx10-spark"]["installed"] is True and d["gx10-spark"]["engine"] is True and d["gx10-spark"]["added"] is False and d["gx10-spark"]["reachable"] is True and d["gx10-spark"]["reason"] is None'; ok $? "an installed Spark is reported as such"
dj 'd["gx10-fresh"]["spark"] is True and d["gx10-fresh"]["installed"] is False and d["gx10-fresh"]["engine"] is False and d["gx10-fresh"]["added"] is True'; ok $? "a fresh Spark is not installed, and is added when hosts.json has it"
dj 'd["pc-linux"]["spark"] is False and d["pc-linux"]["reachable"] is True'; ok $? "a Linux machine without the Spark signature is not a Spark"
dj 'd["locked-down"]["reachable"] is False and d["locked-down"]["reason"] == "ssh needs a key: run ssh-copy-id me@locked-down" and d["locked-down"]["spark"] is None and d["locked-down"]["installed"] is None'; ok $? "a peer that refuses key-based ssh is unreachable, and says how to give it a key"
dj 'd["rekeyed"]["reachable"] is False and d["rekeyed"]["reason"].startswith("its host key changed")'; ok $? "a peer whose host key changed says so, not ssh's banner"
dj 'd["sleepy"]["reachable"] is False and d["sleepy"]["reason"]'; ok $? "a peer that never answers times out as unreachable"
dj 'd["-oProxyCommand=x"]["reachable"] is False and "name" in d["-oProxyCommand=x"]["reason"]'; ok $? "a hostile tailnet name is reported unreachable"
! grep -q -e ProxyCommand "$DISCO_LOG"; ok $? "a hostile tailnet name never reaches ssh"
! grep -e '^-o' "$DISCO_LOG" | grep -vq 'BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -- '; ok $? "every probe is BatchMode with a 5 second connect timeout, and takes a never-seen host's key"
grep -q -e '^-o' "$DISCO_LOG"; ok $? "(the probes were logged)"
: >"$DISCO_LOG"; d --json --timeout 2 >/dev/null
[ "$(grep -c '^tailscale' "$DISCO_LOG")" = 1 ] && ! grep -q -e rsync -e sudo "$DISCO_LOG"; ok $? "discover asks tailscale once and runs nothing but the probe"
same "$(cat "$XDG_CONFIG_HOME/startdgx/hosts.json")" "$hosts_before"; ok $? "discover never writes hosts.json"
PATH=$disco/bin:$PATH s discover --user bob --json --timeout 2 | grep -q '"target": "bob@gx10-spark"'; ok $? "--user sets the user the probe goes to"
PATH=$disco/bin:$PATH s discover --json --timeout 2 | grep -q "\"target\": \"$(id -un)@gx10-spark\""; ok $? "the user defaults to the local one"
PATH=$disco/bin:$PATH s discover --user 'x y' --json >/dev/null 2>&1; ok $((!$?)) "--user is validated"
d --timeout 2 | grep -q 'gx10-spark.*me@gx10-spark.*spark.*installed'; ok $? "discover prints human lines by default"
d --timeout 2 | grep -q 'locked-down.*unreachable.*ssh-copy-id me@locked-down'; ok $? "the human output says why a peer is unreachable"
echo 'not json' >"$DISCO_STATUS"; d >/dev/null 2>&1; ok $((!$?)) "an unreadable tailscale status is an error"
PATH=$tmp/empty s discover >/dev/null 2>&1; ok $((!$?)) "discover without tailscale is an error"
python3 - "$DISCO_STATUS" <<'P'
import json, sys
peers = [{"HostName": f"hung-{i}", "DNSName": f"hung-{i}.tail1234.ts.net.", "OS": "linux", "Online": True} for i in range(12)]
json.dump({"Peer": {str(i): p for i, p in enumerate(peers)}}, open(sys.argv[1], "w"))
P
for i in $(seq 0 11); do echo hang >"$disco/peers/me@hung-$i"; done
: >"$DISCO_PIDS"; PATH=$disco/bin:$PATH "$here/bin/startdgx" discover --user me --json --timeout 20 >/dev/null 2>&1 & cli_pid=$!
for _ in $(seq 50); do [ "$(wc -l <"$DISCO_PIDS")" -ge 8 ] && break; sleep 0.1; done
kill -TERM "$cli_pid"; wait "$cli_pid"; sleep 0.5
alive=0; while read -r p; do kill -0 "$p" 2>/dev/null && alive=$((alive+1)) && kill "$p"; done <"$DISCO_PIDS"
same "$alive:$(wc -l <"$DISCO_PIDS")" "0:8"; ok $? "a stopped discover ends all its probes, and starts no more"
: >"$DISCO_PIDS"; began=$SECONDS
out=$(PATH=$disco/bin:$PATH "$here/bin/startdgx" discover --user me --json --timeout 20 --limit 2); ok $? "discover with a time limit succeeds when peers hang"
same "$((SECONDS - began <= 5))" 1; ok $? "and ends at its limit, not each peer's timeout"
echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not (len(d) == 12 and all(not p["reachable"] and p["reason"] for p in d)))'
ok $? "every peer it didn't hear from in time is unreachable, with why"
echo "$out" | grep -q "discover's time limit"; ok $? "one it never asked says the limit ran out"
"$here/bin/startdgx" discover --help | grep -q -- '--limit'; ok $? "discover --help names --limit"
#@part demo
# Demo mode: fixtures from demo/, state under $XDG_STATE_HOME/startdgx-demo, and nothing run. Every tool that could
# reach a machine is a shim here that records its call; the last test fails if demo mode ran any of them.
mkdir -p "$tmp/demo-bin"; export DEMO_CALLS=$tmp/demo-calls; : >"$DEMO_CALLS"
cat >"$tmp/demo-stub" <<'F'
#!/usr/bin/env bash
printf '%s\n' "${0##*/} $*" >>"$DEMO_CALLS"
F
for tool in ssh scp sftp rsync sudo tailscale git systemd-run systemctl ssh-copy-id omarchy-launch-floating-terminal-with-presentation; do
  cp "$tmp/demo-stub" "$tmp/demo-bin/$tool"; chmod +x "$tmp/demo-bin/$tool"
done
t0=2000000000 now=$t0
# A real hosts.json of its own (each part has its own temp dir, so none exists yet), which demo mode must leave alone.
mkdir -p "$XDG_CONFIG_HOME/startdgx"; echo '{"me@real-spark": {}}' >"$XDG_CONFIG_HOME/startdgx/hosts.json"
real_hosts=$(cat "$XDG_CONFIG_HOME/startdgx/hosts.json")
ds() { STARTDGX_DEMO=1 XDG_STATE_HOME=$tmp/state STARTDGX_DEMO_NOW=$now PATH=$tmp/demo-bin:$PATH "$here/bin/startdgx" "$@"; }
# dj 'python condition' ARGS: runs ds ARGS and checks its JSON output, d.
dj() { local cond=$1; shift; ds "$@" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ($cond))"; }
row() { dj "d['models'].get('$2', {}).get('unit') == '$3'" status "$1"; }
a=demo@spark-a b=demo@spark-b c=demo@spark-c
nem=nemotron-3.5-bolt-tensorfold qwen=qwen3.8-27b-tensorfold abl=qwen3.8-27b-abliterated-tensorfold flash=qwen3.8-flash-next-tensorfold
dj 'sorted(d) == ["demo@gx10-demo", "demo@spark-a", "demo@spark-b", "demo@spark-c"] and d["demo@spark-a"]["profile"]["platform"] == "aarch64-gb10"' hosts --json
ok $? "demo hosts --json lists the fixture machines"
# gx10-demo mirrors a real Spark's answers (tests/js/fixtures/gx10-*.json): long names, a recipe of yours, a model store with
# models on it, and a recipe that measured one context twice.
demo_pin=$("$here/bin/startdgx" engine --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag"])')
dj 'd["managed"] and d["behind"] == 2 and len(d["changes"]) == 2 and not d["updated"]' self-update --check --json
ok $? "demo self-update --check offers two changes and runs no git"
dj 'd["restart_needed"] is False and d["repo_pin"] != d["pin"] and d["pin"] == "'"$demo_pin"'"' self-update --check --json
ok $? "demo self-update --check: the repository pins a newer engine, and no restart is needed"
dj 'd["engine_tag"] == "'"$demo_pin"'" and "engine_update" not in d' status demo@spark-a
ok $? "demo status says the machine's engine tag"
dj 'd["updated"] and d["behind"] == 0 and not d["restarting"]' self-update --restart --json
ok $? "demo self-update updates nothing for real and never restarts the shell"
dj 'd["engine_update"]["from"] == "'"$demo_pin"'" and d["engine_update"]["to"] != "'"$demo_pin"'"' status demo@spark-a
ok $? "after it, demo status offers the newer engine"
dj 'd["behind"] == 0 and d["pin"] == d["repo_pin"] != "'"$demo_pin"'"' self-update --check --json
ok $? "and demo self-update has nothing more"
echo '{"restart_needed": true}' >"$tmp/state/startdgx-demo/self-update.json"
dj 'd["behind"] == 2 and d["restart_needed"] is True' self-update --check --json
ok $? "demo self-update can be set to need a restart"
echo '{"fail": "the network is gone"}' >"$tmp/state/startdgx-demo/self-update.json"
ds self-update --json >/dev/null 2>"$tmp/su-err"; su_code=$?
[ "$su_code" -ne 0 ] && grep -q "the network is gone" "$tmp/su-err"; ok $? "demo self-update can be set to fail, with why"
rm "$tmp/state/startdgx-demo/self-update.json"
g=demo@gx10-demo
dj 'd["models"]["'$abl'"]["name"] == "Qwen3.8 27B Abliterated TensorFold" and d["models"]["'$abl'"]["shared"] and d["models"]["'$nem'"]["unit"] == "failed" and len(d["models"]) == 5' status $g
ok $? "demo gx10-demo has a long-named shared model, a failed one, and five in all"
dj 'd["store"] == {"path": "/media/demo/usb/startdgx-models", "present": True} and {m["id"]: m["location"] for m in d["models"]}["'$abl'"] == "usb" and {m["id"]: m["location"] for m in d["models"]}["'$qwen'"] == "both" and {m["id"]: m["location"] for m in d["models"]}["'$nem'"] == "nvme"' storage $g --json
ok $? "it starts with a model store set (storage.json), one model on it and one on both disks"
dj '[(v["ctx"], v["peak_ram_gib"]) for v in d] == [(262144, 54), (262144, 40)]' variants $g $nem --json
ok $? "its Nemotron recipe has two variants at one context, as the engine's has"
dj '{r["id"]: r for r in d}["nemotron-3.5-lightning-spark"]["user"] is True' list $g
ok $? "and it has a recipe of yours"
dj 'd["store"] is None' storage $a --json; ok $? "a demo machine without storage.json has no store"
model_keys='["endpoint", "error", "expected_load_seconds", "expected_remove_seconds", "expected_stop_seconds", "fit_reason", "fits", "image", "name", "observed", "port", "ram_total_gib", "recipe", "result", "runtime", "shared", "since_ms", "sub_state", "unit", "vendor", "ctx", "retired", "start_needs_gib"]'
dj 'sorted(d) == ["best", "engine_tag", "last", "link", "models", "ram_available_gib", "ram_total_gib", "share_error"] and all(sorted(set(m) - {"live_ram_gib", "update", "updating", "update_progress"}) == sorted('"$model_keys"') for m in d["models"].values())' status $a
ok $? "demo status has the engine's status and model row keys, and the host's available memory"
dj 'd["models"]["'$qwen'"]["unit"] == "active" and d["models"]["'$abl'"]["fits"] is False and d["models"]["'$nem'"]["unit"] == "failed" and d["models"]["'$nem'"]["error"]' status $a
ok $? "demo spark-a has a running model, one that doesn't fit, and one that failed"
# an update the catalog has for a model (the engine's `update` on a status row), asked for in the background
dj 'd["models"]["'$qwen'"]["update"]["weights"] is True and d["models"]["'$qwen'"]["updating"] is False and d["models"]["'$abl'"]["update"] is None' status $a
ok $? "demo spark-a has a model with an update waiting, and says so on its row"
out=$(ds update $a $abl 2>&1); same "$out" "$abl is up to date"; ok $? "update says a model without one is up to date"
out=$(ds update $a $flash 2>&1); same "$out" "Error: $flash isn't set up. Run: omarchy models use $flash"; ok $? "and refuses a model that isn't set up"
out=$(ds update $a $qwen 2>&1); same "$out" "Updating $qwen: new weights"; ok $? "update starts it and says what changes"
dj 'd["models"]["'$qwen'"]["updating"] is True and d["models"]["'$qwen'"]["update_progress"]["phase"] == "waiting" and d["models"]["'$qwen'"]["unit"] == "active"' status $a
ok $? "the row then shows the update waiting, the model still running"
out=$(ds update $a $qwen 2>&1); echo "$out" | grep -q "already being set up"; ok $? "a second update says it is running already"
install_keys='["ctx", "endpoint", "error", "expected_load_seconds", "expected_remove_seconds", "expected_stop_seconds", "fit_reason", "fits", "image", "install", "name", "observed", "port", "recipe", "result", "runtime", "since_ms", "sub_state", "unit", "vendor"]'
dj 'sorted(set(d["models"]["'$flash'"]) - {"update", "updating"}) == '"$install_keys"' and sorted(d["models"]["'$flash'"]["install"]) == ["done_bytes", "phase", "rate_bytes_s", "total_bytes"]' status $b
ok $? "a demo setup in progress has the engine's install row keys"
dj 'd["models"]["'$flash'"]["install"]["phase"] == "downloading" and round(d["models"]["'$flash'"]["install"]["done_bytes"] / d["models"]["'$flash'"]["install"]["total_bytes"], 2) == 0.4' status $b
ok $? "demo spark-b is 40% through a download"
out=$(ds status $c 2>&1); ok $((!$?)) "demo spark-c doesn't answer"
same "$out" "Error: demo@spark-c didn't answer in time"; ok $? "and says so as an unreachable host does"
dj 'isinstance(d, list) and {r["id"]: r for r in d}["'$flash'"]["available"] and not {r["id"]: r for r in d}["'$flash'"]["installed"] and {r["id"]: r for r in d}["'$flash'"]["best"] and {r["id"]: r for r in d}["'$qwen'"]["active"]' list $a
ok $? "demo list is the catalog, with what is installed and running"
dj 'all(sorted(p) == ["added", "engine", "installed", "name", "reachable", "reason", "spark", "target"] for p in d) and {p["name"]: p for p in d}["spark-a"]["added"] and not {p["name"]: p for p in d}["spark-d"]["added"] and not {p["name"]: p for p in d}["spark-c"]["reachable"]' discover --json
ok $? "demo discover has discover's keys, and knows which machines are added"
now=$((t0 + 10)); dj 'd["models"]["'$flash'"]["install"]["done_bytes"] - round(0.4 * d["models"]["'$flash'"]["install"]["total_bytes"]) in range(3110000000, 3130000000)' status $b
ok $? "a demo download advances with time"
same "$(cat "$XDG_CONFIG_HOME/startdgx/hosts.json")" "$real_hosts"; ok $? "demo mode leaves the real hosts.json alone"

now=$t0 out=$(ds start $a $nem); ok $? "demo start succeeds"
same "$out" "Started $nem at http://127.0.0.1:11435/v1"; ok $? "and says where the model is served"
dj 'd["models"]["'$nem'"]["unit"] == "activating" and d["models"]["'$nem'"]["since_ms"] == '"$t0"'000 and d["last"] == "'$nem'"' status $a; ok $? "a started demo model is loading"
now=$((t0 + 7)); row $a $nem active; ok $? "and is running once its load time has passed"
dj '[r for r in d if r["id"] == "'$nem'"][0]["active"]' list $a; ok $? "demo list shows it running"
out=$(ds stop $a $nem); same "$out" "Stopped $nem"; ok $? "demo stop says what it stopped"
row $a $nem deactivating; ok $? "a stopped demo model is stopping"
now=$((t0 + 10)); row $a $nem inactive; ok $? "and stopped once its stop time has passed"
dj 'd["models"]["'$nem'"]["shared"] is False' status $a; ok $? "a demo model starts private"
out=$(ds share $a $nem); same "$out" "Sharing $nem on your tailnet (demo)"; ok $? "demo share says so"
dj 'd["models"]["'$nem'"]["shared"] is True' status $a; ok $? "and the model is shared, stopped or not"
out=$(ds share $a $nem --off); same "$out" "$nem is no longer shared"; ok $? "demo share --off says so"
dj 'd["models"]["'$nem'"]["shared"] is False' status $a; ok $? "and the model is private again"
out=$(ds share $a $flash 2>&1); same "$out" "Error: $flash isn't set up. Run: omarchy models use $flash"; ok $? "demo share refuses a model that isn't set up"
out=$(ds start $a $abl 2>&1); ok $((!$?)) "demo start refuses a model that doesn't fit"
echo "$out" | grep -q '^Error: Not enough memory'; ok $? "and says why"
out=$(ds start $a $flash 2>&1); same "$out" "Error: $flash isn't set up. Run: omarchy models use $flash"; ok $? "demo start refuses a model that isn't set up"

# --make-room: gx10-demo's Flash Next needs 88.4 GiB with 79.7 free, and only Abliterated (22.3 held) runs: it covers the gap.
# Its own state, so the machine the later cases use keeps its models.
dsr() { STARTDGX_DEMO=1 XDG_STATE_HOME=$tmp/state-room STARTDGX_DEMO_NOW=$now PATH=$tmp/demo-bin:$PATH "$here/bin/startdgx" "$@"; }
out=$(dsr start $g $flash 2>&1); ok $((!$?)) "demo start refuses a model short of free memory without --make-room"
dsr status $g | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['models']['$abl']['unit'] == 'active'))"; ok $? "and stops nothing"
out=$(dsr start $g $flash --make-room 2>&1); ok $? "demo start --make-room succeeds"
same "$out" "Stopping $abl to make room
Started $flash at http://127.0.0.1:11437/v1"; ok $? "and says which model it stopped, as the engine does"
dsr status $g | python3 -c "import json,sys; d=json.load(sys.stdin); m=d['models']; sys.exit(not (m['$abl']['unit'] == 'deactivating' and m['$flash']['unit'] == 'activating' and m['$qwen']['unit'] == 'inactive'))"; ok $? "the predicted model stops, the one asked for loads, and no other changes"
out=$(dsr start $a $abl --make-room 2>&1); ok $? "demo start --make-room on a model with room stops nothing and starts it"
echo "$out" | grep -q "^Stopping"; ok $((!$?)) "and says nothing was stopped"

out=$(ds use --detach $a $flash); ok $? "demo use --detach succeeds"
same "$(echo "$out" | wc -l)" 1 && echo "$out" | grep -q "^Setting up $flash in the background"; ok $? "and prints one line"
dj 'd["models"]["'$flash'"]["unit"] == "installing" and d["models"]["'$flash'"]["install"]["phase"] == "waiting" and d["models"]["'$flash'"]["install"]["done_bytes"] == 0' status $a
ok $? "a demo setup starts waiting, as the engine's does"
now=$((t0 + 11)); dj 'd["models"]["'$flash'"]["install"]["phase"] == "waiting"' status $a; ok $? "and waits two seconds"
now=$((t0 + 13)); dj 'd["models"]["'$flash'"]["install"]["phase"] == "downloading" and 0 < d["models"]["'$flash'"]["install"]["done_bytes"] <= 1200000000' status $a
ok $? "then downloads, from the end of its wait"
now=$((t0 + 10))
out=$(ds use --detach $a $flash); ok $? "a second demo use of the same model succeeds"
echo "$out" | grep -q "^$flash is already being set up"; ok $? "and says it is already being set up"
now=$((t0 + 15)); dj '0 < d["models"]["'$flash'"]["install"]["done_bytes"] < d["models"]["'$flash'"]["install"]["total_bytes"]' status $a; ok $? "the demo setup's download advances"
dj 'not [r for r in d if r["id"] == "'$flash'"][0]["installed"]' list $a; ok $? "a model being set up isn't installed yet"
now=$((t0 + 3600)); row $a $flash active; ok $? "a finished demo setup loads and runs the model"
dj '[r for r in d if r["id"] == "'$flash'"][0]["installed"]' list $a; ok $? "and the list shows it installed"
dj '[v["ctx"] for v in d] == [262144, 131072, 65536] and d[0]["peak_ram_gib"] > d[2]["peak_ram_gib"]' variants $a $qwen --json; ok $? "demo variants lists a model's contexts, each needing less memory"
out=$(ds use --detach $a $qwen --ctx 12345 2>&1); ok $((!$?)) "demo use --ctx refuses a context that isn't measured"
now=$((t0 + 3700)); out=$(ds use --detach $a $qwen --ctx 131072); ok $? "demo use --ctx restarts a model set up with another context"
dj 'd["models"]["'$qwen'"]["ctx"] == 131072 and d["models"]["'$qwen'"]["unit"] == "activating"' status $a; ok $? "and it reloads at once with it"
now=$((t0 + 7200)); row $a $qwen active; ok $? "then runs again"
now=$((t0 + 3600))
dj 'd == {"recipe": "'$flash'", "setting_up": False, "bytes": 95 * 2**29}' delete --dry-run --json $a $flash; ok $? "demo delete --dry-run frees what its setup downloaded"
row $a $flash active; ok $? "and changes nothing"
out=$(ds delete $a $flash); ok $? "demo delete succeeds"
row $a $flash removing; ok $? "a deleted demo model is being removed"
now=$((t0 + 3700)); dj '"'$flash'" not in d["models"]' status $a; ok $? "and is gone once its removal time has passed"
dj 'not [r for r in d if r["id"] == "'$flash'"][0]["installed"]' list $a; ok $? "the demo list no longer shows it installed"
now=$((t0 + 20)) dj 'd["setting_up"] and d["bytes"] > 0' delete --dry-run --json $b $flash; ok $? "demo delete --dry-run of a setup counts what is downloaded so far"
ds delete --dry-run $c $flash >/dev/null 2>&1; ok $((!$?)) "demo delete --dry-run on a machine that doesn't answer fails"
now=$((t0 + 20)) out=$(ds delete $b $flash); same "$out" "Cancelled the setup of $flash"; ok $? "deleting a demo setup in progress cancels it"
dj '"'$flash'" not in d["models"]' status $b; ok $? "and drops its row at once"

# User recipes in demo mode: the engine's recipe commands on fixture files (demo/recipes), kept in the demo's state.
rdir=$here/demo/recipes; llama=my-llama-8b draft=my-draft-70b
was=$now; now=$((t0 + 4000))
out=$(ds recipe validate $a "$rdir/$llama.toml"); same "$out" "Recipe $llama is valid"; ok $? "demo recipe validate accepts a good recipe"
dj '"'$llama'" not in [r["id"] for r in d]' recipe list $a --json; ok $? "and adds nothing"
out=$(ds recipe validate $a "$rdir/broken-recipe.toml" 2>&1 >/dev/null); ok $((!$?)) "demo recipe validate refuses a broken one"
[ "$(echo "$out" | wc -l)" -ge 3 ] && echo "$out" | grep -q 'name' && echo "$out" | grep -q 'no-such-runtime' && echo "$out" | grep -q 'ctx'; ok $? "with each error on its own line"
dj 'd["ok"] is False and len(d["errors"]) >= 3 and d["id"] == "broken-recipe"' recipe validate $a "$rdir/broken-recipe.toml" --json; ok $? "and as a list with --json"
mkdir -p "$tmp/clash"; cp "$rdir/$llama.toml" "$tmp/clash/$nem.toml"
out=$(ds recipe validate $a "$tmp/clash/$nem.toml" --json); echo "$out" | grep -q "clashes with the curated recipe '$nem'"; ok $? "an id equal to a curated recipe's is rejected, naming it"
out=$(ds recipe add $a "$rdir/$llama.toml"); same "$out" "Added recipe $llama"; ok $? "demo recipe add adds it"
dj '{r["id"]: r for r in d}["'$llama'"]["user"] is True and {r["id"]: r for r in d}["'$llama'"]["source"] == "estimated" and not {r["id"]: r for r in d}["'$llama'"]["available"] and not {r["id"]: r for r in d}["'$nem'"]["user"]' recipe list $a --json
ok $? "recipe list --json marks it user and estimated, not yet fitting, and a curated recipe not user"
ds recipe confirm $a $llama >/dev/null; dj '{r["id"]: r for r in d}["'$llama'"]["available"]' recipe list $a --json; ok $? "and available once confirmed"
dj '{r["id"]: r for r in d}["'$llama'"]["user"] is True' list $a; ok $? "so does the machine's list, which the model picker reads"
ds recipe add $a "$rdir/$draft.toml" >/dev/null; ok $? "demo recipe add adds a drafted recipe"
dj '{r["id"]: r for r in d}["'$draft'"]["source"] == "drafted" and not {r["id"]: r for r in d}["'$draft'"]["available"] and {r["id"]: r for r in d}["'$draft'"]["reason"]' list $a
ok $? "which is not available, and says why"
ds recipe add $a "$rdir/broken-recipe.toml" >/dev/null 2>&1; ok $((!$?)) "demo recipe add refuses a broken one"
printf 'name = "Claim"\nsummary = "s"\nruntime = "tensorfold"\n[[variant]]\nctx = 1024\npeak_ram_gib = 1\npeak_gpu_gib = 1\nsource = "measured"\n[[variant]]\nctx = 2048\npeak_ram_gib = 2\npeak_gpu_gib = 2\n' >"$tmp/claim.toml"
out=$(ds recipe validate $a "$tmp/claim.toml" 2>&1 >/dev/null); ok $((!$?)) "the demo engine rejects a variant of yours that claims measured numbers, or has no source"
same "$(echo "$out" | grep -c "can't claim measured numbers")" 2; ok $? "one line for each such variant"
echo "$out" | grep -q 'variant\[1\].source.*estimated.*drafted'; ok $? "saying to set estimated or drafted"
dj '[(v["ctx"], v["source"]) for v in d] == [(131072, "estimated"), (32768, "estimated")]' variants $a $llama --json; ok $? "demo variants reads a user recipe's own variants, with their sources"
dj '[v["source"] for v in d] == ["drafted"]' variants $a $draft --json; ok $? "and a drafted one's"
dj 'all(v["source"] == "measured" for v in d)' variants $a $qwen --json; ok $? "a curated recipe's are measured"
ds recipe validate $c "$rdir/$llama.toml" >/dev/null 2>&1; ok $((!$?)) "demo recipe validate on a machine that doesn't answer fails"
out=$(ds use --detach $a $llama 2>&1); ok $((!$?)) "a user recipe isn't set up without --yes, as the engine's use says"
echo "$out" | grep -q "is a recipe of yours, so it isn't set up without your say-so"; ok $? "and the engine's message says to review it first"
ds use --detach $a $llama --yes >/dev/null; ok $? "with --yes a user recipe is set up like any other"
out=$(ds recipe remove $a $llama 2>&1); ok $((!$?)) "demo recipe remove of a recipe a model uses fails"
echo "$out" | grep -q "Error: Recipe $llama is used by the model $llama (My Llama 8B)"; ok $? "naming the model"
ds recipe add $a "$rdir/$llama.toml" >/dev/null 2>&1; ok $((!$?)) "and so does replacing it"
ds delete $a $llama >/dev/null; out=$(ds recipe remove $a $llama); same "$out" "Removed recipe $llama"; ok $? "once the model is gone, demo recipe remove succeeds"
dj '"'$llama'" not in [r["id"] for r in d]' list $a; ok $? "and the recipe is gone from the list"
out=$(ds recipe remove $a $nem 2>&1); ok $((!$?)) "demo recipe remove refuses a curated recipe"
echo "$out" | grep -q "curated recipe"; ok $? "and says it is one"
ds recipe remove $a nothing-here >/dev/null 2>&1; ok $((!$?)) "and one that isn't there"
# measure and confirm
out=$(ds recipe measure $a $draft --ctx 65536); ok $? "demo recipe measure without --yes shows what it would do"
echo "$out" | grep -q 'download' && echo "$out" | grep -q 'Nothing was changed'; ok $? "the download and that nothing was changed"
dj '[v["source"] for v in d] == ["drafted"]' variants $a $draft --json; ok $? "and changes nothing"
ds recipe measure $a $draft --ctx 12345 --yes >/dev/null 2>&1; ok $((!$?)) "demo recipe measure refuses a context the recipe has no variant for"
ds recipe measure $a $qwen --ctx 262144 --yes >/dev/null 2>&1; ok $((!$?)) "and a curated recipe"
out=$(ds recipe measure $a $draft --ctx 65536 --yes); ok $? "demo recipe measure --yes measures it"
dj '[v["source"] for v in d] == ["measured"] and d[0]["peak_ram_gib"] != 90' variants $a $draft --json; ok $? "its variant is now measured, with the numbers it showed"
out=$(ds recipe context $a $draft --ctx 262144); same "$out" "Added a 256K context to $draft, drafted: measure it before it counts as fitting"; ok $? "demo recipe context adds a drafted context"
dj '[(v["ctx"], v["source"]) for v in d] == [(262144, "drafted"), (65536, "measured")]' variants $a $draft --json; ok $? "which variants then lists, largest first"
ds recipe context $a $draft --ctx 262144 >/dev/null 2>&1; ok $((!$?)) "demo recipe context refuses one it has"
dj '{r["id"]: r for r in d}["'$draft'"]["source"] == "measured" and {r["id"]: r for r in d}["'$draft'"]["available"]' recipe list $a --json; ok $? "and the recipe fits"
est=my-estimate-14b
ds recipe add $a "$rdir/$est.toml" >/dev/null; ok $? "demo recipe add adds an estimated recipe"
dj '{r["id"]: r for r in d}["'$est'"]["source"] == "estimated" and not {r["id"]: r for r in d}["'$est'"]["available"]' list $a; ok $? "which does not fit until it is confirmed"
out=$(ds recipe confirm $a $est); same "$out" "Confirmed 1 estimated variant(s) of $est"; ok $? "demo recipe confirm accepts it"
dj '{r["id"]: r for r in d}["'$est'"]["available"] and {r["id"]: r for r in d}["'$est'"]["source"] == "estimated"' list $a; ok $? "and it then fits, its numbers still estimated"
ds recipe confirm $a $draft >/dev/null 2>&1; ok $((!$?)) "a recipe with no estimated variant has nothing to confirm"
ds recipe confirm $a $nem >/dev/null 2>&1; ok $((!$?)) "nor a curated one"
ds recipe remove $a $est >/dev/null; ds recipe remove $a $draft >/dev/null; ok $? "unused user recipes are removed"
# uninstall keeps the recipes of yours unless asked
ds recipe add $a "$rdir/$llama.toml" >/dev/null
dj 'd["recipes"] == 1 and any("--delete-recipes" in k for k in d["kept"]) and any("except your recipes" in s for s in d["steps"])' uninstall --dry-run --json $a; ok $? "demo uninstall --dry-run --json counts the recipes of yours and keeps them"
dj 'any("with your recipes" in s for s in d["steps"]) and not any("your recipes" in k for k in d["kept"])' uninstall --dry-run --json --delete-recipes $a; ok $? "and --delete-recipes deletes them"
ds recipe remove $a $llama >/dev/null
dj 'd["recipes"] == 0 and not any("your recipes" in k for k in d["kept"])' uninstall --dry-run --json $a; ok $? "with none, there is nothing to keep"
now=$was
ds add demo@spark-d >/dev/null && dj '"demo@spark-d" in d' hosts --json; ok $? "demo add adds a discovered machine"
dj 'd["models"] == {}' status demo@spark-d; ok $? "and its status works"
ds add demo@spark-e >/dev/null 2>&1; ok $((!$?)) "demo add refuses a machine without the engine"
ds add demo@spark-f >/dev/null; ok $? "demo add adds a machine with an engine startdgx didn't install"
out=$(ds use --detach demo@spark-f $flash 2>&1); ok $((!$?)) "a setup there fails, as the engine's does on a machine not set up as root"
same "$out" "Error: This machine needs Podman set up as root first: run this same command once in a terminal, where sudo can ask for your password"
ok $? "with the engine's own words"
ds forget demo@spark-f >/dev/null
ds forget demo@spark-d >/dev/null && dj '"demo@spark-d" not in d' hosts --json; ok $? "demo forget drops it"
out=$(ds launch install demo@spark-e); same "$out" "Demo: would run 'install demo@spark-e' in a terminal"; ok $? "demo launch says what it would run"
ds logs $a $nem >/dev/null; ok $? "demo logs succeeds"
dj 'sorted(d) == ["host", "kept", "manual", "models_bytes", "packages", "recipes", "steps"] and d["models_bytes"] > 0 and d["packages"] == ["podman"] and any("--delete-models" in k for k in d["kept"])' uninstall --dry-run --json $a
ok $? "demo uninstall --dry-run --json gives a plan the uninstall card can show"
dj 'any("model weights" in s for s in d["steps"]) and any("podman" in s for s in d["steps"]) and d["kept"] == []' uninstall --dry-run --json --delete-models --remove-packages $a
ok $? "and its opt-ins move into the steps"
ds install --dry-run demo@spark-e >/dev/null && ds install demo@spark-e >/dev/null && ds uninstall --dry-run $a >/dev/null && ds uninstall $a >/dev/null
ok $? "demo install and uninstall only say what they would do"
ds engine >/dev/null; ds hosts >/dev/null; ds discover >/dev/null; ds list $c >/dev/null 2>&1; ds stop $a >/dev/null
# A demo start returns only once its model has loaded, as the engine's does, on the real clock (a held one never
# moves, so the tests above return at once).
rs() { STARTDGX_DEMO=1 XDG_STATE_HOME=$tmp/state-real PATH=$tmp/demo-bin:$PATH "$here/bin/startdgx" "$@"; }
out=$(rs start $a $nem --timeout 1 2>&1); ok $((!$?)) "a demo start waits for its model to load, and gives up after --timeout"
same "$out" "Error: $a didn't answer in time"; ok $? "and says the machine didn't answer in time"
began=$SECONDS; out=$(rs start $a $nem --timeout 20); ok $? "a demo start returns once its model has loaded"
same "$out" "Started $nem at http://127.0.0.1:11435/v1" && [ $((SECONDS - began)) -ge 3 ]; ok $? "after its load time, not at once"
rs status $a | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin)["models"]["'$nem'"]["unit"] != "active")'; ok $? "and the model then runs"
rs start $b $nem --timeout 20 >"$tmp/start-out" 2>&1 & starter=$!
sleep 1; rs stop $b $nem >/dev/null; ok $? "a demo stop runs while that model's start waits for it to load"
wait $starter; ok $((!$?)) "the start it stopped then fails, as the engine's does"
grep -q "^Error: $nem didn't start" "$tmp/start-out"; ok $? "and says it didn't start"
mkdir -p "$tmp/marker/startdgx/demo"; : >"$tmp/marker/startdgx/demo/ENABLED"
XDG_CONFIG_HOME=$tmp/marker XDG_STATE_HOME=$tmp/state PATH=$tmp/demo-bin:$PATH s hosts --json | grep -q demo@spark-a; ok $? "the demo marker file turns demo mode on too"
# hf search: the anonymous Hugging Face API behind STARTDGX_HF_BASE (here a fixture folder, demo/hf), never the real site.
hf() { STARTDGX_HF_BASE=$here/demo/hf s hf search "$@"; }
hj() { local cond=$1; shift; hf "$@" --json | python3 -c "import json,sys; d=json.load(sys.stdin); r={x['repo']: x for x in d}; sys.exit(not ($cond))"; }
hj 'set(r) == {"TensorFold/Qwen3.8-27B-MLX-4bit", "daguoagi/Huihui-Qwen3.8-27B-abliterated-MLX-4bit", "LiquidAI/LFM2.5-24B-A2B-MLX-4bit", "someone/Gemma-4-31B-uncensored-MLX-4bit"}' qwen
ok $? "hf search lists the affine 4-bit repos of known families and hides 8-bit, 3-bit, mxfp4, BF16 tagged mlx, unknown architectures, gated, and missing or malformed configs"
hj 'sorted(r["TensorFold/Qwen3.8-27B-MLX-4bit"]) == ["base_model", "label", "license", "params", "recipe_id", "repo", "size_bytes"]' qwen
ok $? "a row has repo, params, size_bytes, license, base_model and label, and the id a draft of it would get"
hj 'r["TensorFold/Qwen3.8-27B-MLX-4bit"] == {"repo": "TensorFold/Qwen3.8-27B-MLX-4bit", "params": 27356728560, "size_bytes": 16074529674, "license": "apache-2.0", "base_model": "Qwen/Qwen3.8-27B", "label": None, "recipe_id": "qwen3.8-27b-mlx-4bit-tensorfold"}' qwen
ok $? "its parameter count, weights size (the safetensors files only), license and base model come from the repo"
hj 'r["daguoagi/Huihui-Qwen3.8-27B-abliterated-MLX-4bit"]["label"] == "abliterated" and r["daguoagi/Huihui-Qwen3.8-27B-abliterated-MLX-4bit"]["base_model"] == "Qwen/Qwen3.8-27B"' qwen
ok $? "a derivative is labelled abliterated and shows its base model"
hj 'r["someone/Gemma-4-31B-uncensored-MLX-4bit"]["label"] == "uncensored" and r["someone/Gemma-4-31B-uncensored-MLX-4bit"]["base_model"] is None and r["someone/Gemma-4-31B-uncensored-MLX-4bit"]["license"] is None' qwen
ok $? "an uncensored repo is labelled so, and a missing base model or license is null"
badhf=$tmp/hf-bad; cp -r "$here/demo/hf" "$badhf"
python3 - "$badhf" <<'F'
import json, os, shutil, sys
root = sys.argv[1]
rows = json.load(open(root + "/api/models.json"))
for bad in ("x y/z", "../x/y", "a/b/c", "x/y;z"):
  rows.append(dict(rows[0], id=bad))
json.dump(rows, open(root + "/api/models.json", "w"))
os.makedirs(root + "/x y/z/raw/main")
shutil.copy(root + "/TensorFold/Qwen3.8-27B-MLX-4bit/raw/main/config.json", root + "/x y/z/raw/main/config.json")
F
out=$(STARTDGX_HF_BASE=$badhf s hf search qwen --json); same "$(printf '%s' "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" 4
ok $? "a listing id that isn't an OWNER/NAME repo name is skipped, not fetched"
out=$(hf qwen); same "$(printf '%s\n' "$out" | wc -l)" 4 && ! printf '%s' "$out" | grep -q '^[[{]'; ok $? "the human output is one row per line"
printf '%s\n' "$out" | grep -q '^TensorFold/Qwen3.8-27B-MLX-4bit  27.4B  15.0 GiB  apache-2.0  Qwen/Qwen3.8-27B$'; ok $? "a row reads repo, parameters, weights size, license, base model"
printf '%s\n' "$out" | grep -q '^daguoagi/.*  Qwen/Qwen3.8-27B  \[abliterated\]$'; ok $? "and a derivative ends with its label"
printf '%s' "$out" | grep -qi 'fit'; ok $((!$?)) "no row claims a fit (ADR 0001)"
empty=$tmp/hf-empty; mkdir -p "$empty/api"; echo '[]' >"$empty/api/models.json"
out=$(STARTDGX_HF_BASE=$empty s hf search nothing 2>&1); ok $? "a search with no results succeeds"
same "$out" "No known-family MLX 4-bit repos matched"; ok $? "and says there were none"
out=$(STARTDGX_HF_BASE=http://127.0.0.1:9 s hf search qwen 2>&1); ok $((!$?)) "an unreachable Hugging Face fails"
same "$out" "Error: Can't reach Hugging Face: check the network"; ok $? "and says it is offline, not that nothing matched"
same "$(STARTDGX_HF_BASE=http://127.0.0.1:9 s hf search qwen --json 2>/dev/null)" ""; ok $? "and prints no list, not even an empty one"
python3 - "$tmp/hf-limit.port" <<'F' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
  def do_GET(self):
    self.send_response(429); self.send_header("Retry-After", "150"); self.end_headers()
  def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_port)); srv.handle_request()
F
limiter=$!; until [ -s "$tmp/hf-limit.port" ]; do sleep 0.1; done
out=$(STARTDGX_HF_BASE=http://127.0.0.1:$(cat "$tmp/hf-limit.port") s hf search qwen 2>&1); ok $((!$?)) "a rate-limited search fails"
same "$out" "Error: Hugging Face is limiting requests, try again in 3 minutes"; ok $? "and says when to try again"
wait $limiter
gt() { [ "$1" -gt "$2" ]; }
# cache, parallelism cap, and a broken repo, against a counting local server (hf-srv.py logs each request path)
cat >"$tmp/hf-srv.py" <<'F'
import http.server, os, sys, threading, time
root, log = sys.argv[1], sys.argv[2]
lock, state = threading.Lock(), {"now": 0, "max": 0}
class H(http.server.BaseHTTPRequestHandler):
  def do_GET(self):
    path = self.path.split("?")[0].strip("/")
    with lock:
      state["now"] += 1; state["max"] = max(state["max"], state["now"])
      open(log, "a").write(path + "\n"); open(log + ".max", "w").write(str(state["max"]))
    time.sleep(0.15 if path.endswith("config.json") else 0)
    with lock: state["now"] -= 1
    if path.endswith("BROKEN/m/raw/main/config.json"):
      self.send_response(500); self.end_headers(); return
    f = os.path.join(root, path + ("" if path.endswith(".json") else ".json"))
    if not os.path.exists(f):
      self.send_response(404); self.end_headers(); return
    body = open(f, "rb").read()
    self.send_response(200); self.end_headers(); self.wfile.write(body)
  def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[3], "w").write(str(srv.server_port))
threading.Timer(120, lambda: os._exit(0)).start()
srv.serve_forever()
F
many=$tmp/hf-many; mkdir -p "$many/api"
python3 - "$many" <<'F'
import json, sys, os
root = sys.argv[1]
ids = ["BROKEN/m"] + [f"o{i}/m" for i in range(24)]
json.dump([{"id": i} for i in ids], open(f"{root}/api/models.json", "w"))
for i in ids:
  os.makedirs(f"{root}/{i}/raw/main", exist_ok=True)
  json.dump({"architectures": ["Qwen3_5ForConditionalGeneration"], "quantization": {"mode": "affine", "bits": 4}}, open(f"{root}/{i}/raw/main/config.json", "w"))
F
python3 "$tmp/hf-srv.py" "$many" "$tmp/hf-log" "$tmp/hf-srv.port" & hfsrv=$!
until [ -s "$tmp/hf-srv.port" ]; do sleep 0.1; done
hs() { XDG_CACHE_HOME=$tmp/hf-cache STARTDGX_HF_NOW=$hnow STARTDGX_HF_BASE=http://127.0.0.1:$(cat "$tmp/hf-srv.port") s hf search "$@"; }
hnow=1000000; out=$(hs many --json); ok $? "a search where one repo's config fetch errors succeeds"
same "$(printf '%s' "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" 24; ok $? "and the other repos are all listed"
peak=$(cat "$tmp/hf-log.max"); gt "$peak" 1 && gt 9 "$peak"; ok $? "the repos' configs are fetched in parallel, at most 8 at a time"
before=$(wc -l <"$tmp/hf-log")
hnow=$((hnow + 3599)); out2=$(hs many --json); same "$out2" "$out"; ok $? "a repeat search within the hour gives the same rows"
same "$(wc -l <"$tmp/hf-log")" "$before"; ok $? "and makes no network request"
hs other --json >/dev/null; after=$(wc -l <"$tmp/hf-log"); gt "$after" "$before"; ok $? "another query is not served from the cache"
before=$(wc -l <"$tmp/hf-log"); hnow=$((hnow + 3601)); hs many --json >/dev/null
after=$(wc -l <"$tmp/hf-log"); gt "$after" "$before"; ok $? "after an hour the same query goes to the network again"
kill "$hfsrv" 2>/dev/null; wait "$hfsrv" 2>/dev/null
out=$(STARTDGX_HF_BASE=http://127.0.0.1:9 ds hf search qwen --json); ok $? "demo hf search ignores STARTDGX_HF_BASE and serves the bundled fixtures"
same "$(printf '%s' "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" 4; ok $? "with the same rows"
# storage and move in demo mode: a USB disk and where each model is, kept in the demo state, and nothing run.
dj 'd["store"] is None and [x["mount"] for x in d["disks"]] == ["/media/demo/usb"] and d["disks"][0]["usable"] and all(m["location"] == "nvme" for m in d["models"]) and len(d["models"]) == 3' storage $a --json
ok $? "demo storage lists a USB disk, no store, and every set-up model on the NVMe"
out=$(ds move $a $abl --to usb 2>&1); ok $((!$?)) "demo move refuses without a store"
same "$out" "Error: No model store is set; set one with: startdgx storage $a --set PATH"; ok $? "and says how to set one"
ds storage $a --set /media/demo/usb/startdgx-models; ok $? "demo storage --set takes a folder on the USB disk"
ds storage $a --set /tmp/elsewhere >/dev/null 2>&1; ok $((!$?)) "and refuses one that isn't on it"
dj 'd["store"] == {"path": "/media/demo/usb/startdgx-models", "present": True}' storage $a --json; ok $? "then names the store"
out=$(ds move $a $qwen --to usb 2>&1); same "$out" "Error: $qwen is running; stop it first"; ok $? "demo move refuses a running model"
out=$(ds move $a $abl --to usb); echo "$out" | grep -q "^$abl: on the store ("; ok $? "demo move --to usb moves a stopped model"
dj '{m["id"]: m["location"] for m in d["models"]}["'$abl'"] == "usb"' storage $a --json; ok $? "and storage says so"
out=$(ds storage $a --unset 2>&1); ok $((!$?)) "demo storage --unset refuses while a model is on the store"
out=$(ds move $a $abl --to nvme); echo "$out" | grep -q "^$abl: on the internal disk ("; ok $? "demo move --to nvme brings it back"
dj '{m["id"]: m["location"] for m in d["models"]}["'$abl'"] == "both"' storage $a --json; ok $? "to both disks"
ds storage $a --unset; ok $? "demo storage --unset forgets the store"
ds storage $a --set /media/demo/usb/startdgx-models; ds move $a $abl --to usb >/dev/null; ds delete $a $abl >/dev/null
python3 -c 'import json,sys; sys.exit("'$abl'" in json.load(open(sys.argv[1]))["hosts"]["spark-a"]["storage"]["locations"])' "$tmp/state/startdgx-demo/state.json"; ok $? "demo delete forgets where the model was"
same() { [ "$1" = "$2" ]; }
# destination: where a model's files should end up, chosen before the first download and kept on this computer (nothing is sent to a machine).
want=$(ds destination $a some-model); same "$want" nvme; ok $? "destination: internal disk by default"
ds destination $a some-model --to usb >/dev/null; ok $? "destination --to usb records the choice"
want=$(ds destination $a some-model --json); same "$want" '{"to": "usb"}'; ok $? "and reads it back"
want=$(ds destination $a --json); same "$want" '{"some-model": "usb"}'; ok $? "without a model it lists the machine's choices"
ds destination $a some-model --to nvme >/dev/null; want=$(ds destination $a --json); same "$want" '{}'; ok $? "--to nvme forgets it"
ds destination $a 'Bad Id' >/dev/null 2>&1; ok $((!$?)) "destination refuses what can't be a recipe id"
# recipe draft: a complete user recipe for a repo, written from the Hugging Face API alone (no model, no host unless --host
# checks the id against the host's recipes), with the pinned commit, the license and one drafted variant (ADR 0001).
drafts=$tmp/drafts
draft() { STARTDGX_HF_BASE=$here/demo/hf s recipe draft --out "$drafts" "$@"; }
dd() { local cond=$1; shift; draft "$@" --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ($cond))"; }
out=$(draft $tf); ok $? "recipe draft writes a recipe"
de="$tmp/drafts-est"; STARTDGX_HF_BASE=$here/demo/hf s recipe draft $tf --id est-demo --estimated --out "$de" --json >"$tmp/est.json"; ok $? "recipe draft --estimated writes a recipe"
python3 - "$tmp/est.json" "$de/est-demo.toml" <<'F'
import json, sys, tomllib
d = json.load(open(sys.argv[1]))
t = tomllib.load(open(sys.argv[2], "rb"))
sys.exit(not (d["source"] == "estimated" and t["variant"][0]["source"] == "estimated" and d["placeholder_gib"] > 0 and "guess" in t["summary"]))
F
ok $? "--estimated makes the variant estimated, with a guess from the weights said in the summary"
present "$drafts/qwen3.8-27b-mlx-4bit-tensorfold.toml"; ok $? "named for the repo, owner dropped, slugified, with -tensorfold appended"
python3 - "$drafts/qwen3.8-27b-mlx-4bit-tensorfold.toml" <<'F'
import sys, tomllib
r = tomllib.load(open(sys.argv[1], "rb"))
a = r["artifacts"]
v = r["variant"]
gib = -(-16074529674 * 10 // 2**30) / 10
ok = (r["runtime"] == "tensorfold" and r["name"] and r["summary"] and len(a) == 1 and len(v) == 1
      and r["hardware"] == [{"gpu": "nvidia-gb10"}]
      and a[0] == {"repo": "TensorFold/Qwen3.8-27B-MLX-4bit", "revision": "948c129a6ba97f159b648637d7b54f8f5eb3c61a", "license": "apache-2.0",
                   "files": ["*.safetensors", "*.json", "chat_template.jinja"], "dest": "target", "model": "."}
      and v[0]["source"] == "drafted" and v[0]["peak_ram_gib"] == gib and v[0]["peak_gpu_gib"] == gib and v[0]["ctx"] > 0)
sys.exit(not ok)
F
ok $? "it has the TensorFold artifact block of the curated recipes, the full commit sha, the license, and one drafted variant sized to the weights"
draft $vl --id vision-draft >/dev/null; ok $? "a repo with a vision_config drafts"
python3 - "$drafts/vision-draft.toml" <<'F'
import sys, tomllib
r = tomllib.load(open(sys.argv[1], "rb"))
sys.exit(not (r["input"] == ["text", "image"] and r["server"] == {"args": ["--vision", "--vision-max-images", "50"]}))
F
ok $? "and sets the image input and the server arguments that load the vision tower, as the curated vision recipe does"
python3 - "$drafts/qwen3.8-27b-mlx-4bit-tensorfold.toml" <<'F'
import sys, tomllib
r = tomllib.load(open(sys.argv[1], "rb"))
sys.exit("input" in r or "server" in r)
F
ok $? "a text-only draft sets neither"
dd 'd == {"ok": True, "id": "qwen3.8-draft", "repo": "TensorFold/Qwen3.8-27B-MLX-4bit", "path": "'"$drafts"'/qwen3.8-draft.toml", "revision": "948c129a6ba97f159b648637d7b54f8f5eb3c61a", "license": "apache-2.0", "weights_bytes": 16074529674, "placeholder_gib": 15.0, "source": "drafted", "warnings": [], "judgement": [], "name": "Qwen3.8 27B", "ctx": 8192, "replaces_draft": False}' $tf --id qwen3.8-draft
ok $? "--json gives {ok, id, repo, path, revision, license, weights_bytes, placeholder_gib, source, warnings, name, ctx}, and --id names the file"
present "$drafts/qwen3.8-draft.toml"; ok $? "--id picks the id as given"
printf '%s\n' "$out" | grep -q 'apache-2.0' && printf '%s' "$out" | grep -qi 'drafted'; ok $? "the human output shows the license and that it is drafted"
printf '%s' "$out" | grep -qi 'warning'; ok $((!$?)) "a permissive license warns of nothing"
printf '%s' "$out" | grep -q 'recipe add'; ok $? "and says how to add it"
draft $tf >/dev/null 2>&1; ok $? "a draft startdgx wrote and nobody edited is replaced by the next try"
printf '# mine\n' >>"$drafts/qwen3.8-27b-mlx-4bit-tensorfold.toml"
out=$(draft $tf 2>&1); ok $((!$?)) "a draft the person edited is never overwritten"
printf '%s' "$out" | grep -q -- '--id'; ok $? "and the clash asks for --id"
grep -q '^# mine$' "$drafts/qwen3.8-27b-mlx-4bit-tensorfold.toml"; ok $? "and keeps their edit"
: >"$drafts/hand-made.toml"
draft $tf --id hand-made >/dev/null 2>&1; ok $((!$?)) "a file startdgx never wrote is never overwritten"
eng=$FAKE_HOST/home/.local/share/omarchy-local-ai; mkdir -p "$eng"
# A host engine that lists two recipes and, while $HOME/reject exists, rejects every validate.
cat >"$eng/omarchy-local-ai" <<'F'
#!/bin/sh
if [ "$2" = validate ] && [ -e "$HOME/reject" ]; then echo "recipes/x: rejected by the engine"; exit 1; fi
echo '[{"id":"mine","user":true},{"id":"qwen3.8-27b-tensorfold"}]'
F
chmod +x "$eng/omarchy-local-ai"
s add me@dgx >/dev/null 2>&1
out=$(draft $tf --host me@dgx --id mine 2>&1); ok $((!$?)) "an id the host already has fails"
printf '%s' "$out" | grep -q "'mine'.*--id\|--id" && printf '%s' "$out" | grep -q mine; ok $? "naming the id and asking for --id"
s add me@dgx >/dev/null 2>&1; : >"$FAKE_LOG"
draft $tf --host me@dgx --id fresh-one >/dev/null; ok $? "an id the host doesn't have passes the host check"
touch "$FAKE_HOST/home/reject"
out=$(draft $tf --host me@dgx --id vfail 2>&1); ok $((!$?)) "a draft the host's engine rejects fails"
printf '%s' "$out" | grep -q 'rejected by the engine'; ok $? "with the engine's errors"
none_of "$drafts/vfail.toml"; ok $? "and the file is removed, so a retry is not blocked"
rm -f "$FAKE_HOST/home/reject"
draft $tf --host me@dgx --id vfail >/dev/null; ok $? "the retry drafts it"
out=$(draft --host me@dgx --id panel-order --json -- $tf 2>&1); ok $? "the panel's argument order (options, then -- and the repo) drafts with the host check"
printf '%s' "$out" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['ok'] and d['source'] == 'drafted' and d['id'] == 'panel-order'))"; ok $? "and prints the JSON the panel parses"
dd '"license" in d and d["warnings"] and "other" in d["warnings"][0]' LiquidAI/LFM2.5-24B-A2B-MLX-4bit --id lfm-a
ok $? "a restrictive license warns and still writes the draft"
dd 'd["license"] == "unknown" and d["warnings"] and "unknown" in d["warnings"][0]' someone/Gemma-4-31B-uncensored-MLX-4bit --id gemma-a
ok $? "an unknown license is written as unknown and warns"
lichf=$tmp/hf-lic; cp -r "$here/demo/hf" "$lichf"
for lic in 'x"
name = "evil' 'apache-2.0 plus a very long explanation that is not a license identifier at all, which a card can hold' '🙂-license' 'Apache-2.0'; do
  python3 - "$lichf/api/models/TensorFold/Qwen3.8-27B-MLX-4bit.json" "$lic" <<'F'
import json, sys
d = json.load(open(sys.argv[1])); d["cardData"]["license"] = sys.argv[2]; json.dump(d, open(sys.argv[1], "w"))
F
  rm -f "$tmp/lic.toml"; STARTDGX_HF_BASE=$lichf s recipe draft $tf --id lic --out "$tmp/lic" --json >"$tmp/lic.json"
  python3 - "$tmp/lic/lic.toml" "$tmp/lic.json" "$lic" <<'F'
import json, sys, tomllib
t = tomllib.load(open(sys.argv[1], "rb")); j = json.load(open(sys.argv[2]))
good = sys.argv[3] == "Apache-2.0"
sys.exit(not (len(t["artifacts"]) == 1 and t["name"] != "evil" and t["artifacts"][0]["license"] == (sys.argv[3] if good else "unknown")
              and bool(j["warnings"]) == (not good)))
F
  ok $? "license text from a card ($(printf '%s' "$lic" | head -c 12 | tr '\n' ' ')...) is $([ "$lic" = Apache-2.0 ] && echo kept || echo 'written as unknown with a warning'), and the draft is valid TOML"
  rm -rf "$tmp/lic"
done
grep -q '^license = "unknown"' "$drafts/gemma-a.toml"; ok $? "so the engine's non-empty license rule holds"
out=$(draft someone/Qwen3.8-27B-gated-MLX-4bit 2>&1); ok $((!$?)) "a gated repo is refused"
printf '%s' "$out" | grep -qi gated; ok $? "saying it is gated"
for r in someone/Mystery-70B-MLX-4bit someone/Qwen3.8-27B-MLX-8bit someone/Qwen3.8-27B-bf16 someone/Broken-Config-MLX-4bit someone/No-Config-MLX-4bit nobody/Missing-MLX-4bit; do
  draft "$r" --id refused >/dev/null 2>&1; ok $((!$?)) "$r is outside the Find checks and refused"
done
none_of "$drafts/refused.toml"; ok $? "a refusal writes nothing"
for r in notarepo ../x/y a/b/c -x/y; do draft -- "$r" >/dev/null 2>&1; ok $((!$?)) "'$r' is not an OWNER/NAME repo"; done
draft $tf --id Not_An_Id >/dev/null 2>&1; ok $((!$?)) "an --id that can't be a recipe id is refused"
out=$(STARTDGX_HF_BASE=http://127.0.0.1:9 s recipe draft $tf --out "$drafts" 2>&1); ok $((!$?)) "offline fails"
printf '%s' "$out" | grep -q "Can't reach Hugging Face"; ok $? "saying so"
# The engine's own validation, when a checkout of the fork is there: a draft passes, as a user recipe named for its id.
if [ -x "$engine_checkout/omarchy-local-ai" ] && [ -f "$engine_checkout/agent_local.py" ]; then
  for f in qwen3.8-27b-mlx-4bit-tensorfold lfm-a gemma-a; do
    out=$("$engine_checkout/omarchy-local-ai" recipe validate "$drafts/$f.toml" 2>&1); ok $? "the engine's own recipe validate accepts the draft $f${out:+ ($out)}"
  done
  d2=$tmp/drafts-clash; STARTDGX_HF_BASE=$here/demo/hf s recipe draft $tf --id qwen3.8-27b-tensorfold --out "$d2" >/dev/null
  "$engine_checkout/omarchy-local-ai" recipe validate "$d2/qwen3.8-27b-tensorfold.toml" 2>&1 | grep -q 'clashes with the curated'; ok $? "and the engine rejects a draft whose id clashes with a curated recipe, as the contract says"
else
  ok 0 "skipped the engine contract test: no fork checkout (set STARTDGX_ENGINE)"
fi
# Demo mode: the same, on the bundled fixtures, in the demo's state folder, and never the network or a process.
ddraft() { local cond=$1; shift; STARTDGX_HF_BASE=http://127.0.0.1:9 ds recipe draft "$@" --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ($cond))"; }
ddraft 'd["id"] == "qwen3.8-27b-mlx-4bit-tensorfold" and d["source"] == "drafted" and d["path"].startswith("'"$tmp"'/state/startdgx-demo/")' $tf
ok $? "demo recipe draft serves the bundled fixtures, ignores STARTDGX_HF_BASE, and writes under the demo's state folder"
ds recipe draft $tf >/dev/null 2>&1; ok $? "and an unedited demo draft is replaced by the next try"
ds recipe draft $tf --host $a --id demo-checked >/dev/null; ok $? "a demo draft for a machine passes the demo engine's validation"
printf '# mine\n' >>"$tmp/state/startdgx-demo/drafts/demo-checked.toml"; ds recipe draft $tf --host $a --id demo-checked >/dev/null 2>&1; ok $((!$?)) "and an edited demo draft is not overwritten"
ds recipe draft $tf --host $a --id "$nem" >/dev/null 2>&1; ok $((!$?)) "a demo machine's curated recipe id is a clash"
# a recipe of yours that is only a draft is replaced by adding again; one that holds more (estimated numbers, a curated recipe) is not
ds recipe add $a "$rdir/my-draft-70b.toml" >/dev/null; ds recipe add $a "$rdir/my-estimate-14b.toml" >/dev/null
ds recipe draft $tf --host $a --id my-draft-70b --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['ok'] and d['replaces_draft'] is True))"; ok $? "a draft of yours already on the machine is replaced, and the result says so"
ds recipe draft $tf --host $a --id my-estimate-14b >/dev/null 2>"$tmp/est.err"; ok $((!$?)) "a recipe of yours with estimated numbers is not replaced"
grep -q "remove it first in Add recipe" "$tmp/est.err"; ok $? "and the refusal says how to go on"
ds recipe remove $a my-draft-70b >/dev/null; ds recipe remove $a my-estimate-14b >/dev/null
# tensorfold list / draft: tensorfold.dev's catalog for one DGX Spark, read-only, with a drafted recipe from an entry (its memory is
# the catalog's estimate, so the variant is drafted and never fits until measured, ADR 0001).
dtf() { local cond=$1; shift; ds tensorfold "$@" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not ($cond))"; }
dtf '[r["id"] for r in d["recipes"]] == ["lfm2.5-24b-a2b", "qwen3.6-35b-a3b", "odd-link", "mia-27b", "too-new", "exl3-model"] and d["first_look"] is True' list --json
ok $? "tensorfold list: the entries with a Spark deployment, in order (a Mac-only entry is left out)"
dtf '{r["id"]: r["draftable"] for r in d["recipes"]} == {"lfm2.5-24b-a2b": True, "qwen3.6-35b-a3b": True, "odd-link": False, "mia-27b": False, "too-new": False, "exl3-model": False} and d["recipes"][2]["repo"] is None' list --json
ok $? "an MLX 4-bit or NVFP4 entry with a pinned Hugging Face commit can be drafted (an MTP drafter is left out), and the others can't"
dtf '[r["reason"] for r in d["recipes"][2:]] == ["no pinned Hugging Face checkpoint", "needs Mia Lab'"'"'s own TensorFold image, which the engine doesn'"'"'t run", "needs TensorFold 9.0.0; the engine runs 1.3.8", "EXL3 4-bit doesn'"'"'t run on the engine'"'"'s TensorFold 1.3.8"]' list --json
ok $? "each says why: no checkpoint, an image of its maker's own, a newer TensorFold, a format the engine's TensorFold doesn't serve"
dtf 'd["recipes"][0]["estimate_gb"] == 24 and d["recipes"][2]["estimate_gb"] is None' list --json
ok $? "the catalog's estimate is carried as an estimate, and a missing one stays missing"
ds tensorfold draft lfm2.5-24b-a2b --json | python3 -c "
import json,sys,tomllib
d=json.load(sys.stdin); r=tomllib.load(open(d['path'],'rb')); v=r['variant'][0]
sys.exit(not (d['source']=='drafted' and r['artifacts'][0]['revision']=='0f74678ad5062e607c5469c35151dc6fcbd966b6' and v['source']=='drafted' and v['peak_ram_gib']==24 and 'estimate of 24 GB' in r['summary'] and '# MLX 4-bit export.' in open(d['path']).read()))"
ok $? "tensorfold draft pins the catalog's commit, takes its estimate as the drafted placeholder and says so, and names the entry's format"
dtf '{r["id"]: r["settings"] is not None for r in d["recipes"]} == {"lfm2.5-24b-a2b": True, "qwen3.6-35b-a3b": False, "odd-link": False, "mia-27b": False, "too-new": False, "exl3-model": False} and d["recipes"][0]["settings"]["contexts"] == [8192, 16384, 32768] and d["recipes"][0]["settings"]["defaults"] == {"context": 8192, "parallel": 1, "input": "text"}' list --json
ok $? "an entry carries the choices it offers (context, requests, input), validated, or none"
ds tensorfold draft lfm2.5-24b-a2b --context 32768 --parallel 2 --input images --id custom-lfm --out "$tmp/tfc" --json | python3 -c "
import json,sys,tomllib
d=json.load(sys.stdin); r=tomllib.load(open(d['path'],'rb'))
sys.exit(not (d['ctx']==32768 and r['variant'][0]['ctx']==32768 and r['server']['args']==['--parallel','2','--vision','--vision-max-images','50'] and r['input']==['text','image'] and 'context 32768' in r['summary'] and r['variant'][0]['source']=='drafted'))"
ok $? "tensorfold draft takes the context, the requests at once and the input, as the recipe's variant, server args and input"
ds tensorfold draft lfm2.5-24b-a2b --parallel 1 --id plain-lfm --out "$tmp/tfc" --json | python3 -c "
import json,sys,tomllib
d=json.load(sys.stdin); r=tomllib.load(open(d['path'],'rb'))
sys.exit(not (d['ctx']==8192 and 'server' not in r and 'input' not in r))"
ok $? "the entry's own defaults add nothing"
ds tensorfold draft lfm2.5-24b-a2b --context 4096 --out "$tmp/tfc" >/dev/null 2>"$tmp/ctx.err"; ok $((!$?)) "a context the entry doesn't offer is refused"
grep -q "offers context 8192, 16384, 32768" "$tmp/ctx.err"; ok $? "and the refusal lists what it offers"
ds tensorfold draft odd-link --parallel 2 >/dev/null 2>&1; ok $((!$?)) "a choice on an entry that offers none is refused"
# --estimated: the list's own estimate is the variant's numbers (confirmed by the person's add), and an entry without one stays drafted
ds tensorfold draft lfm2.5-24b-a2b --estimated --id est-lfm --out "$tmp/tfe" --json | python3 -c "
import json,sys,tomllib
d=json.load(sys.stdin); r=tomllib.load(open(d['path'],'rb')); v=r['variant'][0]
sys.exit(not (d['source']=='estimated' and v['source']=='estimated' and v['peak_ram_gib']==24 and 'not measured' in r['summary']))"
ok $? "tensorfold draft --estimated writes the list's estimate as an estimated variant"
ds tensorfold draft odd-link --estimated --out "$tmp/tfe" >/dev/null 2>&1; ok $((!$?)) "and still refuses an entry that can't be drafted"
ds tensorfold draft lfm2.5-24b-a2b --id plain-est --out "$tmp/tfe" --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not d['source']=='drafted')"
ok $? "without --estimated the variant is still drafted, which must be measured (ADR 0001)"
# the record of what a machine was given, and "outdated" once the list has moved on
rm -f "$tmp/state/startdgx-demo/tensorfold-added.json"
ds tensorfold draft lfm2.5-24b-a2b --host $a --context 16384 --parallel 2 --id rec-lfm --out "$tmp/tfc2" >/dev/null
python3 - "$tmp/state/startdgx-demo/tensorfold-added.json" "$a" <<'F'
import json, sys
r = json.load(open(sys.argv[1]))[sys.argv[2]]["rec-lfm"]
sys.exit(not (r["entry"] == "lfm2.5-24b-a2b" and r["revision"] == "0f74678ad5062e607c5469c35151dc6fcbd966b6" and r["context"] == 16384 and r["parallel"] == 2 and r["input"] == "text"))
F
ok $? "tensorfold draft --host records the entry, commit and choices it gave the machine (the defaults for the rest)"
dtf 'd["recipes"][0]["outdated"] is False' list --host $a --json
ok $? "an entry still at the commit the machine got isn't outdated"
python3 - "$tmp/state/startdgx-demo/tensorfold-added.json" "$a" <<'F'
import json, sys
d = json.load(open(sys.argv[1])); d[sys.argv[2]]["rec-lfm"]["revision"] = "a" * 40; json.dump(d, open(sys.argv[1], "w"))
F
dtf 'd["recipes"][0]["outdated"] is True and d["recipes"][0]["added"]["recipe_id"] == "rec-lfm" and d["recipes"][0]["added"]["context"] == 16384 and d["recipes"][1]["added"] is None' list --host $a --json
ok $? "one the list has moved on from is outdated, with what the machine was given, and the others have nothing added"
dtf 'all(r["added"] is None and r["outdated"] is False for r in d["recipes"])' list --json
ok $? "and without a machine, nothing is marked"
# an update may replace a recipe of yours that was measured or estimated; without --replace it is refused
ds recipe add $a "$rdir/my-estimate-14b.toml" >/dev/null
ds tensorfold draft lfm2.5-24b-a2b --host $a --id my-estimate-14b --out "$tmp/tfc2" >/dev/null 2>&1; ok $((!$?)) "a recipe with estimated numbers isn't replaced by a plain add"
ds tensorfold draft lfm2.5-24b-a2b --host $a --id my-estimate-14b --replace --out "$tmp/tfc2" --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['ok'] and d['replaces_draft'] is True))"; ok $? "but --replace does, for an update"
ds recipe remove $a my-estimate-14b >/dev/null
ds tensorfold draft lfm2.5-24b-a2b --host $a --id "$nem" --replace --out "$tmp/tfc2" >/dev/null 2>&1; ok $((!$?)) "--replace never takes a curated recipe"
ds tensorfold draft qwen3.6-35b-a3b >/dev/null 2>&1; ok $((!$?)) "tensorfold draft refuses a format the runtime isn't pinned for"
ds tensorfold draft odd-link >/dev/null 2>&1; ok $((!$?)) "and an entry with no pinned checkpoint"
ds tensorfold draft mac-only >/dev/null 2>&1; ok $((!$?)) "and one the list has no Spark deployment for"
tfs=$tmp/tf-state; tfc=$tmp/tf-catalog.json
python3 - "$here/demo/tensorfold/catalog.json" "$tfc" <<'F'
import json, sys
d = json.load(open(sys.argv[1]))
d["records"][0]["name"] = "Evil\x1b[31m name\nsecond line"
json.dump(d, open(sys.argv[2], "w"))
F
tfl() { STARTDGX_TENSORFOLD_CATALOG=$tfc XDG_STATE_HOME=$tfs s tensorfold "$@"; }
tfl list --update | grep -q "Saved this look"; ok $? "tensorfold list --update saves the look"
tfl list | grep -q "Evil\[31m namesecond line"; ok $? "a third party's name is printed as one line without control characters"
python3 - "$tfc" <<'F'
import json, sys
d = json.load(open(sys.argv[1]))
d["records"][0]["deployments"]["dgx-spark"]["checkpoint"] = "https://huggingface.co/LiquidAI/LFM2.5-24B-A2B-MLX-4bit/tree/" + "b" * 40
d["records"].append({"id": "brand-new", "name": "Brand New", "deployments": {"dgx-spark": {"format": "MLX 4-bit", "estimateGB": 5, "checkpoint": "https://huggingface.co/x/y/tree/" + "c" * 40}}})
json.dump(d, open(sys.argv[1], "w"))
F
tfl list --json | python3 -c "import json,sys; d=json.load(sys.stdin); st={r['id']: r['status'] for r in d['recipes']}; sys.exit(not (st == {'lfm2.5-24b-a2b': 'changed', 'qwen3.6-35b-a3b': '', 'odd-link': '', 'mia-27b': '', 'too-new': '', 'exl3-model': '', 'brand-new': 'new'} and d['first_look'] is False))"
ok $? "a later look says which entries are new and which are pinned to another commit"
echo '{"schemaVersion": 2, "records": []}' >"$tmp/tf-bad.json"; STARTDGX_TENSORFOLD_CATALOG=$tmp/tf-bad.json s tensorfold list >/dev/null 2>&1; ok $((!$?)) "a list in another schema version is refused"
STARTDGX_TENSORFOLD_CATALOG=http://127.0.0.1:9 s tensorfold list 2>&1 | grep -q "Can't reach tensorfold.dev"; ok $? "tensorfold list offline says so"
ds recipe draft someone/Qwen3.8-27B-gated-MLX-4bit >/dev/null 2>&1; ok $((!$?)) "demo refuses a gated repo"
# recipe author: the draft, then (when it needs judgement, or --agent) a terminal running the configured agent command with the
# authoring brief. The agent is a stub here; no real agent or machine runs.
brief=$here/recipe-authoring-brief.txt
present "$brief"; ok $? "the authoring brief is a plain-text file at the plugin root, which the installer copies (it drops docs/ and *.md)"
for rule in 'RECIPE RULES' 'recipe validate' 'recipe add' 'recipe measure' 'recipe confirm' 'numbers come only from' \
  'go-ahead before every download' 'before every measuring run' '--yes' 'stop after three draft-and-measure rounds' 'never counts as fitting'; do
  grep -qi -- "$rule" "$brief"; ok $? "the brief says: $rule"
done
authordir=$tmp/authors
author() { STARTDGX_HF_BASE=$here/demo/hf s recipe author --out "$authordir" "$@"; }
launched_author() { : >"$FAKE_LAUNCH"; author "$@" >/dev/null 2>&1; cat "$FAKE_LAUNCH"; }
: >"$FAKE_LAUNCH"; out=$(author me@dgx $tf --id author-simple 2>&1); ok $? "recipe author drafts"
present "$authordir/author-simple.toml"; ok $? "and writes the draft"
same "$(cat "$FAKE_LAUNCH")" ""; ok $? "a simple draft starts no agent"
printf '%s' "$out" | grep -q -- '--agent'; ok $? "and says how to ask for one"
launched_author me@dgx $tf --id author-asked --agent >"$tmp/l1"; same "$(head -1 "$tmp/l1")" 1; ok $? "--agent opens one terminal command on a simple draft"
tail -n +2 "$tmp/l1" | grep -q '^claude '; ok $? "which runs the default agent command, claude"
tail -n +2 "$tmp/l1" | grep -q 'RECIPE RULES'; ok $? "carrying the authoring brief"
tail -n +2 "$tmp/l1" | grep -q "$authordir/author-asked.toml"; ok $? "and the draft's path"
tail -n +2 "$tmp/l1" | grep -q 'TensorFold/Qwen3.8-27B-MLX-4bit'; ok $? "and the repo"
tail -n +2 "$tmp/l1" | grep -q 'me@dgx'; ok $? "and the host"
mkdir -p "$XDG_CONFIG_HOME/startdgx"; printf '{"agent_command": "my-agent --flag \\"two words\\""}\n' >"$XDG_CONFIG_HOME/startdgx/config.json"
launched_author me@dgx $tf --id author-cfg --agent >"$tmp/l2"; tail -n +2 "$tmp/l2" | grep -q "^my-agent --flag 'two words' "; ok $? "the agent command is configurable in config.json (quoted words stay whole)"
tail -n +2 "$tmp/l2" | grep -q '^claude'; ok $((!$?)) "and replaces the default"
printf '{"agent_command": 5}\n' >"$XDG_CONFIG_HOME/startdgx/config.json"; author me@dgx $tf --id author-bad --agent >/dev/null 2>&1; ok $((!$?)) "an agent_command that isn't a string is refused"
rm -f "$XDG_CONFIG_HOME/startdgx/config.json"
author me@dgx $tf --id author-twice >/dev/null; author me@dgx $tf --id author-twice >/dev/null 2>&1; ok $((!$?)) "recipe author never replaces a draft: an agent may have edited it"
printf '{"agent_command": "no-such-agent-xyz"}\n' >"$XDG_CONFIG_HOME/startdgx/config.json"
author me@dgx $tf --id author-lf --agent --here >/dev/null 2>&1 </dev/null; ok $((!$?)) "an agent that can't start fails"
none_of "$authordir/author-lf.toml"; ok $? "and leaves no draft behind, so a retry is not blocked"
rm -f "$XDG_CONFIG_HOME/startdgx/config.json"
for r in "TensorFold/Qwen3.8-27B-Drafter-MLX-4bit drafter" "TensorFold/Qwen3.8-27B-Yarn-MLX-4bit server"; do
  read -r jrepo jwhy <<<"$r"
  launched_author me@dgx "$jrepo" --id "author-$jwhy" >"$tmp/l3"; same "$(head -1 "$tmp/l3")" 1; ok $? "$jrepo needs judgement: an agent starts by itself"
  tail -n +2 "$tmp/l3" | grep -qi "$jwhy"; ok $? "and the prompt says why ($jwhy)"
done
author me@dgx $tf --id author-json --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['ok'] and d['judgement'] == [] and d['agent'] is False))"; ok $? "--json gives the draft, its judgement reasons and whether an agent would start"
author me@dgx $vl --id author-j2 --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['judgement'] == [] and d['agent'] is False))"; ok $? "a vision draft needs no judgement: no agent"
: >"$FAKE_LAUNCH"; author me@dgx someone/Qwen3.8-27B-gated-MLX-4bit --agent >/dev/null 2>&1; ok $((!$?)) "a refused repo fails"
same "$(cat "$FAKE_LAUNCH")" ""; ok $? "and starts no agent"
# A stub agent stands in for the real one in every --here case (without it the first one starts whichever agent is on PATH: 16 s, and a real agent).
mkdir -p "$tmp/agentbin"
cat >"$tmp/agentbin/stub-agent" <<'F'
#!/bin/sh
printf '%s\n' "$#" >"$FAKE_AGENT_OUT"
F
chmod +x "$tmp/agentbin/stub-agent"
printf '{"agent_command": "stub-agent"}\n' >"$XDG_CONFIG_HOME/startdgx/config.json"
: >"$FAKE_LAUNCH"; PATH=$tmp/agentbin:$PATH FAKE_AGENT_OUT=$tmp/agent0.out author me@dgx $tf --id author-here --agent --here >/dev/null 2>&1 </dev/null; same "$(cat "$FAKE_LAUNCH")" ""; ok $? "--here runs the agent in this terminal, not a new one"
PATH=$tmp/agentbin:$PATH FAKE_AGENT_OUT=$tmp/agent.out author me@dgx $tf --id author-here2 --agent --here >/dev/null 2>&1 </dev/null
same "$(cat "$tmp/agent.out" 2>/dev/null)" 1; ok $? "the agent gets the brief and context as one argument"
rm -f "$XDG_CONFIG_HOME/startdgx/config.json"
# launch author: the panel's way in, so the draft's errors and the agent show in the terminal.
same "$(launched author me@dgx $tf)" "$(printf '1\n%s\n' "$cli recipe author me@dgx --agent --here -- $tf")"; ok $? "launch author opens a terminal running recipe author --agent --here"
for refused in "author me@dgx" "author me@dgx notarepo" "author me@dgx ../x/y" "author me@dgx a/b/c" "install me@dgx $tf"; do
  read -ra words <<<"$refused"; : >"$FAKE_LAUNCH"; s launch "${words[@]}" >/dev/null 2>&1; ok $((!$?)) "launch refuses: $refused"
  same "$(cat "$FAKE_LAUNCH")" ""; ok $? "and opens nothing"
done
# recipe fix: the recipe copied from the machine, the agent told where it is; launch fix is the panel's way in.
export XDG_STATE_HOME=$tmp/state
st=$FAKE_HOST/home/.local/state/omarchy/agent-local/recipes; mkdir -p "$st"; printf 'name = "Mine"\nruntime = "tensorfold"\n' >"$st/ctxr.toml"
printf '{"agent_command": "stub-agent"}\n' >"$XDG_CONFIG_HOME/startdgx/config.json"
PATH=$tmp/agentbin:$PATH FAKE_AGENT_OUT=$tmp/agent2.out s recipe fix me@dgx ctxr --here >/dev/null 2>&1 </dev/null
same "$(cat "$tmp/agent2.out" 2>/dev/null)" 1; ok $? "recipe fix starts the agent with the brief and the task as one argument"
cmp -s "$st/ctxr.toml" "$XDG_STATE_HOME/startdgx/fixes/ctxr.toml"; ok $? "on a copy of the machine's recipe in the fixes folder"
rm -f "$XDG_CONFIG_HOME/startdgx/config.json"
s recipe fix me@dgx nosuch --here >/dev/null 2>&1 </dev/null; ok $((!$?)) "recipe fix of a recipe of yours the machine hasn't is refused"
same "$(launched fix me@dgx ctxr)" "$(printf '1\n%s\n' "$cli recipe fix me@dgx --here -- ctxr")"; ok $? "launch fix opens a terminal running recipe fix --here"
for refused in "fix me@dgx" "fix me@dgx ../x"; do
  read -ra words <<<"$refused"; : >"$FAKE_LAUNCH"; s launch "${words[@]}" >/dev/null 2>&1; ok $((!$?)) "launch refuses: $refused"
  same "$(cat "$FAKE_LAUNCH")" ""; ok $? "and opens nothing"
done
# Demo mode: says what it would run, runs nothing.
out=$(ds recipe author $a $tf --id author-demo --agent); printf '%s' "$out" | grep -q "Demo: would run 'claude "; ok $? "demo author says what it would run in a terminal"
out=$(ds launch author $a $tf); printf '%s' "$out" | grep -q "Demo: would run 'recipe author"; ok $? "demo launch author says what it would run"
out=$(ds launch fix $a $draft); printf '%s' "$out" | grep -q "Demo: would run 'recipe fix"; ok $? "demo launch fix says what it would run"
# ComfyUI in demo mode: gx10-demo has four installs found (one foreign), none managed; adopting and forgetting flip a flag.
dj 'len(d["installs"]) == 4 and not any(i["managed"] for i in d["installs"])' comfyui discover $g --json
ds comfyui list $g | grep -q "No ComfyUI installs managed"; ok $? "demo comfyui list starts empty"
ds comfyui adopt $g --dir /home/demo/dgx-comfyui --label main >/dev/null; ok $? "demo adopt manages an install"
dj '[i["label"] for i in d["installs"]] == ["main"]' comfyui list $g --json
ds comfyui adopt $g --dir /home/demo/dgx-comfyui >/dev/null 2>&1; ok $((!$?)) "demo adopt twice is refused"
ds comfyui adopt $g --dir /home/demo/ComfyUI >/dev/null 2>&1; ok $((!$?)) "demo adopt of a foreign ComfyUI is refused"
ds comfyui forget $g --dir /home/demo/dgx-comfyui >/dev/null; ok $? "demo forget"
dj 'd["installs"] == []' comfyui list $g --json
dj 'd["installs"] == []' comfyui discover $a --json
ds comfyui adopt $g --dir /home/demo/dgx-comfyui --label main >/dev/null; ds comfyui adopt $g --dir /media/demo/usb/dgx-comfyui --label usb >/dev/null
dj '"comfyui" not in d' status $g
dj 'd["status"]["state"] == "stopped" and not d["too_old"]' comfyui status $g --dir main --json
dj 'd["too_old"] and d["status"] is None' comfyui status $g --dir usb --json
dj 'd["pinned"] == "v0.1.0" and d["update"]["to"] == "v0.1.0"' comfyui status $g --dir usb --json
ds comfyui start $g >/dev/null 2>&1; ok $((!$?)) "demo start with two managed installs and no --dir says which"
ds comfyui start $g --dir main >/dev/null; ok $? "demo start runs an install"
dj 'd["comfyui"] == [{"path": "/home/demo/dgx-comfyui", "rss_mib": 31744, "port": 8188, "bind": "0.0.0.0"}]' status $g
dj 'd["ram_available_gib"] < 60' status $g
ds comfyui start $g --dir usb 2>&1 | grep -q "is running; stop it first"; ok $? "demo start of a second install is refused while the first runs"
ds comfyui autostart $g --dir usb off >/dev/null 2>&1; ok $((!$?)) "demo autostart off for an install that isn't set to start at boot is refused"
ds comfyui stop $g --dir main >/dev/null; ok $? "demo stop"
dj '"comfyui" not in d' status $g
ds comfyui autostart $g --dir main on >/dev/null; ds comfyui autostart $g --dir main off >/dev/null; ok $? "demo autostart on then off"
dj 'd["status"]["state"] == "stopped"' comfyui status $g --dir main --json
ds comfyui forget $g --dir /home/demo/dgx-comfyui >/dev/null; ds comfyui forget $g --dir /media/demo/usb/dgx-comfyui >/dev/null
# plan, install and update in demo mode: an install is a job that runs 8 s
dj 'len(d["places"]) == 2 and d["problems"] == [] and "path" not in d' comfyui plan $g --json
dj 'd["problems"] == []' comfyui plan $g --dir /home/demo/new --json
dj 'd["problems"] == ["too_small"]' comfyui plan $g --dir /tiny/new --json
dj 'd["problems"] == ["exists_not_empty"]' comfyui plan $g --dir /home/demo/dgx-comfyui --json
ds comfyui install $g --dir /tiny/new >/dev/null 2>&1; ok $((!$?)) "demo install refuses a disk without the room"
ds comfyui install $g --dir /home/demo/new --label fresh >/dev/null; ok $? "demo install starts a job"
dj 'd["state"] == "running" and d["log"]' comfyui job $g --dir fresh --json
ds comfyui start $g --dir fresh 2>&1 | grep -q "is running in"; ok $? "demo start is refused while its job runs"
later() { STARTDGX_DEMO=1 XDG_STATE_HOME=$tmp/state STARTDGX_DEMO_NOW=$((now + 10)) PATH=$tmp/demo-bin:$PATH "$here/bin/startdgx" "$@"; }
later comfyui job $g --dir fresh --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['state'] == 'succeeded'))"; ok $? "demo job succeeds after its time"
later comfyui status $g --dir fresh --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (d['install']['installed'] and d['job']['state'] == 'succeeded'))"; ok $? "and the install is installed"
ds comfyui adopt $g --dir /home/demo/code/dgx-comfyui --label dev >/dev/null
ds comfyui update $g --dir dev 2>&1 | grep -q "uncommitted changes; commit or stash them, or move it yourself: git -C /home/demo/code/dgx-comfyui"; ok $? "demo update refuses an edited checkout, with the git commands"
ds comfyui adopt $g --dir /media/demo/usb/dgx-comfyui --label usb >/dev/null
ds comfyui update $g --dir usb >/dev/null; ok $? "demo update moves a clean checkout on a tag"
dj 'd["state"] == "running"' comfyui job $g --dir usb --json
ds comfyui forget $g --dir /home/demo/new >/dev/null; ds comfyui forget $g --dir /home/demo/code/dgx-comfyui >/dev/null; ds comfyui forget $g --dir /media/demo/usb/dgx-comfyui >/dev/null
# recipes in demo mode: the first model of the Krea recipe is on disk; the MiniMax recipe needs a token
ds comfyui adopt $g --dir /home/demo/dgx-comfyui --label main >/dev/null
dj '[r["name"] for r in d["recipes"]] == ["image_krea2_turbo_t2i", "image_minimax_h3_image_t2i"]' comfyui recipe list $g --dir main --json
dj '[m["state"] for m in d["recipe"]["models"]] == ["have", "missing", "missing", "missing"] and d["recipe"]["download_bytes"] == 7109291992' comfyui recipe check $g image_krea2_turbo_t2i --dir main --json
ds comfyui recipe install $g image_minimax_h3_image_t2i --dir main 2>&1 | grep -q "gated: it needs HF_TOKEN"; ok $? "demo recipe install refuses a gated model"
dj 'd["doctor"]["healthy"] is False or d["doctor"]["problems"] == 0 and any(i["level"] == "warn" for i in d["doctor"]["items"])' comfyui doctor $g --dir main --json
ds comfyui doctor $g --dir main | grep -q "healthy"; ok $? "demo doctor prints a health line"
ds comfyui recipe install $g image_krea2_turbo_t2i --dir main >/dev/null; ok $? "demo recipe install starts a job"
dj '[m["state"] for m in d["recipe"]["models"]] == ["have", "missing", "missing", "missing"]' comfyui recipe check $g image_krea2_turbo_t2i --dir main --json
later comfyui recipe check $g image_krea2_turbo_t2i --dir main --json | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(not (all(m['state'] == 'have' for m in d['recipe']['models']) and d['recipe']['download_bytes'] == 0))"; ok $? "and the models are there once it has run"
ds comfyui forget $g --dir /home/demo/dgx-comfyui >/dev/null
# the Fugue helper in demo mode: nothing is run, the state is the demo's, the address and key are the fixture's
dj 'd["installed"] is False and d["key"] is False' fugue-helper status $g --json
ds fugue-helper install $g >/dev/null 2>&1; ok $((!$?)) "demo fugue-helper install without --from is refused, as the real one is"
printf '\177ELF demo\n' >"$tmp/demo-helper"
ds fugue-helper install $g --from "$tmp/demo-helper" --port 0 >/dev/null 2>&1; ok $((!$?)) "demo install checks the port"
ds fugue-helper install $g --from "$tmp/demo-helper" --models 'x;y' >/dev/null 2>&1; ok $((!$?)) "and the models folders"
ds fugue-helper install $g --from "$tmp/demo-helper" --sha256 nothex >/dev/null 2>&1; ok $((!$?)) "and the sha256"
ds fugue-helper on $g >/dev/null 2>&1; ok $((!$?)) "demo on with nothing installed is refused"
ds fugue-helper provider $g --json >/dev/null 2>&1; ok $((!$?)) "and so is provider"
dj 'd["installed"] and d["key_created"] and not d["started"] and d["address"] == "http://100.64.0.10:8765" and d["binary_sha256"] == "0d3c4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90a1b"' fugue-helper install $g --from "$tmp/demo-helper" --json
dj 'd["installed"] and not d["active"] and d["key"] and d["address"] == "http://100.64.0.10:8765"' fugue-helper status $g --json
ds fugue-helper status $g | grep -q "stopped"; ok $? "demo status in words"
dj 'd["active"] and d["enabled"]' fugue-helper on $g --json
dj 'd["active"] and d["enabled"]' fugue-helper status $g --json
dj 'not d["active"] and not d["enabled"]' fugue-helper off $g --json
ds fugue-helper provider $g >/dev/null 2>&1; ok $((!$?)) "demo provider without --json is refused"
dj 'd == {"name": "gx10-demo", "type": "fugue-helper", "address": "http://100.64.0.10:8765", "key": "demo0000000000000000000000000000000000000000000000000000000000ff"}' fugue-helper provider $g --json
ds fugue-helper status $g --json | grep -q demo0000; ok $((!$?)) "demo status never has the key"
dj 'any("Fugue helper" in s for s in d["steps"])' uninstall $g --dry-run --json
dj 'not d["key_created"] and d["started"] and d["active"]' fugue-helper install $g --from "$tmp/demo-helper" --start --json
dj 'len(d["removed"]) == 3 and d["kept"] == []' fugue-helper remove $g --json
dj 'not d["installed"] and not d["key"]' fugue-helper status $g --json
dj 'not any("Fugue helper" in s for s in d["steps"])' uninstall $g --dry-run --json
ds fugue-helper remove $g >/dev/null 2>&1; ok $((!$?)) "demo remove with nothing installed is refused"
ds fugue-helper install $g --from "$tmp/demo-helper" >/dev/null; dj 'len(d["removed"]) == 2 and d["kept"][0]["why"] == "--keep-key"' fugue-helper remove $g --keep-key --json
dj 'not d["installed"] and d["key"]' fugue-helper status $g --json
ds fugue-helper install $g --from https://example.com/helper.tar.zst >/dev/null 2>&1; ok $((!$?)) "demo install --from a URL without --sha256 is refused"
ds fugue-helper install $g --from https://example.com/helper.tar.zst --sha256 "$(printf 2%.0s {1..64})" --json | grep -q '"key_created": false'; ok $? "demo install --from an https URL keeps the key it still has"
ds fugue-helper remove $g >/dev/null
same "$(cat "$DEMO_CALLS")" ""; ok $? "demo mode never runs ssh, rsync, sudo, tailscale, git, systemd or the terminal launcher (the log is cumulative: this covers every demo case above)"
#@part comfyui
# ComfyUI installs: the host script (discover, list, adopt, forget) runs for real against the fake home, through the fake ssh.
py() { python3 -I -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if ($1) else 1)"; }
s add me@dgx >/dev/null
home=$FAKE_HOST/home
mk_install() { # PATH [lean]: a dgx-comfyui folder, a git checkout; "lean" is an old one with no lib/jsonout.py
  mkdir -p "$1/.state" "$1/lib" "$1/ComfyUI/.git"; : >"$1/dgx-comfyui.sh"; [ "${2:-}" = lean ] || : >"$1/lib/jsonout.py"
  git -C "$1" init -q -b main; git -C "$1" add -A 2>/dev/null; git -C "$1" -c user.name=t -c user.email=t@t commit -q -m init --allow-empty
}
rec=$home/.local/share/startdgx/comfyui.json
s comfyui discover me@dgx | grep -qx "No ComfyUI installs found on me@dgx"; ok $? "discover on a host with none says so"
mk_install "$home/dgx-comfyui"; git -C "$home/dgx-comfyui" tag v0.1.0
mkdir -p "$tmp/usb"; ln -s "$tmp/usb" "$home/usbdisk"; mk_install "$tmp/usb/dgx-comfyui" lean; echo x >"$tmp/usb/dgx-comfyui/dgx-comfyui.sh"
mkdir -p "$home/ComfyUI-stock/comfy"; : >"$home/ComfyUI-stock/main.py"
mkdir -p "$home/.cache/hidden"; mk_install "$home/.cache/hidden/dgx-comfyui"
mkdir -p "$home/a/b/c/d/e/f"; mk_install "$home/a/b/c/d/e/f/dgx-comfyui"
out=$(s comfyui discover me@dgx --json)
printf '%s' "$out" | py 'sorted(i["path"] for i in d["installs"])==sorted(["'"$home"'/dgx-comfyui","'"$tmp"'/usb/dgx-comfyui","'"$home"'/ComfyUI-stock"])'; ok $? "discover finds installs, a symlinked mount under home and a foreign ComfyUI; not a dot folder, a nested ComfyUI or one six deep"
printf '%s' "$out" | py '[i for i in d["installs"] if i["path"].endswith("/dgx-comfyui") and "usb" not in i["path"]][0]["tool"]["tag"]=="v0.1.0"'; ok $? "discover reports an install's tool tag"
printf '%s' "$out" | py '[i for i in d["installs"] if "usb" in i["path"]][0]["json_capable"] is False'; ok $? "an install without lib/jsonout.py is marked too old"
printf '%s' "$out" | py '[i for i in d["installs"] if i["path"].endswith("ComfyUI-stock")][0]["kind"]=="foreign" and not [i for i in d["installs"] if i["path"].endswith("ComfyUI-stock")][0]["managed"]'; ok $? "a ComfyUI without dgx-comfyui.sh is found, not managed"
echo "# edit" >>"$home/dgx-comfyui/dgx-comfyui.sh"
s comfyui discover me@dgx --json | py '[i for i in d["installs"] if i["path"]=="'"$home"'/dgx-comfyui"][0]["tool"]["dirty"] is True'; ok $? "a local edit shows as dirty"
git -C "$home/dgx-comfyui" checkout -q -- dgx-comfyui.sh
snap() { find "$home" "$tmp/usb" -path '*/.git' -prune -o -type f -printf '%p %T@\n' | sort | md5sum; }
before=$(snap); s comfyui discover me@dgx >/dev/null; after_=$(snap)
same "$before" "$after_"; ok $? "discover writes nothing"
none_of "$rec"; ok $? "and no record exists before an adopt"

# adopt
s comfyui adopt me@dgx --dir "$home/dgx-comfyui" --label main >/dev/null; ok $? "adopt records an install"
py 'd["installs"][0]["origin"]=="adopted" and d["installs"][0]["label"]=="main" and d["installs"][0]["tool_ref"]=="v0.1.0"' <"$rec"; ok $? "the record holds its path, label, origin and the tool's ref"
s comfyui adopt me@dgx --dir "$home/dgx-comfyui" >/dev/null 2>&1; ok $((!$?)) "adopting it twice is refused"
s comfyui adopt me@dgx --dir "$home/ComfyUI-stock" >/dev/null 2>&1; ok $((!$?)) "a foreign ComfyUI can't be adopted"
s comfyui adopt me@dgx --dir "$home" >/dev/null 2>&1; ok $((!$?)) "a folder that isn't an install can't be adopted"
for folder in "relative/dir" "$home/../etc" "~" "$(printf '/x\ny')"; do s comfyui adopt me@dgx --dir "$folder" >/dev/null 2>&1; ok $((!$?)) "adopt refuses the folder: $(printf '%s' "$folder" | tr '\n' ' ')"; done
s comfyui adopt me@dgx --dir "$tmp/usb/dgx-comfyui" --label 'bad;label' >/dev/null 2>&1; ok $((!$?)) "adopt refuses a label with shell characters"
rm -f "$tmp/pwned"; s comfyui adopt me@dgx --dir "/x; touch $tmp/pwned" >/dev/null 2>&1; ok $((!$?)) "a folder with shell characters is refused, not run"
none_of "$tmp/pwned"; ok $? "and nothing it said ran on the host"
tilde='~'; s comfyui adopt me@dgx --dir "$tilde/usbdisk/dgx-comfyui" >/dev/null; ok $? "adopt takes a ~/ path and a symlinked mount, and records the real path"
py '[r["path"] for r in d["installs"]]==["'"$home"'/dgx-comfyui","'"$tmp"'/usb/dgx-comfyui"]' <"$rec"; ok $? "records are in the order adopted, as real paths"
s comfyui list me@dgx --json | py '[i["label"] for i in d["installs"]]==["main",""] and all(i["managed"] for i in d["installs"])'; ok $? "list shows the managed installs"
s comfyui discover me@dgx --json | py '[i["managed"] for i in d["installs"] if i["path"].endswith("ComfyUI-stock")]==[False] and sum(i["managed"] for i in d["installs"])==2'; ok $? "discover marks the adopted ones managed"
none_of "$FAKE_MANIFEST"; ok $? "adopting writes no install manifest (that file means startdgx installed the engine)"
s uninstall me@dgx --dry-run 2>&1 | grep -q "No install manifest"; ok $? "so uninstall still says the engine wasn't installed by startdgx"

# forget
s comfyui forget me@dgx --dir "$home/dgx-comfyui" >/dev/null; ok $? "forget drops the record"
present "$home/dgx-comfyui/dgx-comfyui.sh" "$home/dgx-comfyui/.state"; ok $? "and leaves the folder alone"
s comfyui forget me@dgx --dir "$home/dgx-comfyui" >/dev/null 2>&1; ok $((!$?)) "forgetting an unmanaged install is refused"
s comfyui list me@dgx --json | py 'len(d["installs"])==1'; ok $? "list shows what is left"
grep -q "python3 -I - comfyui" "$FAKE_LOG"; ok $? "every call is one ssh running the host script"

# status, start, stop, autostart: each install's own dgx-comfyui.sh is a fake that logs its arguments and flips a state file.
fake_tool() { # ROOT: a dgx-comfyui.sh that answers status --json, service, service --disable and stop
  cat >"$1/dgx-comfyui.sh" <<'F'
#!/usr/bin/env bash
echo "dgx $PWD $*" >>"$FAKE_HOST/calls"
unit=$HOME/.config/systemd/user/dgx-comfyui.service
case "$*" in
  "status --json") printf '{"schema":1,"root":"%s","installed":true,"state":"%s","pid":null,"rss_mib":null,"port":8188,"bind":"0.0.0.0","comfy":{"version":"v0.45.4","commit":"abc","newer_release":""},"service":{"installed":false,"active":false,"enabled":""}}\n' "$PWD" "$(cat "$PWD/.fake-state" 2>/dev/null || echo stopped)";;
  service) mkdir -p "${unit%/*}"; echo "WorkingDirectory=$PWD" >"$unit"; echo active >"$FAKE_HOST/running-dgx-comfyui.service"; echo up >"$PWD/.fake-state"; printf '\033[32m✓\033[0m unit written\n';;
  "service --disable") rm -f "$unit"; echo inactive >"$FAKE_HOST/running-dgx-comfyui.service"; echo stopped >"$PWD/.fake-state";;
  stop) echo inactive >"$FAKE_HOST/running-dgx-comfyui.service"; echo stopped >"$PWD/.fake-state";;
  install) [ ! -e "$PWD/FAIL-INSTALL" ] || { echo "Error: boom" >&2; exit 1; }; mkdir -p .state lib ComfyUI/.git; : >lib/jsonout.py; echo "installed in $PWD";;
  update) echo "ComfyUI updated in $PWD";;
  "doctor --json") echo '{"schema":1,"healthy":false,"problems":1,"changes":0,"items":[{"level":"log","text":"Host"},{"level":"ok","text":"GB10"},{"level":"bad","text":"manager is missing"}]}';;
  "recipe list --json") echo '{"schema":1,"recipes":[{"name":"r1","valid":true,"title":"R1","description":"","models":1,"total_bytes":10,"nodes":0}]}';;
  "recipe show r1 --json") echo '{"schema":1,"name":"","title":"R1","models":[{"file":"a.bin","dest":"loras","url":"u","size":10,"sha256":"0"}],"nodes":[],"flags":[],"total_bytes":10}';;
  "recipe check "*" --json"|"recipe check "*" --verify --json") name=$3; have=0; [ ! -e "$PWD/data/models/loras/a.bin" ] || have=1
    src='{"ok":true,"problem":"","detail":[]}'; [ ! -e "$PWD/GATED" ] || [ -n "${HF_TOKEN:-}" ] || src='{"ok":false,"problem":"gated","detail":["HF_TOKEN","401"]}'; [ ! -e "$PWD/GONE" ] || src='{"ok":false,"problem":"gone","detail":["404"]}'
    [ ! -e "$PWD/STALE" ] || echo '{"schema":1,"title":"S","nodes":[],"models":[{"file":"a.bin","dest":"loras","size":10,"state":"size"}],"download_bytes":0}'
    [ -e "$PWD/STALE" ] && exit 0
    if [ "$name" = big ]; then echo '{"schema":1,"title":"Big","nodes":[],"models":[{"file":"a.bin","dest":"loras","size":99999999999999,"state":"missing","source":{"ok":true,"problem":"","detail":[]}}],"download_bytes":99999999999999}'
    elif [ $have = 1 ]; then echo '{"schema":1,"title":"R1","nodes":[],"models":[{"file":"a.bin","dest":"loras","size":10,"state":"have"}],"download_bytes":0}'
    else printf '{"schema":1,"title":"R1","nodes":[],"models":[{"file":"a.bin","dest":"loras","size":10,"state":"missing","source":%s}],"download_bytes":10}\n' "$src"; fi;;
  "recipe install r1 --yes") mkdir -p data/models/loras; head -c 10 /dev/zero >data/models/loras/a.bin; echo "recipe r1 installed (token ${HF_TOKEN:+seen})";;
  *) echo "Error: unknown $*" >&2; exit 2;;
esac
F
  chmod +x "$1/dgx-comfyui.sh"
}
comfy_up() { ( cd "$home/dgx-comfyui/ComfyUI" && exec python3 -c 'import time; time.sleep(120)' main.py --listen 0.0.0.0 --port 8188 ) >/dev/null 2>&1 </dev/null & echo $! >"$tmp/comfy.pid"; sleep 0.5; }
fake_tool "$home/dgx-comfyui"; fake_tool "$tmp/usb/dgx-comfyui"
mkdir -p "$home/dgx-comfyui/ComfyUI" "$tmp/usb/dgx-comfyui/ComfyUI"; : >"$home/dgx-comfyui/ComfyUI/main.py"; : >"$tmp/usb/dgx-comfyui/ComfyUI/main.py"
# one with a lean tool checkout (no lib/jsonout.py): too old to read
rm -f "$tmp/usb/dgx-comfyui/lib/jsonout.py"
s comfyui adopt me@dgx --dir "$home/dgx-comfyui" --label main >/dev/null
s comfyui status me@dgx --json 2>&1 | grep -q "Several ComfyUI installs"; ok $? "with two managed installs, status without --dir says which are there"
s comfyui status me@dgx --dir main --json | py 'd["install"]["label"]=="main" and d["status"]["state"]=="stopped" and d["too_old"] is False and d["running_elsewhere"]==[]'; ok $? "status reads the install's own status --json, found by label"
s comfyui status me@dgx --dir main --json | py 'd["pinned"]=="v0.1.0"'; ok $? "status says the release startdgx moves an install to, for the panel's git commands"
s comfyui status me@dgx --dir "$tmp/usb/dgx-comfyui" --json | py 'd["too_old"] is True and d["status"] is None'; ok $? "an install without lib/jsonout.py is too old, and its script isn't run for status"
grep -q "dgx $tmp/usb/dgx-comfyui status" "$FAKE_HOST/calls" 2>/dev/null; ok $((!$?)) "(the script log has no status call for it)"
s comfyui status me@dgx --dir /nowhere --json >/dev/null 2>&1; ok $((!$?)) "an unmanaged folder is refused"
s comfyui status me@dgx --dir main | grep -q "stopped"; ok $? "status prints a plain line"

s comfyui start me@dgx --dir main >/dev/null; ok $? "start runs the service"
grep -q "dgx $home/dgx-comfyui service" "$FAKE_HOST/calls"; ok $? "through the install's own dgx-comfyui.sh service"
s comfyui status me@dgx --dir main --json | py 'd["status"]["state"]=="up"'; ok $? "and status then says up"
# a second install can't start while the first runs: a real process stands in for the running ComfyUI
comfy_up
s comfyui start me@dgx --dir "$tmp/usb/dgx-comfyui" 2>&1 | grep -q "is running; stop it first"; ok $? "starting a second install is refused while the first runs, and names it"
s comfyui status me@dgx --dir "$tmp/usb/dgx-comfyui" --json | py 'd["running_elsewhere"]==["'"$home"'/dgx-comfyui"]'; ok $? "status names the install that runs elsewhere"
s comfyui stop me@dgx --dir main >/dev/null; ok $? "stop stops the service"
grep -q "dgx $home/dgx-comfyui stop" "$FAKE_HOST/calls"; ok $? "through its own dgx-comfyui.sh stop"
# a ComfyUI started in a terminal (no service) is shown but not stopped
echo inactive >"$FAKE_HOST/running-dgx-comfyui.service"; rm -f "$home/.config/systemd/user/dgx-comfyui.service"
: >"$FAKE_HOST/calls"; s comfyui stop me@dgx --dir main 2>&1 | grep -q "started in a terminal"; ok $? "stop refuses a ComfyUI started in a terminal"
grep -q "dgx " "$FAKE_HOST/calls"; ok $((!$?)) "and runs nothing"
kill "$(cat "$tmp/comfy.pid")" 2>/dev/null; sleep 0.3
s comfyui stop me@dgx --dir main --json | py 'd["was_running"] is False'; ok $? "stop when it isn't running says so"

s comfyui autostart me@dgx --dir main on >/dev/null; ok $? "autostart on starts the service"
s comfyui autostart me@dgx --dir "$tmp/usb/dgx-comfyui" off >/dev/null 2>&1; ok $((!$?)) "autostart off for an install the unit isn't for is refused (it would remove the other's)"
present "$home/.config/systemd/user/dgx-comfyui.service"; ok $? "and the unit is still there"
s comfyui autostart me@dgx --dir main off >/dev/null; ok $? "autostart off removes the service"
none_of "$home/.config/systemd/user/dgx-comfyui.service"; ok $? "and the unit is gone"
s comfyui start me@dgx --dir main --json | py 'd["started"]=="'"$home"'/dgx-comfyui"'; ok $? "start --json says what it started"
grep -q $'\033' <<<"$(s comfyui start me@dgx --dir main 2>&1)"; ok $((!$?)) "terminal controls from the script never reach the output"

# install and update run as a detached job (systemd-run --user); the fake systemd-run runs it at once, or holds it as running
cat >"$FAKE_HOSTBIN/systemd-run" <<'F'
#!/usr/bin/env bash
echo "systemd-run $*" >>"$FAKE_HOST/calls"
unit="" log=""
while [ $# -gt 0 ]; do
  case $1 in
    --unit) unit=$2; shift 2;;
    -p) case $2 in StandardOutput=append:*) log=${2#StandardOutput=append:};; EnvironmentFile=-*) envfile=${2#EnvironmentFile=-};; esac; shift 2;;
    --) shift; break;;
    *) shift;;
  esac
done
if [ -e "$FAKE_HOST/job-hold" ]; then echo running >"$FAKE_HOST/job-$unit"; exit 0; fi
[ ! -f "${envfile:-}" ] || { set -a; . "$envfile"; set +a; }
"$@" >>"$log" 2>&1; echo $? >"$FAKE_HOST/job-$unit"
F
cat >"$FAKE_HOSTBIN/loginctl" <<'F'
#!/usr/bin/env bash
if [ "$1" = show-user ]; then [ -e "$FAKE_HOST/no-linger" ] && echo no || echo yes; fi
F
cat >"$FAKE_HOSTBIN/systemctl" <<'F'
#!/usr/bin/env bash
if [ "$*" != "${*/is-active/}" ]; then st=$(cat "$FAKE_HOST/running-${*: -1}" 2>/dev/null || echo inactive); echo "$st"; [ "$st" = active ]; exit; fi
if [ "$2" = show ]; then
  f=$FAKE_HOST/job-$3
  if [ ! -e "$f" ]; then echo LoadState=not-found; exit; fi
  rc=$(cat "$f"); echo LoadState=loaded
  case $rc in running) printf '%s\n' ActiveState=active SubState=running;; 0) printf '%s\n' ActiveState=active SubState=exited ExecMainStatus=0;; *) printf '%s\n' ActiveState=failed SubState=failed ExecMainStatus=$rc;; esac
  exit
fi
if [ "$2" = stop ]; then rm -f "$FAKE_HOST/job-$3"; fi
printf '%s\n' "${0##*/} $*" >>"$FAKE_HOST/calls"
F
chmod +x "$FAKE_HOSTBIN"/*
# the release a new install clones: a local repo whose tool is the fake, tagged v0.1.0 and v0.2.0
src=$tmp/src; mkdir -p "$src"; git -C "$src" init -q -b main; mkdir -p "$src/lib"; : >"$src/lib/.keep"; fake_tool "$src"
git -C "$src" add -A; git -C "$src" -c user.name=t -c user.email=t@t commit -q -m one; git -C "$src" tag v0.1.0
echo two >"$src/two"; git -C "$src" add -A; git -C "$src" -c user.name=t -c user.email=t@t commit -q -m two; git -C "$src" tag v0.2.0
new=$home/new/dgx-comfyui

# plan: the disks, and whether a folder can take an install (the free-space floor is 1 byte here: the test disk's size isn't the subject)
export STARTDGX_COMFYUI_MIN_FREE=1
s comfyui plan me@dgx --json | py 'len(d["places"]) >= 1 and d["problems"] == [] and "path" not in d'; ok $? "plan lists the host's disks with free space"
s comfyui plan me@dgx --dir "$new" --json | py 'd["problems"] == [] and d["path"] == "'"$new"'" and d["free_bytes"] > 0'; ok $? "plan accepts a new folder"
s comfyui plan me@dgx --dir "$home/dgx-comfyui" --json | py 'd["problems"] == ["exists_not_empty", "inside_managed"]'; ok $? "plan refuses a folder with something in it, and one that is a managed install"
s comfyui plan me@dgx --dir "$home/dgx-comfyui/sub" --json | py '"inside_managed" in d["problems"]'; ok $? "and a folder inside one"
STARTDGX_COMFYUI_MIN_FREE=999999999999999999 s comfyui plan me@dgx --dir "$new" --json | py 'd["problems"] == ["too_small"]'; ok $? "plan refuses a disk without the free space"

# install
: >"$FAKE_HOST/no-linger"; s comfyui install me@dgx --dir "$new" --label fresh --repo "$src" --ref v0.1.0 2>&1 | grep -q "enable-linger"; ok $? "install refuses without lingering, and says the command (a 15-minute job would die with the ssh session)"
none_of "$new" "$home/.local/share/startdgx/comfyui.json.tmp"; ok $? "and creates nothing"
rm -f "$FAKE_HOST/no-linger"
s comfyui install me@dgx --dir "$new" --label fresh --repo "$src" --ref v0.1.0 >/dev/null; ok $? "install starts the job"
grep -q "systemd-run --user --unit startdgx-comfyui-" "$FAKE_HOST/calls"; ok $? "as a detached systemd-run --user unit"
py '[r["label"] for r in d["installs"]][-1]=="fresh" and d["installs"][-1]["origin"]=="created" and d["installs"][-1]["tool_ref"]=="v0.1.0"' <"$rec"; ok $? "the install is recorded as created"
present "$new/dgx-comfyui.sh" "$new/lib/jsonout.py" "$new/.state"; ok $? "the job cloned the tool and ran its install"
s comfyui job me@dgx --dir fresh --json | py 'd["state"]=="succeeded" and any("== startdgx: install in" in l for l in d["log"]) and any("installed in" in l for l in d["log"])'; ok $? "job says succeeded and shows the log"
s comfyui status me@dgx --dir fresh --json | py 'd["job"]["state"]=="succeeded" and d["install"]["installed"] is True and d["too_old"] is False'; ok $? "status carries the job and the finished install"
s comfyui install me@dgx --dir "$new" --repo "$src" >/dev/null 2>&1; ok $((!$?)) "installing into that folder again is refused"
s comfyui install me@dgx --dir "$home/dgx-comfyui" --repo "$src" >/dev/null 2>&1; ok $((!$?)) "so is installing over an existing install"
s comfyui install me@dgx --dir "$home/other" --repo 'x; touch /tmp/x' >/dev/null 2>&1; ok $((!$?)) "a --repo with shell characters is refused"
s comfyui install me@dgx --dir "$home/other" --ref '--upload-pack=x' >/dev/null 2>&1; ok $((!$?)) "and a --ref that looks like an option"

# a failed install can be run again where it stopped
broke=$home/bad/dgx-comfyui
git -C "$src" checkout -q v0.1.0; : >"$src/FAIL-INSTALL"; git -C "$src" add -A; git -C "$src" -c user.name=t -c user.email=t@t commit -q -m fail; git -C "$src" tag v0.3.0-fail; git -C "$src" checkout -q main
s comfyui install me@dgx --dir "$broke" --label broken --repo "$src" --ref v0.3.0-fail >/dev/null; ok $? "an install whose job fails still starts"
s comfyui job me@dgx --dir broken --json | py 'd["state"]=="failed" and d["exit_status"]==1 and any("boom" in l for l in d["log"])'; ok $? "job says failed, with the exit status and the log's boom"
rm "$broke/FAIL-INSTALL"; s comfyui install me@dgx --dir "$broke" --label broken --repo "$src" --ref v0.3.0-fail >/dev/null; ok $? "running it again resumes the failed install"
s comfyui job me@dgx --dir broken --json | py 'd["state"]=="succeeded"'; ok $? "and it succeeds this time"
py 'len([r for r in d["installs"] if r["label"]=="broken"])==1' <"$rec"; ok $? "without a second record"

# while a job runs, nothing else touches that install
touch "$FAKE_HOST/job-hold"; s comfyui update me@dgx --dir fresh --repo "$src" --ref v0.2.0 >/dev/null 2>&1; rm "$FAKE_HOST/job-hold"
s comfyui job me@dgx --dir fresh --json | py 'd["state"]=="running"'; ok $? "a held job reads as running"
for verb in start stop update; do s comfyui $verb me@dgx --dir fresh 2>&1 | grep -q "is running in .*; follow it with"; ok $? "$verb is refused while its job runs"; done
s comfyui autostart me@dgx --dir fresh off 2>&1 | grep -q "is running in .*; follow it with"; ok $? "autostart is refused while its job runs"
rm -f "$FAKE_HOST"/job-startdgx-comfyui-*

# update: only a clean checkout moves (the fake tool written above is committed first, so the checkout starts clean)
git -C "$home/dgx-comfyui" add -A; git -C "$home/dgx-comfyui" -c user.name=t -c user.email=t@t commit -qm faketool
git -C "$home/dgx-comfyui" branch -q -u main 2>/dev/null; git -C "$home/dgx-comfyui" branch --set-upstream-to=main main >/dev/null 2>&1
echo x >>"$home/dgx-comfyui/lib/jsonout.py"; git -C "$home/dgx-comfyui" -c user.name=t -c user.email=t@t commit -qam wip 2>/dev/null; echo y >>"$home/dgx-comfyui/lib/jsonout.py"
s comfyui update me@dgx --dir main --repo "$src" --ref v0.2.0 2>&1 | grep -q "uncommitted changes"; ok $? "update refuses uncommitted changes, on a branch too"
# A clean checkout on a branch moves (an install.sh install is a clone on main): the branch stays, and the record says it was on it.
branchy=$home/branchy; git clone -q "$src" "$branchy" 2>/dev/null; git -C "$branchy" checkout -q -B work v0.1.0; mkdir -p "$branchy/.state"
s comfyui adopt me@dgx --dir "$branchy" --label branchy >/dev/null; ok $? "a clone on a branch is adopted"
s comfyui update me@dgx --dir branchy --repo "$src" --ref v0.2.0 >/dev/null 2>&1; ok $? "update moves a clean checkout that is on a branch"
git -C "$branchy" describe --tags --exact-match | grep -qx v0.2.0; ok $? "to the release"
git -C "$branchy" rev-parse --verify -q work >/dev/null; ok $? "and the branch is still there"
py '[r for r in d["installs"] if r["label"]=="branchy"][0]["previous_ref"]=="work"' <"$rec"; ok $? "the record says which branch it was on"
rm -f "$FAKE_HOST"/job-startdgx-comfyui-*
s comfyui update me@dgx --dir fresh --repo "$src" --ref v0.2.0 >/dev/null; ok $? "update moves a clean checkout"
git -C "$new" describe --tags --exact-match | grep -qx v0.2.0; ok $? "to the release"
s comfyui job me@dgx --dir fresh --json | py 'd["state"]=="succeeded" and any("installed in" in l for l in d["log"])'; ok $? "and runs its install"
py '[r for r in d["installs"] if r["label"]=="fresh"][0]["previous_ref"]=="v0.1.0"' <"$rec"; ok $? "the record keeps where it came from"
s comfyui update me@dgx --dir fresh --repo "$src" --ref v0.1.0 --comfyui >/dev/null; ok $? "update --comfyui also updates ComfyUI"
s comfyui job me@dgx --dir fresh --json | py 'any("ComfyUI updated in" in l for l in d["log"])'; ok $? "through the tool's own update"
git -C "$home/dgx-comfyui" checkout -q -- . 2>/dev/null
comfy_up; s comfyui update me@dgx --dir main --repo "$src" --ref v0.2.0 >/dev/null 2>&1; ok $((!$?)) "update refuses while ComfyUI runs"; kill "$(cat "$tmp/comfy.pid")" 2>/dev/null

# recipes (ComfyUI workflows): list, show and check read the install's own --json; install is a job, refused before it starts if it would fail
s comfyui recipe list me@dgx --dir fresh --json | py 'd["recipes"][0]["name"]=="r1" and d["path"]=="'"$new"'"'; ok $? "recipe list reads the install's recipes"
s comfyui recipe show me@dgx r1 --dir fresh --json | py 'd["recipe"]["title"]=="R1" and d["recipe"]["models"][0]["file"]=="a.bin"'; ok $? "recipe show reads one"
s comfyui recipe check me@dgx r1 --dir fresh --json | py 'd["recipe"]["models"][0]["state"]=="missing" and d["recipe"]["download_bytes"]==10'; ok $? "recipe check reports what is missing"
s comfyui recipe check me@dgx r1 --dir fresh | grep -q "missing .*loras/a.bin"; ok $? "and as text"
s comfyui recipe install me@dgx r1 --dir fresh >/dev/null; ok $? "recipe install starts a job"
s comfyui job me@dgx --dir fresh --json | py 'd["state"]=="succeeded" and any("== startdgx: recipe r1" in l for l in d["log"]) and any("recipe r1 installed" in l for l in d["log"])'; ok $? "that runs the tool's recipe install --yes"
present "$new/data/models/loras/a.bin"; ok $? "and the model is there"
s comfyui recipe install me@dgx r1 --dir fresh 2>&1 | grep -q "already installed"; ok $? "installing it again says so"
touch "$new/GATED"; rm "$new/data/models/loras/a.bin"
s comfyui recipe install me@dgx r1 --dir fresh 2>&1 | grep -q "gated: it needs HF_TOKEN. startdgx never stores a token; put HF_TOKEN=... in ~/.config/startdgx/comfyui.env on the host (then chmod 600 it)"; ok $? "a gated model is refused, naming the token and the file it goes in on the host"
rm -f "$FAKE_HOST"/job-startdgx-comfyui-*; s comfyui recipe install me@dgx r1 --dir fresh >/dev/null 2>&1; ok $((!$?)) "and no job was started for it"
# the user's own token file: read only if private, used by the check here and by the job (EnvironmentFile)
mkdir -p "$home/.config/startdgx"; echo "HF_TOKEN=hf_abc" >"$home/.config/startdgx/comfyui.env"; chmod 644 "$home/.config/startdgx/comfyui.env"
s comfyui recipe install me@dgx r1 --dir fresh 2>&1 | grep -q "can be read by others; run: chmod 600"; ok $? "a token file others can read is refused"
chmod 600 "$home/.config/startdgx/comfyui.env"
s comfyui recipe install me@dgx r1 --dir fresh >/dev/null; ok $? "with a private token file the gated recipe starts"
s comfyui job me@dgx --dir fresh --json | py 'any("token seen" in l for l in d["log"])'; ok $? "and the job has the token (through the unit's EnvironmentFile, never on a command line)"
grep -q "hf_abc" "$FAKE_LOG" "$FAKE_LOG.args"; ok $((!$?)) "the token appears in no ssh command"
rm -f "$home/.config/startdgx/comfyui.env" "$new/data/models/loras/a.bin"; rm -f "$FAKE_HOST"/job-startdgx-comfyui-*
rm "$new/GATED"; touch "$new/GONE"
s comfyui recipe install me@dgx r1 --dir fresh 2>&1 | grep -q "can't be fetched (gone)"; ok $? "a source that is gone is refused"
rm "$new/GONE"; touch "$new/STALE"
s comfyui recipe install me@dgx r1 --dir fresh 2>&1 | grep -q "a.bin on disk doesn't match the recipe; startdgx leaves it alone"; ok $? "a file on disk that doesn't match is left alone, with the command to run"
rm "$new/STALE"
s comfyui recipe install me@dgx big --dir fresh 2>&1 | grep -q "needs 99999999999999 bytes"; ok $? "a recipe the disk can't hold is refused"
s comfyui recipe install me@dgx 'r1;touch /tmp/pwned' --dir fresh >/dev/null 2>&1; ok $((!$?)) "a recipe name with shell characters is refused"
s comfyui recipe list me@dgx --dir "$tmp/usb/dgx-comfyui" 2>&1 | grep -q "too old"; ok $? "an install too old to speak --json can't list recipes"
s comfyui discover me@dgx --json | py 'd["partial"] is False'; ok $? "discover says when it looked everywhere"
STARTDGX_COMFYUI_WALK_SECONDS=-1 s comfyui discover me@dgx --json | py 'd["partial"] is True'; ok $? "and when the time ran out before it did"
STARTDGX_COMFYUI_WALK_SECONDS=-1 s comfyui discover me@dgx 2>&1 | grep -q "cut short"; ok $? "and says so in words"
s comfyui doctor me@dgx --dir fresh --json | py 'd["path"]=="'"$new"'" and d["doctor"]["healthy"] is False and d["doctor"]["items"][2]["level"]=="bad"'; ok $? "doctor passes the install's own report through"
s comfyui doctor me@dgx --dir fresh 2>&1 | grep -q "BAD  *manager is missing"; ok $? "and prints it as lines"
s comfyui doctor me@dgx --dir "$tmp/usb/dgx-comfyui" 2>&1 | grep -q "too old"; ok $? "an install too old to speak --json has no doctor"
grep -c "dgx $new doctor --json" "$FAKE_HOST/calls" | grep -qx 2; ok $? "(the doctor ran twice, nothing else changed)"
touch "$FAKE_HOST/job-hold"; s comfyui recipe install me@dgx r1 --dir fresh >/dev/null 2>&1; rm "$FAKE_HOST/job-hold"
s comfyui recipe install me@dgx r1 --dir fresh 2>&1 | grep -q "is running in .*; follow it with"; ok $? "recipe install is refused while a job runs"
rm -f "$FAKE_HOST"/job-startdgx-comfyui-*

# forget --stop-service removes the install's own service, and only that one
s comfyui forget me@dgx --dir "$home/dgx-comfyui" >/dev/null
s comfyui adopt me@dgx --dir "$home/dgx-comfyui" >/dev/null; mkdir -p "$home/.config/systemd/user"; echo "WorkingDirectory=$home/dgx-comfyui" >"$home/.config/systemd/user/dgx-comfyui.service"
s comfyui forget me@dgx --dir "$home/dgx-comfyui" --stop-service --json | py 'd["service_removed"] is True'; ok $? "forget --stop-service also removes its service"
none_of "$home/.config/systemd/user/dgx-comfyui.service"; ok $? "so the unit is gone"
s comfyui adopt me@dgx --dir "$home/dgx-comfyui" >/dev/null; echo "WorkingDirectory=$tmp/usb/dgx-comfyui" >"$home/.config/systemd/user/dgx-comfyui.service"
s comfyui forget me@dgx --dir "$home/dgx-comfyui" --stop-service --json | py 'd["service_removed"] is False'; ok $? "and leaves a service that belongs to another install"
present "$home/.config/systemd/user/dgx-comfyui.service"; ok $? "in place"
rm -f "$home/.config/systemd/user/dgx-comfyui.service"; s comfyui adopt me@dgx --dir "$home/dgx-comfyui" --label main >/dev/null
# the release the panel offers a move to
git -C "$tmp/usb/dgx-comfyui" tag v0.0.5 2>/dev/null; git -C "$home/dgx-comfyui" tag -d v0.1.0 >/dev/null; git -C "$home/dgx-comfyui" tag v0.0.5
s comfyui status me@dgx --dir main --json | py 'd["install"]["tool"]["tag"]=="v0.0.5"'; ok $? "status reads an older tag"
s comfyui status me@dgx --dir main | grep -q "v0.0.5 -> v0.1.0 is available"; ok $? "and says the pinned release is available"
s comfyui status me@dgx --dir fresh | grep -q "is available"; ok $((!$?)) "an install on a newer release is offered nothing"

# The contract with dgx-comfyui itself: its own status --json, from the release startdgx pins (or the checkout's HEAD until that tag exists),
# has what startdgx reads, and ships lib/jsonout.py, which startdgx takes as "this install speaks --json".
cf=$HOME/StartFS/github/dgx-comfyui
pin=$("$here/bin/startdgx" engine --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("comfyui_tag", ""))' 2>/dev/null)
ref=${pin:-HEAD}; git -C "$cf" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1 || ref=HEAD
if git -C "$cf" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1; then
  mkdir -p "$tmp/cf-pin" && git -C "$cf" archive "$ref" | tar -x -C "$tmp/cf-pin"
  if [ -f "$tmp/cf-pin/lib/jsonout.py" ]; then
    "$tmp/cf-pin/dgx-comfyui.sh" status --json 2>/dev/null | py 'd["schema"]==1 and {"installed","state","pid","rss_mib","port","bind","comfy","service","tool"} <= set(d) and {"version","newer_release"} <= set(d["comfy"]) and {"tag","commit","branch","dirty","unpushed"} <= set(d["tool"]) and {"installed","active","enabled"} <= set(d["service"])'; ok $? "dgx-comfyui's own status --json has every field startdgx reads ($ref)"
  fi
fi

# the memory a running ComfyUI holds rides on the status poll
mkdir -p "$home/.local/share/omarchy-local-ai"; printf '#!/bin/sh\necho "{\\"models\\":{}}"\n' >"$home/.local/share/omarchy-local-ai/omarchy-local-ai"; chmod +x "$home/.local/share/omarchy-local-ai/omarchy-local-ai"
s status me@dgx | py '"comfyui" not in d'; ok $? "status has no comfyui key while none runs"
comfy_up; cp "$tmp/comfy.pid" "$home/dgx-comfyui/.state/comfyui.pid"
s status me@dgx | py 'len(d["comfyui"])==1 and d["comfyui"][0]["path"]=="'"$home"'/dgx-comfyui" and d["comfyui"][0]["rss_mib"]>0 and d["comfyui"][0]["port"]>0 and d["comfyui"][0]["bind"]'; ok $? "status carries a running ComfyUI's path, memory and where it listens"
kill "$(cat "$tmp/comfy.pid")" 2>/dev/null
#@part fugue
# Fugue's helper on a host: the host script runs for real against the fake home, through the fake ssh; systemctl, loginctl and
# tailscale are the fake host's stubs (systemctl keeps what is enabled and active in files).
py() { python3 -I -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if ($1) else 1)"; }
cat >"$FAKE_HOSTBIN/loginctl" <<'F'
#!/usr/bin/env bash
if [ "$1" = show-user ]; then [ -e "$FAKE_HOST/no-linger" ] && echo no || echo yes; fi
F
cat >"$FAKE_HOSTBIN/systemctl" <<'F'
#!/usr/bin/env bash
printf '%s\n' "${0##*/} $*" >>"$FAKE_HOST/calls"
unit=${*: -1}
case "$2" in
  is-active) [ -e "$FAKE_HOST/active-$unit" ];;
  is-enabled) [ -e "$FAKE_HOST/enabled-$unit" ];;
  enable) : >"$FAKE_HOST/enabled-$unit"; [ "$3" != --now ] || : >"$FAKE_HOST/active-$unit";;
  disable) rm -f "$FAKE_HOST/enabled-$unit"; [ "$3" != --now ] || rm -f "$FAKE_HOST/active-$unit";;
  restart) : >"$FAKE_HOST/active-$unit";;
esac
F
chmod +x "$FAKE_HOSTBIN"/*
s add me@dgx >/dev/null
home=$FAKE_HOST/home; mkdir -p "$home"
bin=$home/.local/lib/fugue/fugue-helper-cuda; unit=$home/.config/systemd/user/fugue-helper.service; key=$home/.config/fugue/helper.key; rec=$home/.local/share/startdgx/fugue-helper.json
fake=$tmp/fugue-helper-cuda; printf '\177ELF fake helper one\n' >"$fake"; sum=$(sha256sum <"$fake" | cut -c1-64)
fh() { s fugue-helper "$@"; }
fails() { local out; if out=$("$@" 2>&1); then return 1; fi; printf '%s' "$out"; }

fh status me@dgx --json | py 'd["installed"] is False and d["managed"] is False and d["key"] is False and d["active"] is False'; ok $? "status on a host with no helper says not installed"
fh status me@dgx | grep -q "isn't installed"; ok $? "and says so in words"

# install: the arguments are checked before anything reaches the host
: >"$FAKE_LOG"
fails fh install me@dgx | grep -q "No published fugue-helper build exists yet.*--from"; ok $? "install without --from says no build is published yet and to pass --from"
fails fh install me@dgx --from "$fake" --port 0 | grep -q "1 to 65535"; ok $? "install refuses port 0"
fails fh install me@dgx --from "$fake" --port 70000 | grep -q "1 to 65535"; ok $? "and port 70000"
fails fh install me@dgx --from "$fake" --port abc >/dev/null; ok $? "and a port that isn't a number"
fails fh install me@dgx --from "$fake" --models '/ok:/x; touch /tmp/pwned' | grep -q "isn't one"; ok $? "install refuses a models folder with shell characters"
fails fh install me@dgx --from "$fake" --models 'relative/dir' | grep -q "isn't one"; ok $? "and a relative one"
fails fh install me@dgx --from "$fake" --models '/a/../etc' | grep -q "isn't one"; ok $? "and one with .."
fails fh install me@dgx --from "$fake" --models '/a%h' | grep -q "isn't one"; ok $? "and a systemd specifier"
fails fh install me@dgx --from "$fake" --sha256 xyz | grep -q "64 hexadecimal"; ok $? "install refuses a sha256 that isn't 64 hex digits"
fails fh install me@dgx --from "$tmp/nowhere" | grep -q "isn't a file"; ok $? "install refuses a file that isn't there"
fails fh install me@dgx --from http://example.com/helper | grep -q "https URL"; ok $? "install refuses a plain http URL"
fails fh install me@dgx --from 'https://example.com/x;y"z' | grep -q "https URL"; ok $? "and an https URL with quotes in it"
fails fh install nobody@dgx --from "$fake" | grep -q "isn't added"; ok $? "and a host that isn't added"
grep -q 'fugue-helper' "$FAKE_LOG"; ok $((!$?)) "none of them reached the host"

# install against the fake host
: >"$FAKE_HOST/no-linger"; fails fh install me@dgx --from "$fake" | grep -q "enable-linger"; ok $? "install refuses without lingering, and says the command"
none_of "$bin" "$unit" "$key" "$rec" "$home/.local/share/startdgx/fugue-helper.upload"; ok $? "and creates nothing, the upload included"
rm -f "$FAKE_HOST/no-linger"; : >"$FAKE_HOST/tailnet-ip"
fails fh install me@dgx --from "$fake" | grep -q "no tailnet IPv4"; ok $? "install refuses a host with no tailnet address"
none_of "$bin" "$unit" "$key" "$rec"; ok $? "and creates nothing"
rm -f "$FAKE_HOST/tailnet-ip"
fails fh install me@dgx --from "$fake" --sha256 "$(printf 0%.0s {1..64})" | grep -q "nothing was installed"; ok $? "a wrong --sha256 is refused on the host"
none_of "$bin" "$unit" "$key" "$rec" "$home/.local/share/startdgx/fugue-helper.upload"; ok $? "and installs nothing"
printf 'not a binary\n' >"$tmp/junk"; fails fh install me@dgx --from "$tmp/junk" | grep -q "neither the helper binary"; ok $? "a file that is neither a binary nor an archive is refused"
none_of "$bin" "$unit" "$key" "$rec"; ok $? "and installs nothing"
out=$(fh install me@dgx --from "$fake" --sha256 "$sum" --port 9000 --models '/srv/m:~/models' --json); ok $? "install with a right --sha256 succeeds"
printf '%s' "$out" | py 'd["installed"] and d["address"]=="http://100.64.0.10:9000" and d["binary_sha256"]=="'"$sum"'" and d["key_created"] and not d["started"] and not d["active"] and not d["enabled"]'; ok $? "it answers with the tailnet address, the binary's sha256, a new key, and not started"
cmp -s "$fake" "$bin" && [ -x "$bin" ]; ok $? "the binary is on the host and executable"
same "$(stat -c %a "$key")" 600 && [ "$(wc -c <"$key")" = 65 ]; ok $? "the key is a 64-digit hex line, mode 600"
grep -q -- "--listen 100.64.0.10 --port 9000 --key-file %h/.config/fugue/helper.key --models /srv/m:%h/models" "$unit"; ok $? "the unit listens on the tailnet address and port with the key file and the models"
grep -q 'daemon-reload' "$FAKE_HOST/calls" && ! grep -q 'systemctl --user enable\|systemctl --user restart' "$FAKE_HOST/calls"; ok $? "install reloaded systemd and did not start or enable it"
printf '%s' "$out" | grep -q "$(cat "$key")"; ok $((!$?)) "the install answer doesn't hold the key"
none_of "$home/.local/share/startdgx/fugue-helper.upload"; ok $? "the upload is gone"
py 'd["created_binary"] and d["created_unit"] and d["created_key"] and d["binary_sha256"]=="'"$sum"'" and d["created_dirs"]' <"$rec"; ok $? "the record says startdgx made the binary, unit and key, and the folders"
none_of "$FAKE_HOST/home/.local/share/startdgx/manifest.json"; ok $? "and no install manifest is written (that file means startdgx installed the engine)"

# status never shows the key
key_text=$(cat "$key")
fh status me@dgx --json | py 'd["installed"] and d["key"] is True and d["address"]=="http://100.64.0.10:9000" and d["binary_sha256"]=="'"$sum"'" and not d["active"] and not d["enabled"] and d["created"]["key"]'; ok $? "status: installed, address, sha256, key present, not running"
{ fh status me@dgx --json; fh status me@dgx; } | grep -q "$key_text"; ok $((!$?)) "status never prints the key"
fh status me@dgx | grep -q "stopped, does not start at boot"; ok $? "status in words"

# on and off
fh on me@dgx --json | py 'd["active"] and d["enabled"]'; ok $? "on starts it and has it start at boot"
grep -q 'systemctl --user enable --now fugue-helper.service' "$FAKE_HOST/calls"; ok $? "through systemctl --user enable --now"
fh status me@dgx --json | py 'd["active"] and d["enabled"]'; ok $? "status then says running and enabled"
fh off me@dgx --json | py 'not d["active"] and not d["enabled"]'; ok $? "off stops it and ends starting at boot"
grep -q 'systemctl --user disable --now fugue-helper.service' "$FAKE_HOST/calls"; ok $? "through systemctl --user disable --now"
: >"$FAKE_HOST/no-linger"; fails fh on me@dgx | grep -q "enable-linger"; ok $? "on refuses without lingering"
rm -f "$FAKE_HOST/no-linger"

# provider
fails fh provider me@dgx | grep -q "needs\|ask with --json\|secret"; ok $? "provider without --json is refused"
out=$(fh provider me@dgx --json); ok $? "provider --json succeeds"
printf '%s' "$out" | py 'd=={"name":"dgx","type":"fugue-helper","address":"http://100.64.0.10:9000","key":"'"$key_text"'"}'; ok $? "it prints the providers.json entry, with the host's name, address and key"

# re-install keeps the key, updates the binary and the unit
printf '\177ELF fake helper two\n' >"$fake"; sum2=$(sha256sum <"$fake" | cut -c1-64)
out=$(fh install me@dgx --from "$fake" --json --start); ok $? "installing again succeeds"
printf '%s' "$out" | py 'not d["key_created"] and d["binary_sha256"]=="'"$sum2"'" and d["started"] and d["active"] and d["enabled"] and d["port"]==8765'; ok $? "it keeps the key, installs the new binary, resets the port to the default and --start starts and enables it"
same "$(cat "$key")" "$key_text"; ok $? "the key file is unchanged"
grep -q -- "--port 8765 .*--models %h/.local/share/omarchy/agent-local/models$" "$unit"; ok $? "the unit has the new port and the default models folder"
py 'd["created_key"] and d["created_binary"] and d["created_unit"]' <"$rec"; ok $? "the record still says startdgx made them"
fh provider me@dgx --json | py 'd["key"]=="'"$key_text"'" and d["address"]=="http://100.64.0.10:8765"'; ok $? "provider gives the same key and the new address"

# archives
mkdir -p "$tmp/arch/helper-1"; printf '\177ELF in a gzip\n' >"$tmp/arch/helper-1/fugue-helper-cuda"; echo other >"$tmp/arch/helper-1/README"
tar -C "$tmp/arch" -czf "$tmp/helper.tar.gz" helper-1
fh install me@dgx --from "$tmp/helper.tar.gz" --sha256 "$(sha256sum <"$tmp/helper.tar.gz" | cut -c1-64)" >/dev/null; ok $? "a .tar.gz holding the helper installs, checked against its own sha256"
cmp -s "$tmp/arch/helper-1/fugue-helper-cuda" "$bin"; ok $? "the helper binary is what was in it"
if command -v zstd >/dev/null && tar --zstd -cf "$tmp/helper.tar.zst" -C "$tmp/arch" helper-1 2>/dev/null; then
  printf '\177ELF in a zstd\n' >"$tmp/arch/helper-1/fugue-helper-cuda"; tar --zstd -cf "$tmp/helper.tar.zst" -C "$tmp/arch" helper-1
  fh install me@dgx --from "$tmp/helper.tar.zst" >/dev/null; ok $? "a .tar.zst holding the helper installs"
  cmp -s "$tmp/arch/helper-1/fugue-helper-cuda" "$bin"; ok $? "the helper binary is what was in it"
fi
printf 'x\n' >"$tmp/arch/helper-1/other"; tar -C "$tmp/arch" -czf "$tmp/none.tar.gz" helper-1/other
cp "$bin" "$tmp/before-bin"; fails fh install me@dgx --from "$tmp/none.tar.gz" | grep -q "exactly one file named fugue-helper-cuda"; ok $? "an archive without the helper is refused"
cmp -s "$tmp/before-bin" "$bin"; ok $? "and the installed binary is untouched"

# a URL is downloaded on the host, with curl, https only; the URL goes to curl on stdin, not in any argument
cat >"$FAKE_HOSTBIN/curl" <<'F'
#!/usr/bin/env bash
printf '%s\n' "curl $*" >>"$FAKE_HOST/calls"
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift 2;; *) shift;; esac; done
url=$(sed -n 's/^url = "\(.*\)"$/\1/p'); printf '\177ELF from %s\n' "$url" >"$out"
F
chmod +x "$FAKE_HOSTBIN/curl"
url=https://example.com/fugue-helper-cuda; usum=$(printf '\177ELF from %s\n' "$url" | sha256sum | cut -c1-64)
fails fh install me@dgx --from "$url" | grep -q "needs --sha256"; ok $? "install --from a URL without --sha256 is refused"
fails fh install me@dgx --from "https://user:pw@example.com/x" --sha256 "$usum" | grep -q "user name or password"; ok $? "and so is a URL with a user name and password"
fails fh install me@dgx --from "https://example.com/x@y" --sha256 "$usum" >/dev/null; ok $? "or an @ in it"
fh install me@dgx --from "$url" --sha256 "$usum" >/dev/null; ok $? "install --from an https URL with its sha256 downloads on the host"
grep -q 'curl .*--proto =https --proto-redir =https .*-K -' "$FAKE_HOST/calls" && grep -q 'from https://example.com/fugue-helper-cuda' "$bin"; ok $? "with curl, https only, redirects too, and installs what it got"
grep '^curl' "$FAKE_HOST/calls" | grep -q 'example.com'; ok $((!$?)) "the URL is in no curl argument"
grep -q 'example.com' "$FAKE_LOG.args"; ok $((!$?)) "nor in the ssh command line"
fails fh install me@dgx --from "$url" --sha256 "$(printf 1%.0s {1..64})" | grep -q "nothing was installed"; ok $? "a download that doesn't match --sha256 is refused"
none_of "$home/.local/share/startdgx/fugue-helper.upload"; ok $? "and leaves no download behind"

# remove deletes only what install created
echo mine >"$home/.config/fugue/other"
fh remove me@dgx --keep-key --json | py 'any(r.endswith("/fugue-helper-cuda") for r in d["removed"]) and any(r.endswith("/fugue-helper.service") for r in d["removed"]) and not any(r.endswith("helper.key") for r in d["removed"]) and d["kept"][0]["why"]=="--keep-key"'; ok $? "remove --keep-key deletes the binary and unit and keeps the key"
none_of "$bin" "$unit" "$rec"; present "$key" "$home/.config/fugue/other"; ok $? "the key and other files stay, and the record goes"
grep -q 'systemctl --user disable --now fugue-helper.service' "$FAKE_HOST/calls"; ok $? "after stopping and disabling it"
fails fh remove me@dgx | grep -q "didn't install the Fugue helper"; ok $? "remove with nothing to remove says so"
fh install me@dgx --from "$fake" --json | py 'not d["key_created"]'; ok $? "installing after --keep-key keeps that key"
fh remove me@dgx >/dev/null; ok $? "remove (no flag)"
present "$key"; ok $? "doesn't delete a key startdgx didn't make this time (it was there before)"
rm -f "$key"; fh install me@dgx --from "$fake" --json | py 'd["key_created"]'; ok $? "a fresh install makes a key"
fh remove me@dgx >/dev/null; ok $? "remove"
none_of "$bin" "$unit" "$key" "$rec" "$home/.local/lib/fugue" "$home/.local/share/startdgx/fugue-helper.upload"; ok $? "deletes the binary, unit, key it made, the record and the empty folder it made"
present "$home/.config/fugue/other" "$home/.config/systemd/user"; ok $? "and nothing else"

# what was there before is never overwritten
fh remove me@dgx >/dev/null 2>&1; rm -rf "$home/.local/lib/fugue" "$unit" "$key" "$rec"
mkdir -p "$home/.local/lib/fugue" "$home/.config/fugue" "$home/.config/systemd/user"
printf '\177ELF by hand\n' >"$bin"; echo "[Unit]" >"$unit"; echo handkey >"$key"; chmod 644 "$key"
fails fh install me@dgx --from "$fake" | grep -q "exists and isn't startdgx's; move it aside"; ok $? "install refuses a binary or unit startdgx didn't create"
same "$(cat "$bin")" "$(printf '\177ELF by hand')" && same "$(cat "$unit")" "[Unit]" && none_of "$rec"; ok $? "and changes nothing"
rm -f "$bin"; fails fh install me@dgx --from "$fake" | grep -q "$unit exists and isn't startdgx's"; ok $? "a unit alone is enough to refuse"
none_of "$bin"; ok $? "(before the binary is written)"
rm -f "$unit"; ln -s /etc/passwd "$unit"; fails fh install me@dgx --from "$fake" | grep -q "exists and isn't startdgx's"; ok $? "a symlink at the unit is refused"
rm -f "$unit"; ln -s /etc/passwd "$bin"; fails fh install me@dgx --from "$fake" | grep -q "exists and isn't startdgx's"; ok $? "and one at the binary"
rm -f "$bin"; mv "$key" "$key.real"; ln -s "$key.real" "$key"; fails fh install me@dgx --from "$fake" | grep -q "is a symlink"; ok $? "and one at the key"
rm -f "$key"; mv "$key.real" "$key"
fh install me@dgx --from "$fake" --json | py 'not d["key_created"] and d["created"]["binary"] and d["created"]["unit"] and not d["created"]["key"]'; ok $? "a key that was there is kept, and not claimed"
same "$(cat "$key")" handkey && same "$(stat -c %a "$key")" 600; ok $? "and made private (the helper refuses a key others can read)"
fh remove me@dgx >/dev/null; ok $? "remove"
none_of "$bin" "$unit"; present "$key"; ok $? "leaves the key it didn't make"

# provider refuses a key others can read, or a symlink
fh install me@dgx --from "$fake" >/dev/null; chmod 644 "$key"
fails fh provider me@dgx --json | grep -q "can be read by others"; ok $? "provider refuses a key file others can read"
chmod 600 "$key"; mv "$key" "$key.real"; ln -s "$key.real" "$key"
fails fh provider me@dgx --json | grep -q "no key yet"; ok $? "and a symlinked one"
rm -f "$key"; mv "$key.real" "$key"

# remove leaves a file that changed since install
echo tampered >>"$bin"; echo "# edited" >>"$unit"
fh remove me@dgx --json | py 'len(d["kept"])>=2 and all("changed" in k["why"] for k in d["kept"] if k["path"].endswith(("cuda","service")))'; ok $? "remove leaves a binary or unit changed since startdgx wrote it, and says so"
present "$bin" "$unit"; none_of "$rec"; ok $? "(and drops the record)"
rm -f "$bin" "$unit" "$key"

# the models folders: only ~/... or absolute, never the whole home or root, never a trailing newline
t="~"; for m in $'/models\n' "${t}bob/x" "/" "$t" "$t/"; do fails fh install me@dgx --from "$fake" --models "$m" | grep -q "isn't one"; ok $? "install refuses the models folder $(printf '%s' "$m" | tr '\n' '+')"; done
fails fh install me@dgx --from "$fake" --sha256 "$sum"$'\n' | grep -q "64 hexadecimal"; ok $? "and a sha256 with a newline after it"
# an archive with a newline in a member name
python3 - "$tmp" <<'P'
import io, sys, tarfile
with tarfile.open(sys.argv[1] + "/nl.tar.gz", "w:gz") as t:
  for name in ("a/fugue-helper-cuda", "b\nc/fugue-helper-cuda"):
    info = tarfile.TarInfo(name); data = b"\x7fELF x"; info.size = len(data); t.addfile(info, io.BytesIO(data))
P
fails fh install me@dgx --from "$tmp/nl.tar.gz" | grep -q "backslash or a newline"; ok $? "an archive with a newline in a member name is refused"
none_of "$bin" "$unit" "$rec"; ok $? "and installs nothing"
#@part end
echo "1..$n"; exit $bad
