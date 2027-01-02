#!/bin/bash
# Smoke tests for telegram.sh. No network access: everything runs in -n
# (dry-run) mode against a copy of the script in a temp directory, with
# HOME pointed there so user config files can't interfere.
set -u

cd "$(dirname "$0")" || exit 1
SCRIPT_SRC="$PWD/telegram"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cp "$SCRIPT_SRC" "$TMP/telegram"
cd "$TMP" || exit 1

PASS=0
FAIL=0

# run <args...>  - run the script isolated from the caller's environment.
run() {
	env -u TELEGRAM_TOKEN -u TELEGRAM_CHAT HOME="$TMP" "$@"
}

# indent <text> - print text indented for failure details.
indent() {
	while IFS= read -r l; do printf '       %s\n' "$l"; done <<< "$1"
}

# t <name> <expected_exit> <expected_pattern> -- <cmd...>
# Pattern is a fixed string; prefix with '!' to assert absence; '-' skips.
t() {
	local name="$1" want_exit="$2" want="$3"
	shift 3
	[ "$1" = "--" ] && shift
	local out rc
	out=$(run "$@" 2>&1)
	rc=$?
	if [ "$rc" != "$want_exit" ]; then
		echo "FAIL: $name - exit $rc, expected $want_exit"
		indent "$out"
		FAIL=$((FAIL + 1))
		return
	fi
	if [ "$want" != "-" ]; then
		if [ "${want:0:1}" = "!" ]; then
			if grep -qF -- "${want:1}" <<< "$out"; then
				echo "FAIL: $name - output must NOT contain: ${want:1}"
				indent "$out"
				FAIL=$((FAIL + 1))
				return
			fi
		elif ! grep -qF -- "$want" <<< "$out"; then
			echo "FAIL: $name - output does not contain: $want"
			indent "$out"
			FAIL=$((FAIL + 1))
			return
		fi
	fi
	echo "ok:   $name"
	PASS=$((PASS + 1))
}

### Configuration precedence ##################################################
printf 'CHATS=(111 222)\n' > .telegram.sh.conf

t "config CHATS used when no -c given"      0 "chat_id=111" -- ./telegram -t T -n hi
t "CLI -c overrides config CHATS"           0 "chat_id=999" -- ./telegram -t T -c 999 -n hi
t "CLI -c: config chats are NOT used"       0 "!chat_id=111" -- ./telegram -t T -c 999 -n hi
t "env TELEGRAM_CHAT overrides config"      0 "chat_id=333" -- env TELEGRAM_CHAT=333 ./telegram -t T -n hi
t "CLI -c overrides env TELEGRAM_CHAT"      0 "chat_id=777" -- env TELEGRAM_CHAT=333 ./telegram -t T -c 777 -n hi

rm -f .telegram.sh.conf

### Files with special characters #############################################
: > "my file.txt"

t "file with spaces stays one curl arg"     0 'document=@\"my\ file.txt\"' -- ./telegram -t T -c 1 -n -f "my file.txt" cap
t "image and video flags accepted"          0 "sendVideo" -- ./telegram -t T -c 1 -n -V "my file.txt" cap

### Usage errors and exit codes ###############################################
t "invalid option exits 2"                  2 "Invalid option" -- ./telegram -Z
t "missing option argument exits 2"         2 "needs an argument" -- ./telegram -T
t "-h exits 0 and prints usage"             0 "Usage" -- ./telegram -h
t "no token exits 1"                        1 "No bot token" -- ./telegram -c 1 -n hi
t "no chats exits 1"                        1 "No chat(s)" -- ./telegram -t T -n hi
t "no message exits 1"                      1 "Neither text" -- ./telegram -t T -c 1 -n
t "-f and -i conflict"                      1 "at the same time" -- ./telegram -t T -c 1 -n -f "my file.txt" -i "my file.txt"
t "-C and -r conflict"                      1 "not both" -- ./telegram -t T -c 1 -n -C -r hi
t "nonexistent file exits 1"                1 "does not exist" -- ./telegram -t T -c 1 -n -f no-such-file.bin

