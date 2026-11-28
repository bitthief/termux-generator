#!/bin/bash
# opsbook/test-key-only-sshd.sh [repo] - the key-only sshd options and the bash.bashrc they write, tested without docker or a
# build: check_ssh_options refusals, then the generated bashrc run twice against a fake prefix with a stub sshd.
set -u
REPO="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
T="$(mktemp -d)"
pass=0; fail=0
ok() { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }

# shellcheck disable=SC1090  # the two functions are cut out of the steps file
source <(sed -n '/^check_ssh_options() {/,/^}/p;/^write_key_only_sshd_bashrc() {/,/^}/p' "$REPO/scripts/termux_generator_steps.sh")

KEY1='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGq7cJ5c0b8yX1Vb0m4bW5mQx2b2Wc8m0N0rJ8Vt9wQ1 test@example'
KEY2='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB2c4n8yP0eRk3T7m8Q2s9V0u6Y1x4Z7a3b5c8d9e0f1'
printf '%s\r\n# a comment\n\n%s\n' "$KEY1" "$KEY2" > "$T/keys.pub"
printf 'from="192.0.2.1" %s\n' "$KEY1" > "$T/opts.pub"
printf "%s; touch /tmp/pwned\n" "$KEY1" > "$T/inject.pub"
printf "ssh-ed25519 AAAA'x\n" > "$T/quote.pub"
: > "$T/empty.pub"

# shellcheck disable=SC2034  # read by check_ssh_options
run() { ( SSH_AUTHORIZED_KEYS_FILE="$1" SSH_PORT="$2" SSH_LISTEN_ADDRESS="$3"; check_ssh_options ) >/dev/null 2>&1; echo $?; }
[ "$(run "" 8022 "")" = 0 ] && ok "no key, defaults" || bad "no key, defaults"
[ "$(run "" 9022 "")" = 2 ] && ok "port without key refused" || bad "port without key refused"
[ "$(run "" 8022 127.0.0.1)" = 2 ] && ok "listen without key refused" || bad "listen without key refused"
[ "$(run "$T/keys.pub" 8022 127.0.0.1)" = 0 ] && ok "two keys, CRLF and a comment" || bad "two keys, CRLF and a comment"
[ "$(run "$T/opts.pub" 8022 "")" = 2 ] && ok "options refused" || bad "options refused"
[ "$(run "$T/inject.pub" 8022 "")" = 2 ] && ok "shell text refused" || bad "shell text refused"
[ "$(run "$T/quote.pub" 8022 "")" = 2 ] && ok "quote refused" || bad "quote refused"
[ "$(run "$T/empty.pub" 8022 "")" = 2 ] && ok "empty file refused" || bad "empty file refused"
[ "$(run "$T/missing.pub" 8022 "")" = 2 ] && ok "missing file refused" || bad "missing file refused"
[ "$(run "$T/keys.pub" 80 "")" = 2 ] && ok "port 80 refused" || bad "port 80 refused"
[ "$(run "$T/keys.pub" 70000 "")" = 2 ] && ok "port 70000 refused" || bad "port 70000 refused"
[ "$(run "$T/keys.pub" 8022x "")" = 2 ] && ok "port text refused" || bad "port text refused"
[ "$(run "$T/keys.pub" 8022 "127.0.0.1; id")" = 2 ] && ok "listen text refused" || bad "listen text refused"
[ "$(run "$T/keys.pub" 8022 "::1")" = 0 ] && ok "listen ::1" || bad "listen ::1"

# The generated bashrc, run twice against a fake prefix with a stub sshd.
export TERMUX_APP__USER_PATH="$T/data/data"
export TERMUX_APP__PACKAGE_NAME="termux.island"
PREFIX_DIR="$TERMUX_APP__USER_PATH/$TERMUX_APP__PACKAGE_NAME/files/usr"
mkdir -p "$PREFIX_DIR/etc/ssh" "$PREFIX_DIR/var/run" "$T/bin" "$T/home"
cat > "$T/bin/sshd" <<EOF
#!/bin/bash
echo "\$*" >> "$T/sshd.calls"
sleep 30 & echo \$! > "$PREFIX_DIR/var/run/sshd.pid"
EOF
chmod +x "$T/bin/sshd"
SSH_AUTHORIZED_KEYS_FILE="$T/keys.pub" SSH_PORT=8022 SSH_LISTEN_ADDRESS=127.0.0.1 write_key_only_sshd_bashrc "$T/bash.bashrc"
bash -n "$T/bash.bashrc" && ok "bashrc parses" || bad "bashrc parses"
grep -q passwd "$T/bash.bashrc" && bad "no passwd in the bashrc" || ok "no passwd in the bashrc"
for _ in 1 2; do HOME="$T/home" PATH="$T/bin:$PATH" bash "$T/bash.bashrc"; done
[ "$(wc -l < "$T/home/.ssh/authorized_keys")" = 2 ] && ok "two keys once after two starts" || bad "two keys once after two starts: $(cat "$T/home/.ssh/authorized_keys")"
grep -q $'\r' "$T/home/.ssh/authorized_keys" && bad "no CR in authorized_keys" || ok "no CR in authorized_keys"
cfg="$PREFIX_DIR/etc/ssh/sshd_config.termux-generator"
grep -qx 'PasswordAuthentication no' "$cfg" && grep -qx 'KbdInteractiveAuthentication no' "$cfg" && grep -qx 'Port 8022' "$cfg" \
  && grep -qx 'ListenAddress 127.0.0.1' "$cfg" && ok "sshd config lines" || bad "sshd config lines: $(cat "$cfg")"
[ "$(wc -l < "$T/sshd.calls")" = 1 ] && ok "sshd started once" || bad "sshd started $(wc -l < "$T/sshd.calls") times"
grep -q -- "-f $cfg" "$T/sshd.calls" && ok "sshd -f its own config" || bad "sshd -f its own config"
[ -x "$T/home/.termux/boot/start-sshd" ] && ok "boot script" || bad "boot script"
kill "$(cat "$PREFIX_DIR/var/run/sshd.pid")" 2>/dev/null
# no listen address: the empty line stays harmless
SSH_AUTHORIZED_KEYS_FILE="$T/keys.pub" SSH_PORT=8022 SSH_LISTEN_ADDRESS="" write_key_only_sshd_bashrc "$T/bash2.bashrc"
grep -q "ListenAddress" "$T/bash2.bashrc" && bad "no ListenAddress without --ssh-listen" || ok "no ListenAddress without --ssh-listen"
echo "$pass passed, $fail failed"
rm -rf "$T"
[ "$fail" = 0 ]