### Message formatting ########################################################
t "-C wraps text in code fences"            0 '```' -- ./telegram -t T -c 1 -n -C hi
t "-M sets parse_mode"                      0 "parse_mode=Markdown" -- ./telegram -t T -c 1 -n -M hi
t "-D sets link_preview_options"            0 "is_disabled" -- ./telegram -t T -c 1 -n -D hi
t "-N sets disable_notification"            0 "disable_notification=true" -- ./telegram -t T -c 1 -n -N hi
t "-T prepends bold title with -M"          0 '*Title*' -- ./telegram -t T -c 1 -n -M -T Title hi
t "stdin message via -"                     0 "Text: from stdin" -- bash -c 'echo "from stdin" | ./telegram -t T -c 1 -n -'

### Editing messages (-e) and message ids (-I) ################################
t "-e with -V uses editMessageMedia"        0 "editMessageMedia" -- ./telegram -t T -n -e 123:45 -V "my file.txt" cap
t "-e media JSON is InputMediaVideo"        0 'media=\{\"type\":\"video\"' -- ./telegram -t T -n -e 123:45 -V "my file.txt" cap
t "-e passes message_id"                    0 "message_id=45" -- ./telegram -t T -n -e 123:45 -V "my file.txt" cap
t "-e splits chat_id from target"           0 "chat_id=123" -- ./telegram -t T -n -e 123:45 -V "my file.txt" cap
t "-e negative chat id accepted"            0 "chat_id=-100987" -- ./telegram -t T -n -e -100987:45 -V "my file.txt" cap
# token "SECRET" (not "T"): mask_token would mangle the literal "editMessageText"
t "-e text only uses editMessageText"       0 "editMessageText" -- ./telegram -t SECRET -n -e 123:45 "new text"
t "-e works without -c"                     0 "!No chat(s)" -- ./telegram -t T -n -e 123:45 hi
t "-e bad target rejected"                  1 "Invalid -e target" -- ./telegram -t T -n -e nonsense -V "my file.txt" cap
t "-I flag accepted"                        0 - -- ./telegram -t T -c 1 -n -I hi

### Offline queue (-q) and drain (-d) #########################################
# Point the script at an unreachable API so sends fail fast (transient error).
printf 'URL="http://127.0.0.1:9/bot"\nCURL_OPTIONS="-s --connect-timeout 1 --max-time 2"\n' > .telegram.sh.conf

t "failed send is queued with -q"           1 "Queued 1 failed" -- ./telegram -t 12:AB -c 111 -q qdir "hello queue"
t "queue file exists"                       0 "q-" -- bash -c 'ls qdir'
t "queue file stores target"                0 "target=111" -- bash -c 'cat qdir/q-*.msg'
t "queue file stores base64 text"           0 "text=$(printf hello\ queue | base64)" -- bash -c 'cat qdir/q-*.msg'
t "drain keeps transient failure"           0 "q-" -- bash -c './telegram -d qdir >/dev/null 2>&1; ls qdir'
t "drain expires old entries"               0 "!q-" -- bash -c 'sed -i.bak "s/^created=.*/created=1/" qdir/q-*.msg && rm -f qdir/*.bak; ./telegram -d qdir -x 10 "expired" >/dev/null 2>&1; ls qdir'
t "drain drops malformed entry"             0 "!q-" -- bash -c 'printf "token=zzz\ntarget=bad\n" > qdir/q-1-1-1.msg; ./telegram -d qdir >/dev/null 2>&1; ls qdir'
t "drain of missing dir fails"              1 "does not exist" -- ./telegram -d no-such-dir
rm -rf qdir .telegram.sh.conf

### Size limits ###############################################################
dd if=/dev/zero of=big.bin bs=1024 count=11264 2>/dev/null

t "11MB photo rejected (10MB limit)"        1 "10MB" -- ./telegram -t T -c 1 -n -i big.bin
t "11MB document accepted (50MB limit)"     0 - -- ./telegram -t T -c 1 -n -f big.bin cap

rm -f big.bin

### Token hygiene #############################################################
t "dry-run masks the token"                 0 "!123456:FULLSECRETTOKEN" -- ./telegram -t "123456:FULLSECRETTOKEN" -c 1 -n hi
t "verbose masks the token"                 0 "!123456:FULLSECRETTOKEN" -- ./telegram -t "123456:FULLSECRETTOKEN" -c 1 -n -v hi

### Isolated service config (-g), fd 3 curl URL, idempotent -e, and -u ########
printf 'TELEGRAM_TOKEN="999888:SYNTHETIC_SVC_TOKEN"\nTELEGRAM_CHAT="424242"\n' > svc.conf
printf 'CHATS=(111111)\nTELEGRAM_TOKEN="000:WRONG_DEFAULT_TOKEN"\n' > .telegram.sh.conf

t "-g ignores default configs and TELEGRAM_CHAT env" 0 "chat_id=424242" -- env TELEGRAM_CHAT=777777 TELEGRAM_TOKEN=000:WRONG_ENV ./telegram -g svc.conf -n hi
t "-g does not use default config chats"    0 "!chat_id=111111" -- env TELEGRAM_CHAT=777777 ./telegram -g svc.conf -n hi
t "-g does not use env TELEGRAM_CHAT"       0 "!chat_id=777777" -- env TELEGRAM_CHAT=777777 ./telegram -g svc.conf -n hi
t "-g empty string fails without fallback"  1 "Cannot read config file" -- ./telegram -g "" -n hi
t "-g missing file fails immediately"       1 "Cannot read config file" -- ./telegram -g no-such-svc.conf -n hi
t "-g directory fails immediately"          1 "Cannot read config file" -- ./telegram -g . -n hi
printf 'false\nTELEGRAM_TOKEN="999888:SYNTHETIC_SVC_TOKEN"\n' > broken.conf
t "-g failing command mid-file fails"       1 "Invalid config file" -- ./telegram -g broken.conf -n hi
printf 'TOKEN="111:AAA_TOK"\nTELEGRAM_TOKEN="222:BBB_TOK"\nTELEGRAM_CHAT="424242"\n' > conflict1.conf
printf 'TELEGRAM_TOKEN="222:BBB_TOK"\nTOKEN="111:AAA_TOK"\nTELEGRAM_CHAT="424242"\n' > conflict2.conf
t "-g rejects conflicting TOKEN then TELEGRAM_TOKEN" 1 "Conflicting TOKEN and TELEGRAM_TOKEN" -- ./telegram -g conflict1.conf -n hi
t "-g rejects conflicting TELEGRAM_TOKEN then TOKEN" 1 "Conflicting TOKEN and TELEGRAM_TOKEN" -- ./telegram -g conflict2.conf -n hi
printf 'echo x >> "%s/src_count"\nexport TELEGRAM_TOKEN="999888:SYNTHETIC_SVC_TOKEN"\nTELEGRAM_CHAT="424242"\n' "$PWD" > once.conf
rm -f src_count
t "-g sources config file once"             0 "chat_id=424242" -- ./telegram -g once.conf -n hi
t "-g evaluated config exactly 1 time"      0 "COUNT=1" -- awk 'END{print "COUNT=" NR}' src_count
rm -f .telegram.sh.conf broken.conf conflict1.conf conflict2.conf once.conf src_count

# Mock curl binary to verify:
# 1) token NEVER appears in child curl's argv ($@), environ, or stderr/stdout logs
# 2) stdin still delivers message text while /dev/fd/3 delivers the URL
# 3) -e treats 400 "message is not modified" as idempotent exit 0 (still printing msgid with -I)
# 4) -e fails permanently on 400 "message to edit not found"
# 5) -u passes offset and timeout to getUpdates
mkdir -p mockbin
cat > mockbin/curl << 'EOF'
#!/bin/bash
printf 'ARGV:%s\n' "$*" > "$MOCK_LOG.argv"
env > "$MOCK_LOG.env"
cat /dev/fd/3 > "$MOCK_LOG.fd3"
if [ "${MOCK_READ_STDIN:-1}" = "1" ]; then
	cat > "$MOCK_LOG.stdin"
fi
printf '%s\n' "$MOCK_RESP"
exit "${MOCK_EXIT:-0}"
EOF
chmod +x mockbin/curl

t "send hides token from curl argv and prints msgid" 0 "msgid 424242 77" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_send" TELEGRAM_TOKEN="999888:SYNTHETIC_SVC_TOKEN" \
	MOCK_RESP='{"ok":true,"result":{"message_id":77}}' \
	./telegram -g svc.conf -I -H -D "hello board"
t "send curl argv has no synthetic token"   0 "!SYNTHETIC_SVC_TOKEN" -- cat m_send.argv
t "send curl env has no synthetic token"    0 "!SYNTHETIC_SVC_TOKEN" -- cat m_send.env
t "send fd3 carries target sendMessage URL" 0 "bot999888:SYNTHETIC_SVC_TOKEN/sendMessage" -- cat m_send.fd3
t "send stdin carries message body"         0 "hello board" -- cat m_send.stdin
t "ordinary sends omit reply_markup"        0 "!reply_markup" -- cat m_send.argv

### Inline keyboards and button acknowledgements ##############################
keyboard='{"inline_keyboard":[[{"text":"Use A; B","callback_data":"choose:1"}]]}'
t "-K sends an inline keyboard with text"   0 "msgid 424242 77" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_keys" \
	MOCK_RESP='{"ok":true,"result":{"message_id":77}}' \
	./telegram -g svc.conf -I -K "$keyboard" "Choose"
t "-K passes literal JSON"                  0 "--form-string reply_markup=$keyboard" -- cat m_keys.argv
t "-K does not change the message"          0 "Choose" -- cat m_keys.stdin
t "-K allows removing buttons on edit"      0 - -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_clear" \
	MOCK_RESP='{"ok":true,"result":{"message_id":77}}' \
	./telegram -g svc.conf -e 424242:77 -K '{"inline_keyboard":[]}' "Chosen"
t "-K clears the keyboard"                  0 'reply_markup={"inline_keyboard":[]}' -- cat m_clear.argv
t "-K keeps the text edit method"           0 "/editMessageText" -- cat m_clear.fd3
t "-K rejects media"                        2 "-K" -- ./telegram -g svc.conf -n -K "$keyboard" -f "my file.txt" caption
t "-K rejects empty markup"                 2 "-K" -- ./telegram -g svc.conf -n -K "" "Choose"
t "-K rejects actions"                      2 "-K" -- ./telegram -g svc.conf -n -u -K "$keyboard"
t "-K rejects queueing"                     2 "-K" -- ./telegram -g svc.conf -n -q qdir -K "$keyboard" "Choose"

t "-Q acknowledges a button tap"            0 "!SYNTHETIC_SVC_TOKEN" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_ack" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok":true,"result":true}' \
	./telegram -g svc.conf -v -Q 123 -- "Answer saved"
t "-Q calls answerCallbackQuery"            0 "/answerCallbackQuery" -- cat m_ack.fd3
t "-Q uses the query ID"                    0 "--form-string callback_query_id=123" -- cat m_ack.argv
t "-Q sends the notification"               0 "--form-string text=Answer saved" -- cat m_ack.argv
t "-Q ignores configured chats"             0 "!chat_id=" -- cat m_ack.argv
t "-Q keeps tokens out of curl arguments"   0 "!SYNTHETIC_SVC_TOKEN" -- cat m_ack.argv
t "-Q keeps tokens out of curl environment" 0 "!SYNTHETIC_SVC_TOKEN" -- cat m_ack.env
t "-Q works without a chat or text"         0 "!text=" -- ./telegram -t SECRET -n -Q 123
t "-Q dry run masks tokens"                 0 "!SYNTHETIC_SVC_TOKEN" -- ./telegram -g svc.conf -n -Q 123
t "-Q rejects an empty ID"                  2 "-Q" -- ./telegram -g svc.conf -n -Q "" accepted
t "-Q rejects explicit recipients"          2 "-Q" -- ./telegram -g svc.conf -n -Q 123 -c 424242 accepted
t "-Q rejects a preceding poll flag"        2 "-Q" -- ./telegram -g svc.conf -n -u -Q 123
t "-Q rejects a following poll flag"        2 "-Q" -- ./telegram -g svc.conf -n -Q 123 -u
t "-Q rejects multiple notifications"      2 "-Q" -- ./telegram -g svc.conf -n -Q 123 -- "one" "two"
t "-Q rejects multiple callback IDs"        2 "-Q" -- ./telegram -g svc.conf -n -Q 123 -Q 456
t "-Q cannot edit a message"                2 "-Q" -- ./telegram -g svc.conf -n -Q 123 -e 424242:77 accepted
t "-Q rejects expired callbacks"            1 "Telegram error 400" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_expired" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok":false,"error_code":400,"description":"Bad Request: query is too old"}' \
	./telegram -g svc.conf -j -Q 123
t "-Q error output masks token"             1 "!SYNTHETIC_SVC_TOKEN" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_ackerror" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok":false,"error_code":401,"description":"Unauthorized 999888:SYNTHETIC_SVC_TOKEN"}' \
	./telegram -g svc.conf -Q 123

t "-e message is not modified exits 0 and keeps msgid" 0 "msgid 424242 77" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_edit_same" \
	MOCK_RESP='{"ok":false,"error_code":400,"description":"Bad Request: message is not modified"}' \
	./telegram -g svc.conf -I -H -D -e 424242:77 "hello board"
t "-e without jq also treats message is not modified as 0" 0 "msgid 424242 77" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_edit_nojq" \
	MOCK_RESP='{"ok":false,"error_code":400,"description":"Bad Request: message is not modified"}' \
	./telegram -g svc.conf -j -I -e 424242:77 "hello board"
t "edit curl argv has no synthetic token"   0 "!SYNTHETIC_SVC_TOKEN" -- cat m_edit_same.argv
t "edit fd3 carries editMessageText URL"    0 "bot999888:SYNTHETIC_SVC_TOKEN/editMessageText" -- cat m_edit_same.fd3
t "-e accepts @channel:msgid target"        0 "msgid @my_chan_01 77" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_edit_chan" \
	MOCK_RESP='{"ok":true,"result":{"message_id":77}}' \
	./telegram -g svc.conf -I -H -e @my_chan_01:77 "hello channel"

t "-e deleted message exits 1 permanently"  1 "message to edit not found - permanent" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_edit_gone" \
	MOCK_RESP='{"ok":false,"error_code":400,"description":"Bad Request: message to edit not found"}' \
	./telegram -g svc.conf -a 3 -e 424242:77 "hello board"
t "edit failure output masks synthetic token" 0 "!SYNTHETIC_SVC_TOKEN" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_edit_leak" \
	MOCK_RESP='{"ok":false,"error_code":400,"description":"Echo 999888:SYNTHETIC_SVC_TOKEN"}' \
	bash -c './telegram -g svc.conf -e 424242:77 "hi" 2>&1 || true'

t "-u getUpdates with -o and -w outputs JSON" 0 '"update_id":105' -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_upd" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok":true,"result":[{"update_id":105,"message":{"message_id":9,"text":"1"}}]}' \
	./telegram -g svc.conf -u -o 105 -w 15
t "getUpdates curl argv has no synthetic token" 0 "!SYNTHETIC_SVC_TOKEN" -- cat m_upd.argv
t "getUpdates curl argv extends max-time for -w" 0 "--max-time 30" -- cat m_upd.argv
t "getUpdates fd3 carries offset and timeout" 0 "&offset=105&timeout=15" -- cat m_upd.fd3
t "-u requests button taps"                 0 "%22callback_query%22" -- cat m_upd.fd3
t "-u without jq accepts spaced ok: true"   0 '"update_id": 106' -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_upd_sp" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok": true, "result": [{"update_id": 106}]}' \
	./telegram -g svc.conf -j -u -o 106
t "429 surfaces retry_after in stderr"      1 "retry_after=42" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_429" \
	MOCK_RESP='{"ok":false,"error_code":429,"description":"Too Many Requests","parameters":{"retry_after":42}}' \
	./telegram -g svc.conf "hi"
t "429 without jq surfaces retry_after without leaking extra fields" 0 "!SECRET_USER_TEXT" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_429_nj" \
	MOCK_RESP='{"ok": false, "error_code": 429, "description": "Too Many Requests", "parameters": {"retry_after": 17}, "leaked": "SECRET_USER_TEXT"}' \
	bash -c './telegram -g svc.conf -j "hi" 2>&1 || true'
t "429 without jq includes retry_after=17"  1 "retry_after=17" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_429_nj2" \
	MOCK_RESP='{"ok": false, "error_code": 429, "description": "Too Many Requests", "parameters": {"retry_after": 17}}' \
	./telegram -g svc.conf -j "hi"
t "-u API failure exits 1 and masks token"  1 "!SYNTHETIC_SVC_TOKEN" -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_upd_err" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok":false,"error_code":401,"description":"Unauthorized 999888:SYNTHETIC_SVC_TOKEN"}' \
	./telegram -g svc.conf -u -o 1
t "invalid -o offset exits 2"               2 "Invalid -o offset" -- ./telegram -g svc.conf -u -o abc
t "invalid -w timeout exits 2"              2 "Invalid -w timeout" -- ./telegram -g svc.conf -u -w -5

: > "avatar.jpg"
t "-A without -c calls setMyProfilePhoto"   0 - -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_av_bot" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok":true,"result":true}' \
	./telegram -g svc.conf -A avatar.jpg
t "bot avatar curl argv has no synthetic token" 0 "!SYNTHETIC_SVC_TOKEN" -- cat m_av_bot.argv
t "bot avatar curl argv bounds max-time 20" 0 "--max-time 20" -- cat m_av_bot.argv
t "bot avatar fd3 carries setMyProfilePhoto" 0 "bot999888:SYNTHETIC_SVC_TOKEN/setMyProfilePhoto" -- cat m_av_bot.fd3

t "-A with -c calls setChatPhoto"           0 - -- \
	env PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_av_chat" MOCK_READ_STDIN=0 \
	MOCK_RESP='{"ok":true,"result":true}' \
	./telegram -g svc.conf -c -100555 -A avatar.jpg
t "chat avatar curl argv has no synthetic token" 0 "!SYNTHETIC_SVC_TOKEN" -- cat m_av_chat.argv
t "chat avatar fd3 carries setChatPhoto"    0 "bot999888:SYNTHETIC_SVC_TOKEN/setChatPhoto" -- cat m_av_chat.fd3

# Verify relative `-g svc.conf` never picks up a same-named file from PATH,
# accidental space after `=` fails without echoing secret, mid-file error before valid last line fails,
# and `-g <conf> -q/-d` preserves isolated config URL without leaking token.
mkdir -p pathdecoy q_iso fakehome
cat > pathdecoy/svc.conf <<'EOF'
TELEGRAM_TOKEN="111111:PATH_DECOY_TOKEN"
TELEGRAM_CHAT="777777"
EOF
t "relative -g svc.conf ignores same-named file in PATH" 0 "msgid 424242 88" -- \
	env PATH="$PWD/pathdecoy:$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_relpath" \
	MOCK_RESP='{"ok":true,"result":{"message_id":88}}' \
	./telegram -g svc.conf -I "path check"
t "relative -g used local token not PATH decoy" 0 "!PATH_DECOY_TOKEN" -- cat m_relpath.fd3

cat > space_err.conf <<'EOF'
TELEGRAM_TOKEN= 999888:SPACE_LEAK_SECRET
TELEGRAM_CHAT="424242"
EOF
t "-g rejects space after = without leaking secret" 1 "!SPACE_LEAK_SECRET" -- \
	./telegram -g space_err.conf -n "hi"

cat > mid_err.conf <<'EOF'
false
TELEGRAM_TOKEN="999888:MID_FILE_SECRET"
TELEGRAM_CHAT="424242"
EOF
t "-g mid-file failing command fails even with valid last line" 1 "Invalid config file" -- \
	./telegram -g mid_err.conf -n "hi"

cat > fakehome/.telegram.sh.conf <<'EOF'
URL="https://wrong-default-host.example.test/bot"
TELEGRAM_TOKEN="000000:WRONG_HOME_TOKEN"
TELEGRAM_CHAT="999999"
EOF
cat > iso_q.conf <<'EOF'
URL="https://isolated-svc.example.test/bot"
TELEGRAM_TOKEN="999888:ISO_QUEUE_TOKEN"
TELEGRAM_CHAT="424242"
EOF
t "-g queue buffers 503 failure" 1 "Queued 1 failed" -- \
	env HOME="$PWD/fakehome" PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_q1" \
	MOCK_RESP='{"ok":false,"error_code":503,"description":"Service Unavailable"}' \
	./telegram -g iso_q.conf -a 1 -q q_iso "queued payload"
t "-g drain preserves isolated config URL" 0 - -- \
	env HOME="$PWD/fakehome" PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_qd" \
	MOCK_RESP='{"ok":true,"result":{"message_id":91}}' \
	./telegram -g iso_q.conf -a 1 -d q_iso
t "-g drain fd3 used isolated URL" 0 "https://isolated-svc.example.test/bot999888:ISO_QUEUE_TOKEN/sendMessage" -- cat m_qd.fd3
t "-g drain curl argv has no queue token" 0 "!ISO_QUEUE_TOKEN" -- cat m_qd.argv
t "-g drain curl env has no queue token"  0 "!ISO_QUEUE_TOKEN" -- cat m_qd.env

# Also verify `-g <conf> -d <dir> -x 1` expiry notice uses isolated config URL without leaking token.
env HOME="$PWD/fakehome" PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_qx1" \
	MOCK_RESP='{"ok":false,"error_code":503,"description":"Service Unavailable"}' \
	./telegram -g iso_q.conf -a 1 -q q_iso "soon expired" >/dev/null 2>&1 || true
sed -i.bak 's/^created=.*/created=1/' q_iso/q-*.msg && rm -f q_iso/*.bak
t "-g drain expiry notice preserves isolated URL" 0 "Expired queue entry" -- \
	env HOME="$PWD/fakehome" PATH="$PWD/mockbin:$PATH" MOCK_LOG="$PWD/m_qxd" \
	MOCK_RESP='{"ok":true,"result":{"message_id":92}}' \
	./telegram -g iso_q.conf -a 1 -d q_iso -x 10 "expired notice"
t "-g drain expiry fd3 used isolated URL" 0 "https://isolated-svc.example.test/bot999888:ISO_QUEUE_TOKEN/sendMessage" -- cat m_qxd.fd3

rm -rf mockbin pathdecoy q_iso fakehome svc.conf space_err.conf mid_err.conf iso_q.conf m_send* m_edit* m_upd* m_429* m_av* m_relpath* m_q* avatar.jpg

### Summary ###################################################################
echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
