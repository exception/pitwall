#!/bin/zsh
# Drives an isolated Pitwall instance end to end and captures screenshots.
# Never touches your real boards or sessions: everything lives in PITWALL_HOME.
#
#   scripts/ui-test.sh            # run all scenarios
#   scripts/ui-test.sh restore    # run one
#   UI_TEST_LANE=a scripts/ui-test.sh restore   # its own home, to run beside another
#
# Screenshots land in build/ui-test/<scenario>-*.png. A scenario fails if a
# check fails; the script exits non-zero if any did.
set -u
cd "${0:A:h}/.."
APP=build/dd/Build/Products/Debug/Pitwall.app
H=$APP/Contents/Helpers/pitwall
export PITWALL_HOME=$PWD/build/ui-test${UI_TEST_LANE:+-$UI_TEST_LANE}/home
# Unix socket paths max out at 103 bytes: long checkout paths (worktrees) get
# a short home in the temp dir instead, one per checkout.
if (( ${#PITWALL_HOME} + 13 > 103 )); then   # 13 = /run/app.sock
  PITWALL_HOME=${TMPDIR%/}/pw-ui-$(print -n $PWD${UI_TEST_LANE:-} | shasum | cut -c1-8)
fi
# Run from inside Pitwall, the shell carries the live app's socket and tile:
# drop them, or the helper would drive the real app instead of this one.
unset PITWALL_SOCKET PITWALL_TILE_ID PITWALL_BOARD_ID PITWALL_SESSION_ID PITWALL_CLI
OUT=build/ui-test${UI_TEST_LANE:+-$UI_TEST_LANE}
FAILED=0
mkdir -p $OUT

[[ -x build/widpid ]] || swiftc -O - -o build/widpid <<'SW'
import CoreGraphics
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 { print(w[kCGWindowNumber as String] as! Int); break }
SW

[[ -x build/greenpx ]] || swiftc -O scripts/greenpx.swift -o build/greenpx 2>/dev/null

# Track our own PID: other checkouts may be running test instances too.
start_app() { $APP/Contents/MacOS/Pitwall >$OUT/app.log 2>&1 & PID=$!; disown; sleep 4; }
# An app with a sheet open won't quit when asked; left running, it would share the next test's home.
stop_app() {
  [[ -n ${PID:-} ]] && kill $PID 2>/dev/null; sleep 1.2
  if [[ -n ${PID:-} ]] && kill -0 $PID 2>/dev/null; then sleep 3; kill -9 $PID 2>/dev/null; fi
  PID=
}
shot() { screencapture -x -o -l $(build/widpid $PID) $OUT/$1.png; }
reset() {
  [[ -S $PITWALL_HOME/run/daemon.sock ]] && echo '{"op":"shutdown"}' | nc -U $PITWALL_HOME/run/daemon.sock >/dev/null 2>&1
  rm -rf $PITWALL_HOME; sleep 0.3
}
check() { if eval "$2"; then echo "  ✓ $1"; else echo "  ✗ $1"; FAILED=1; fi }
tile_field() { $H tile list | python3 -c "import json,sys; print(next((t.get('$2') or '') for t in json.load(sys.stdin) if t['id']=='$1'))"; }

scenario_restore() {
  echo "restore: sessions survive an app restart with exact screen state"
  reset; start_app
  S=$($H tile new --cwd $PWD --title "Restore")
  sleep 2; $H tile send $S $'for i in 1 2 3; do printf "\\e[3%sm row %s\\e[0m\\n" $i $i; done; export MARK=$$\n'; sleep 1.5
  shot restore-before; stop_app; start_app; sleep 1; shot restore-after
  $H tile send $S $'echo "mark=$MARK pid=$$"\n'; sleep 1
  local txt=$($H tile read $S --bytes 2000)
  check "shell process survived" '[[ $txt =~ "mark=([0-9]+) pid=\\1" ]] || echo "$txt" | grep -Eq "mark=([0-9]+) pid=\1"'
  check "colored rows restored" 'echo "$txt" | grep -q " row 3"'
  stop_app
}

scenario_zoom() {
  echo "zoom: terminal grid never changes while zooming"
  reset; start_app
  S=$($H tile new --cwd $PWD --title "Zoom"); sleep 2
  $H tile send $S $'echo BEFORE $(stty size)\n'; sleep 1
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $PID) to true" \
    -e 'delay 0.3' -e 'tell application "System Events"' -e 'repeat 4 times' -e 'keystroke "-" using command down' -e 'delay 0.1' -e 'end repeat' \
    -e 'repeat 5 times' -e 'keystroke "=" using command down' -e 'delay 0.1' -e 'end repeat' -e 'end tell' >/dev/null
  sleep 1; shot zoom
  $H tile send $S $'echo AFTER $(stty size)\n'; sleep 1
  local txt=$($H tile read $S --bytes 2000)
  local b=$(echo "$txt" | grep -a '^BEFORE' | tail -1 | cut -d' ' -f2-) a=$(echo "$txt" | grep -a '^AFTER' | tail -1 | cut -d' ' -f2-)
  check "grid $b == $a" '[[ -n "$b" && "$b" == "$a" ]]'
  stop_app
}

scenario_status() {
  echo "status: hook events drive agent state, sub-agents and attention"
  reset; start_app
  A=$($H tile new --title "Agent" -- python3 -c 'import time; time.sleep(600)'); sleep 1
  echo '{"prompt":"Fix the flaky login test"}' | PITWALL_TILE_ID=$A $H hook UserPromptSubmit
  echo '{"tool_name":"Agent","tool_use_id":"t1","tool_input":{"description":"Find causes","subagent_type":"Explore"}}' | PITWALL_TILE_ID=$A $H hook PreToolUse
  echo '{"message":"Claude needs your permission to use Bash","notification_type":"permission_prompt"}' | PITWALL_TILE_ID=$A $H hook Notification
  sleep 1.5; shot status
  check "agent is waiting" '[[ $(tile_field $A state) == waiting ]]'
  check "sub-agent tile exists" '$H tile list | grep -q subagent'
  echo '{"last_assistant_message":"Fixed it."}' | PITWALL_TILE_ID=$A $H hook Stop; sleep 0.5
  check "agent is done after Stop" '[[ $(tile_field $A state) == done || $(tile_field $A state) == idle ]]'
  stop_app
}

scenario_background() {
  echo "background: work left running after a turn keeps the agent live, not Done"
  reset; start_app
  # A stand-in agent CLI named "claude" that leaves a command running in its
  # own session, the way Claude Code runs a background Bash call.
  mkdir -p $OUT/bin
  [[ -x $OUT/bin/claude ]] || cc -x c -o $OUT/bin/claude - <<'C'
#include <unistd.h>
int main(int c, char **v) { if (fork() == 0) { setsid(); execl("/bin/sleep", "sleep", c > 1 ? v[1] : "12", (char *)0); } for (;;) pause(); }
C
  A=$($H tile new --title "Agent" -- $PWD/$OUT/bin/claude 12); sleep 5.5   # one poll: seen as an agent
  echo '{"prompt":"Run the suite in the background"}' | PITWALL_TILE_ID=$A $H hook UserPromptSubmit
  echo '{"last_assistant_message":"Started the tests in the background."}' | PITWALL_TILE_ID=$A $H hook Stop; sleep 0.5
  check "turn ended with work running: idle, not done ($(tile_field $A state))" '[[ $(tile_field $A state) == idle ]]'
  check "background lists the command ($(tile_field $A background))" '[[ $(tile_field $A background) == sleep ]]'
  shot background
  sleep 24   # the command exits (~7s), poll notices (≤4s), 10s grace: nobody picked the turn back up
  check "settles to done once the work ends ($(tile_field $A state))" '[[ $(tile_field $A state) == done ]]'
  check "background cleared" '[[ -z $(tile_field $A background) ]]'

  # Background sub-agent: returns at once, finishes on SubagentStop.
  B=$($H tile new --title "Lead" -- python3 -c 'import time; time.sleep(600)'); sleep 1
  echo '{"prompt":"Audit deps"}' | PITWALL_TILE_ID=$B $H hook UserPromptSubmit
  echo '{"tool_name":"Agent","tool_use_id":"bg1","tool_input":{"description":"Audit deps","subagent_type":"general-purpose","run_in_background":true}}' | PITWALL_TILE_ID=$B $H hook PreToolUse
  echo '{"tool_name":"Agent","tool_use_id":"bg1","tool_response":{"status":"async_launched","agentId":"ag-1"}}' | PITWALL_TILE_ID=$B $H hook PostToolUse
  echo '{"last_assistant_message":"Auditing in the background."}' | PITWALL_TILE_ID=$B $H hook Stop; sleep 0.6
  check "sub-agent still working after its launch returned" '$H tile list | python3 -c "import json,sys; sys.exit(0 if any(t[\"kind\"]==\"subagent\" and t[\"state\"]==\"working\" for t in json.load(sys.stdin)) else 1)"'
  check "lead is idle with background work ($(tile_field $B background))" '[[ $(tile_field $B state) == idle && $(tile_field $B background) == "Audit deps" ]]'
  shot background-subagent
  echo '{"agent_id":"ag-1"}' | PITWALL_TILE_ID=$B $H hook SubagentStop; sleep 0.5
  check "sub-agent done on SubagentStop" '! $H tile list | grep -q "\"working\""'
  check "lead's background cleared" '[[ -z $(tile_field $B background) ]]'
  echo '{"last_assistant_message":"Audit done."}' | PITWALL_TILE_ID=$B $H hook Stop; sleep 0.5
  check "lead done after its follow-up turn" '[[ $(tile_field $B state) == done || $(tile_field $B state) == idle ]]'
  stop_app
}

scenario_fullscreen() {
  echo "fullscreen: a tile fills the window at 100% and restores its grid"
  reset; start_app
  S=$($H tile new --cwd $PWD --title "Full"); sleep 2
  $H tile send $S $'echo G1 $(stty size)\n'; sleep 0.8
  $H ui fullscreen $S >/dev/null; sleep 1
  $H tile send $S $'echo G2 $(stty size)\n'; sleep 0.8; shot fullscreen
  # Full screen survives a trip to another board and back.
  $H board new Elsewhere >/dev/null; sleep 0.8; $H board switch Home >/dev/null; sleep 1
  $H tile send $S $'echo G4 $(stty size)\n'; sleep 0.8; shot fullscreen-return
  local g4=$($H tile read $S --bytes 3000 | grep -a '^G4' | tail -1)
  local g2b=$($H tile read $S --bytes 3000 | grep -a '^G2' | tail -1)
  check "still full screen after switching boards ($g2b → $g4)" '[[ -n "$g4" && "${g4#G4 }" == "${g2b#G2 }" ]]'
  $H ui fullscreen $S >/dev/null; sleep 1
  $H tile send $S $'echo G3 $(stty size)\n'; sleep 0.8
  local txt=$($H tile read $S --bytes 3000)
  local g1=$(echo "$txt" | grep -a '^G1' | tail -1) g2=$(echo "$txt" | grep -a '^G2' | tail -1) g3=$(echo "$txt" | grep -a '^G3' | tail -1)
  check "full screen grid is bigger ($g1 → $g2)" '[[ "${g1#G1 }" != "${g2#G2 }" ]]'
  check "grid restored after exit ($g3)" '[[ "${g1#G1 }" == "${g3#G3 }" ]]'
  stop_app
}

scenario_approvals() {
  echo "approvals: a PermissionRequest waits for a decision made in the Inbox"
  reset; start_app
  A=$($H tile new --title "Agent" -- python3 -c 'import time; time.sleep(600)'); sleep 1
  ( echo '{"tool_name":"Bash","tool_input":{"command":"echo hi"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"echo:*"}],"behavior":"allow","destination":"session"}]}' \
      | PITWALL_TILE_ID=$A $H hook PermissionRequest > $OUT/approve-out.json ) &
  sleep 1.2
  check "agent waits for approval" '[[ $(tile_field $A state) == waiting ]]'
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $PID) to true" -e 'delay 0.3' \
    -e 'tell application "System Events" to keystroke "i" using command down' -e 'delay 0.6' -e 'tell application "System Events" to keystroke "A" using shift down' >/dev/null
  sleep 1.5; shot approvals
  check "hook returned allow + persistent rule" 'grep -q "\"behavior\":\"allow\"" $OUT/approve-out.json && grep -q localSettings $OUT/approve-out.json'
  check "agent resumed" '[[ $(tile_field $A state) == working ]]'
  stop_app
}

scenario_handoff() {
  echo "handoff: closing a linked tile leaves no stray line or arrowhead"
  reset; start_app
  A=$($H tile new --cwd $PWD --title "Up"); B=$($H tile new --cwd $PWD --title "Down"); sleep 1.5
  $H link $A $B --handoff; PITWALL_TILE_ID=$A $H status working "Building"; sleep 1.5; shot handoff-linked
  $H tile close $B; sleep 1; shot handoff-closed
  # No arrowhead-green pixels should remain once the downstream tile is gone.
  local n=$(build/greenpx $OUT/handoff-closed.png 930 780 1100 880)
  local n0=$(build/greenpx $OUT/handoff-linked.png 930 780 1100 880)
  check "arrowhead drawn while linked ($n0 green px)" '(( n0 >= 50 ))'
  check "no link remnants after close ($n green px)" '(( n < 20 ))'
  stop_app
}

scenario_watch() {
  echo "watch: command failures report to the agent and the PR tile follows GitHub"
  reset; start_app
  local ok=$($H watch --cwd $PWD -- 'echo all good'); local bad=$($H watch --cwd $PWD -- 'echo boom; exit 3')
  local live=$($H watch --cwd $PWD -- 'sleep 1; echo "src/a.ts(3,1): error TS2322: Type string is not number"; sleep 60')
  sleep 7
  check "passing command is done" '[[ $(tile_field $ok state) == done ]]'
  check "failing command is error with exit code" '[[ $(tile_field $bad state) == error && $(tile_field $bad message) == *"exit 3"* ]]'
  check "failure pattern detected while running" '[[ $(tile_field $live state) == error && $(tile_field $live message) == *TS2322* ]]'
  # An idle agent with --auto-send gets the failure typed in.
  local A=$($H tile new --cwd $PWD --title "Agent"); sleep 1.5
  echo '{"last_assistant_message":"ready"}' | PITWALL_TILE_ID=$A $H hook Stop
  rm -f $OUT/runs.txt
  local W=$(PITWALL_TILE_ID=$A $H watch --auto-send -- "echo run >> $OUT/runs.txt; echo 'FAIL src/login.test.ts'; exit 1"); sleep 4
  check "failure sent to linked agent" '$H tile read $A --bytes 6000 | grep -q "is failing"'
  echo '{"last_assistant_message":"fixed"}' | PITWALL_TILE_ID=$A $H hook Stop; sleep 4
  check "watch reruns when the agent finishes" '[[ $(wc -l < $OUT/runs.txt) -ge 2 ]]'
  local P=$($H pr https://github.com/cli/cli/pull/15052 --cwd $PWD); sleep 8
  shot watch
  check "PR tile loaded from gh" '[[ $(tile_field $P name) == "#15052"* ]]'
  check "merged PR shows its final state" '[[ $(tile_field $P state) == done && $(tile_field $P message) == Merged ]]'
  stop_app
}

scenario_boardtools() {
  echo "boardtools: layouts, search across terminals, self-restarting dev servers"
  reset; start_app
  local A=$($H tile new --cwd $PWD --title "One") B=$($H tile new --cwd $PWD --title "Two"); sleep 1.5
  local fa=$(tile_field $A frame)
  $H layout save "Side by side" >/dev/null
  $H tile move $A 2000 1500; sleep 0.5
  check "tile moved" '[[ $(tile_field $A frame) != $fa ]]'
  $H layout "Side by side"; sleep 0.8
  check "layout restored tile position" '[[ $(tile_field $A frame) == $fa ]]'
  check "layout listed" '$H layout list | grep -q "Side by side"'
  $H tile send $B $'echo needle-$((40+2))-found\n'; sleep 1
  check "search finds output in another tile" '$H search needle-42 | grep -q "$B"'
  check "regex search" '$H search "/needle-[0-9]+-found/" | grep -q needle-42-found'
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $PID) to true" -e 'delay 0.3' \
    -e 'tell application "System Events" to keystroke "f" using command down' -e 'delay 0.5' \
    -e 'tell application "System Events" to keystroke "needle"' >/dev/null
  sleep 1.2; shot search
  osascript -e 'tell application "System Events" to key code 53' >/dev/null; sleep 0.3
  local S=$($H server --cwd $PWD -- 'python3 -m http.server 8765 --bind 127.0.0.1'); sleep 6
  check "server opened a browser on its URL" '$H tile list | grep -q "127.0.0.1:8765"'
  local C=$($H server --cwd $PWD -- 'echo crashing; sleep 1; exit 7'); sleep 3.5
  check "crashed server restarts" '[[ $(tile_field $C message) == *"restarting"* || $(tile_field $C message) == Restarted ]]'
  sleep 2; shot server
  check "server restarted (state running again)" '[[ $(tile_field $C message) == Restarted || $(tile_field $C message) == *restarting* ]]'
  $H tile close $S; $H tile close $C
  stop_app
}

frame_field() { $H frame list | python3 -c "import json,sys; print(next((str(f.get('$2')) for f in json.load(sys.stdin) if f['id']=='$1'), ''))"; }

scenario_frames() {
  echo "frames: membership, placement inside frames, collapse with status"
  reset; start_app
  local A=$($H tile new --cwd $PWD --title "Alpha"); local B=$($H tile new --cwd $PWD --title "Beta"); sleep 1.2
  local F=$($H frame new --title "Feature X" $A); sleep 0.4
  check "frame owns its tile" '[[ $(tile_field $A frame_id) == $F ]]'
  check "other tile not a member" '[[ -z $(tile_field $B frame_id) ]]'
  $H tile move $B 4000 0; sleep 0.3
  $H tile focus $A; sleep 0.3
  local C=$($H tile new --cwd $PWD --title "Gamma"); sleep 0.8
  check "new tile next to a framed tile joins the frame" '[[ $(tile_field $C frame_id) == $F ]]'
  local D=$($H tile new --cwd $PWD --title "Delta" --frame $F); sleep 0.8
  check "'new terminal here' lands in the frame" '[[ $(tile_field $D frame_id) == $F ]]'
  local fr=$(frame_field $F frame) dr=$(tile_field $D frame)
  check "frame grew to contain its tiles" 'python3 -c "
f=list(map(int,\"$fr\".split(\",\")));t=list(map(int,\"$dr\".split(\",\")))
assert f[0]<=t[0] and f[1]<=t[1] and f[0]+f[2]>=t[0]+t[2] and f[1]+f[3]>=t[1]+t[3]"'
  $H tile move $C 9000 9000; sleep 0.6
  check "dragging a tile out leaves the frame" '[[ -z $(tile_field $C frame_id) ]]'
  shot frames-expanded
  PITWALL_TILE_ID=$D $H status waiting "Wants to run: npm test"; sleep 0.4
  $H frame collapse $F; sleep 0.8
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $PID) to true" -e 'delay 0.2' \
    -e 'tell application "System Events" to keystroke "0" using {command down, shift down}' >/dev/null
  sleep 1; shot frames-collapsed
  check "frame collapsed" '[[ $(frame_field $F collapsed) == True ]]'
  $H tile focus $D; sleep 0.8
  check "focusing a hidden tile expands its frame" '[[ $(frame_field $F collapsed) == False ]]'
  stop_app
}

scenario_bgoutput() {
  echo "bgoutput: clicking \"running …\" follows the command's output; Stop ends it"
  reset; start_app
  # A stand-in agent that leaves ping running in its own session, its output
  # going to a file (as Claude Code does with a background Bash call).
  mkdir -p $OUT/bin-ping
  cc -x c -o $OUT/bin-ping/claude - <<'C'
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
int main(int c, char **v) {
  signal(SIGCHLD, SIG_IGN);   /* reap, like the shell around a real command */
  if (fork() == 0) {
    setsid(); int fd = open(v[1], O_WRONLY | O_CREAT | O_TRUNC, 0644); dup2(fd, 1); dup2(fd, 2);
    execl("/sbin/ping", "ping", "-i", "1", "-c", "99999", "127.0.0.1", (char *)0);
  }
  for (;;) pause();
}
C
  local LOG=$PWD/$OUT/bgoutput-ping.log
  A=$($H tile new --title "Agent" -- $PWD/$OUT/bin-ping/claude $LOG); sleep 5.5   # one poll: seen as an agent
  echo '{"prompt":"Start the server"}' | PITWALL_TILE_ID=$A $H hook UserPromptSubmit
  echo '{"last_assistant_message":"Started it in the background."}' | PITWALL_TILE_ID=$A $H hook Stop; sleep 0.5
  check "background lists ping ($(tile_field $A background))" '[[ $(tile_field $A background) == ping ]]'
  local PING=$(pgrep -f "ping -i 1 -c 99999 127.0.0.1" | head -1)
  check "ping is running" '[[ -n $PING ]]'
  local W=$(tile_field $A frame | cut -d, -f3)
  $H ui click "$A $((W - 40)) -22" >/dev/null; sleep 2.5    # the green label, right end of the header
  out_tile() { $H tile list | python3 -c "import json,sys; ids=[t['id'] for t in json.load(sys.stdin) if t['name']=='ping output']; print(len(ids), ids[0] if ids else '')"; }
  local O=$(out_tile | cut -d' ' -f2)
  check "an output tile opened" '[[ -n $O ]]'
  check "it shows ping's output" '$H tile read $O --bytes 4000 | grep -q "bytes from"'
  check "it says what it follows ($(tile_field $O message))" '[[ $(tile_field $O message) == "Following bgoutput-ping.log" ]]'
  $H ui snapshot $PWD/$OUT/bgoutput.png >/dev/null
  $H tile focus $A; sleep 1
  W=$(tile_field $A frame | cut -d, -f3)
  $H ui click "$A $((W - 40)) -22" >/dev/null; sleep 1.5
  check "clicking again reuses it ($(out_tile | cut -d' ' -f1) tile)" '[[ $(out_tile | cut -d" " -f1) == 1 ]]'
  local hit=$($H ui press "$O Stop ping" 2>&1)
  check "the Stop pill was pressed ${hit:+($hit)}" '[[ -z $hit ]]'
  sleep 5.5   # the process dies, the tail ends, then a poll
  check "ping stopped" '! kill -0 $PING 2>/dev/null'
  check "output tile ended ($(tile_field $O state) · $(tile_field $O message))" '[[ $(tile_field $O state) == done ]]'
  check "it says ping exited" '$H tile read $O --bytes 4000 | grep -q "ping exited"'
  check "agent no longer lists it ($(tile_field $A background))" '[[ -z $(tile_field $A background) ]]'
  $H ui snapshot $PWD/$OUT/bgoutput-stopped.png >/dev/null
  kill $PING 2>/dev/null
  stop_app
}

# Portals: JSON helpers (python3, like the rest of this script).
board_field() { $H board list | python3 -c "import json,sys; print(next((str(b.get('$2','')) for b in json.load(sys.stdin) if b['name']=='$1'), ''))"; }
json_field() { python3 -c "import json,sys; print(json.load(sys.stdin).get('$1',''))"; }
mcp_call() {  # mcp_call <as-tile> <tool> <json-args>
  printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s}}\n' "$2" "$3" | PITWALL_TILE_ID=$1 $H mcp
}
session_field() { $H sessions | python3 -c "import json,sys; print(next((str(s.get('$2')) for s in json.load(sys.stdin) if s['id']=='$1'), ''))"; }

scenario_portal() {
  echo "portal: agents on different boards connect without moving the view"
  reset; start_app
  local RA=$PWD/$OUT/repos/api RW=$PWD/$OUT/repos/web
  rm -rf $OUT/repos; mkdir -p $RA $RW
  for r in $RA $RW; do git -C $r init -q && git -C $r -c user.email=t@t -c user.name=t commit -q --allow-empty -m init; done
  $H board new api --root $RA >/dev/null; $H board new web --root $RW >/dev/null   # plain CLI switches: ends on web
  A=$($H tile new --cwd $RW --title "Web agent"); sleep 1
  echo '{}' | PITWALL_TILE_ID=$A $H hook SessionStart
  local V0=$(board_field web viewport)

  # 1. From the board on screen: the far side is hidden, starts headless, view unchanged.
  local R=$($H portal api "echo portal-ok; sleep 300" --from $A --agent shell)
  F=$(echo $R | json_field tile_id); sleep 2.5
  check "view stayed on web, viewport unchanged" '[[ $(board_field web current) == True && $(board_field web viewport) == $V0 ]]'
  check "far tile is on api" '$H tile list --board api | grep -q $F'
  check "far session alive without a terminal" '[[ $(session_field $F alive) == True && $(session_field $F attached) == False ]]'
  check "it ran without being shown" '$H tile read $F | grep -q portal-ok'
  check "list_links shows the portal" 'mcp_call $A list_links "{}" | grep -q "relation.*portal"'
  check "open_terminal from the hidden tile stays off-board" '[[ -n $(mcp_call $F open_terminal "{\"title\":\"helper\"}" | grep -o "t-[0-9a-f]*") && $(board_field web current) == True ]]'
  sleep 1; $H ui snapshot $PWD/$OUT/portal-src.png >/dev/null

  # 2. A message, then an immediate jump: no cut-off paste, no dead terminal.
  echo '{}' | PITWALL_TILE_ID=$F $H hook Stop
  check "send_message through the portal is delivered" 'mcp_call $A send_message "{\"tile_id\":\"$F\",\"text\":\"echo via-portal\"}" | grep -q delivered'
  $H board switch api >/dev/null; sleep 3
  check "surface attached after the jump" '[[ $(session_field $F attached) == True && $(session_field $F alive) == True ]]'
  check "delivered exactly once" '[[ $($H tile read $F | grep -c "via-portal") -ge 1 && $($H tile read $F | grep -o "Pitwall message" | wc -l | tr -d " ") == 1 ]]'
  $H ui snapshot $PWD/$OUT/portal-far.png >/dev/null

  # 3. An agent on a hidden board opens a portal INTO the board on screen.
  B=$($H tile new --cwd $RA --title "Api agent"); sleep 1
  echo '{}' | PITWALL_TILE_ID=$B $H hook SessionStart
  $H board switch web >/dev/null; sleep 1
  local V1=$(board_field web viewport) FOC1=$(board_field web focused)
  local R2=$($H portal web "sleep 300" --from $B --agent shell); sleep 1.5
  check "appeared on web; view and focus unchanged" '[[ $(board_field web viewport) == $V1 && $(board_field web focused) == $FOC1 ]] && $H tile list --board web | grep -q $(echo $R2 | json_field tile_id)'
  $H ui snapshot $PWD/$OUT/portal-into-current.png >/dev/null

  # 4. A server on the hidden board restarts headlessly.
  rm -f $OUT/prun.txt
  S=$(PITWALL_TILE_ID=$F $H server -- "echo run >> $PWD/$OUT/prun.txt; sleep 1; exit 1")
  sleep 12
  check "server is on hidden api" '$H tile list --board api | grep -q $S'
  check "restarted headlessly at least twice ($(wc -l < $OUT/prun.txt 2>/dev/null | tr -d " ") runs)" '(( $(wc -l < $OUT/prun.txt) >= 2 ))'
  check "view still on web" '[[ $(board_field web current) == True ]]'

  # 5. Typing into a hidden terminal.
  $H tile send $F "echo typed-offboard" >/dev/null; sleep 1.5
  check "tile send reached the hidden tile" '$H tile read $F | grep -q typed-offboard'

  # 6. Closing prunes; portals survive a restart.
  $H tile close $F >/dev/null; sleep 0.5
  check "portal pruned with its tile" '[[ $($H portals --from $A) == "[]" ]]'
  $H portal api --to $B --from $A >/dev/null; sleep 1.2
  stop_app; start_app
  check "portals.json survives a restart" '$H portals --from $A | grep -q $B'
  stop_app
}

wait_chat() { local n=0; until $H ui chatstate 2>/dev/null | grep -q "^$1"; do (( ++n > $2 * 4 )) && return 1; sleep 0.25; done; }

scenario_workspace() {
  echo "workspace: persisted settings, dedicated chat worktrees and split review"
  reset
  local repo=$PITWALL_HOME/Project
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" -c user.name=Tester -c user.email=example@example.org commit --allow-empty -qm Base
  git -C "$repo" checkout -qb other
  git -C "$repo" -c user.name=Tester -c user.email=example@example.org commit --allow-empty -qm Other
  start_app
  local bid=$($H board new Project --root "$repo")
  $H ui mode harness >/dev/null; sleep 1
  stop_app
  local data="$PITWALL_HOME/boards/$bid.json"
  python3 - "$data" <<'SETTINGS'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
board = json.loads(p.read_text())
board["workspace"] = dict(monogram="PR", provider="codex", chatWorktree=True, prefix="team/",
                          base="main", codex=dict(permissionMode="read-only", effort="high"),
                          setup="touch should-never-run-on-open", test="git diff --check")
p.write_text(json.dumps(board))
SETTINGS
  start_app
  local chat=$($H ui newchat)
  sleep 1
  local dir=$(python3 - "$data" "$chat" <<'CHAT'
import json, pathlib, sys
h = json.loads(pathlib.Path(sys.argv[1]).read_text())["harness"]
r = next(r for r in h["sessions"] if r["id"] == sys.argv[2])
assert next(a for a in h["agents"] if a["id"] == r["agentID"])["engine"] == "codex"
assert r["managedWorktree"] == r["cwd"]
print(r["cwd"])
CHAT
)
  check "new chat uses the workspace provider and its own worktree" '[[ -n "$dir" && -d "$dir" && "$dir" != "$repo" ]]'
  if [[ -n "$dir" && -d "$dir" && "$dir" != "$repo" ]]; then
    check "worktree starts on the selected base" '[[ $(git -C "$dir" rev-parse HEAD) == $(git -C "$repo" rev-parse main) ]]'
    check "worktree honors the branch prefix" '[[ $(git -C "$dir" branch --show-current) == team/* ]]'
    check "setup never runs on open" '[[ ! -e "$repo/should-never-run-on-open" && ! -e "$dir/should-never-run-on-open" ]]'
    echo 'let count = 1' > "$dir/Change.swift"
    $H ui window 1000x690 >/dev/null
    $H ui keys "Draft" >/dev/null; sleep 1.1
    $H ui inspect >/dev/null; sleep 2; shot workspace-review
    $H ui inspect close >/dev/null; sleep 0.6
    $H ui keys "A" >/dev/null; sleep 1.1
    check "review keeps focus and the draft" '[[ $($H ui chatdraft) == DraftA ]]'
    check "review leaves the index clean" 'git -C "$dir" diff --cached --quiet'
    for page in workspace workspace-agents workspace-git workflows usage; do
      $H ui settings "$page" >/dev/null; sleep 0.7; shot "$page"
    done
    $H ui settings close >/dev/null
  fi
  stop_app
}

scenario_annotate() {
  echo "annotate: a click on a picture the agent read opens it for comments, which go back to it"
  reset
  local FAKE=$PWD/$OUT/annotate-bin SHOT=$PWD/$OUT/annotate-src/a-1440-fold.png
  rm -rf $FAKE ${SHOT:h}; mkdir -p $FAKE ${SHOT:h}; cp docs/images/inbox.png $SHOT
  cat > $FAKE/claude <<FAKECLAUDE
#!/usr/bin/python3
import json, sys
def out(d): print(json.dumps(d), flush=True)
n = 0
for line in sys.stdin:
    if json.loads(line).get("type") != "user": continue
    n += 1
    if n == 1:
        out({"type":"assistant","uuid":"r","message":{"content":[{"type":"tool_use","id":"read1","name":"Read","input":{"file_path":"$SHOT"}}]}})
        out({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"read1","content":"Read image"}]}})
    out({"type":"assistant","uuid":"a%d" % n,"message":{"content":[{"type":"text","text":"Here is the page." if n == 1 else "Moving it."}]}})
    out({"type":"result","subtype":"success","result":"ok"})
FAKECLAUDE
  chmod +x $FAKE/claude
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_CODEX_BIN=/usr/bin/false
  start_app
  $H ui mode harness >/dev/null; $H ui window 1200x800 >/dev/null
  local ID=$($H ui chat "--agent claude Show me the page" | tr -d '"'); wait_chat done 20; sleep 1.5
  $H ui snapshot $PWD/$OUT/annotate-row.png >/dev/null
  local Y=$($H ui pane "where read1" | tr -d '"')
  $H ui click window 520 $(( Y + 96 )) >/dev/null; sleep 1.5
  check "clicking the row opens the picture for comments ($Y)" '[[ $($H ui sheet) == *x* ]]'
  $H ui sheet "click 420 330" >/dev/null; sleep 1
  check "a click on it starts a comment, ready to type ($($H ui sheet))" '[[ $($H ui sheet) == *cursor=true* ]]'
  $H ui sheet "type Move this up" >/dev/null; sleep 0.3
  $H ui sheet "snapshot $PWD/$OUT/annotate-sheet.png" >/dev/null
  $H ui sheet enter >/dev/null; sleep 0.6; $H ui sheet enter >/dev/null; sleep 2
  $H ui snapshot $PWD/$OUT/annotate-box.png >/dev/null
  check "return saves the comment, and again puts it in the message box" '[[ $($H ui sheet) == *none* ]] && ls $PITWALL_HOME/attachments/$ID/*-Annotated.png >/dev/null 2>&1'
  check "with the cursor there" '[[ $($H ui pane | tr -d "\"") == *"cursor=0"* ]]'
  $H ui pane "key enter" >/dev/null; sleep 2; $H ui snapshot $PWD/$OUT/annotate-sent.png >/dev/null
  python3 - $PITWALL_HOME/chats/$ID.log $SHOT <<'SENT'; check "the agent gets the picture, the comment and which file it is" '[[ $? == 0 ]]'
import json, sys
sent = [l for l in open(sys.argv[1]) if l.startswith("i\t") and "Move this up" in l]
c = json.loads(sent[-1][2:])["message"]["content"]
text = " ".join(b.get("text", "") for b in c)
assert any(b["type"] == "image" for b in c) and "a marked copy of " + sys.argv[2] in text and "#1" in text, text
SENT
  check "the original is untouched" 'cmp -s docs/images/inbox.png $SHOT'
  unset PITWALL_CLAUDE_BIN PITWALL_CODEX_BIN
  stop_app
}

scenario_composer() {
  echo "composer: first message survives reopening and goes out once"
  reset
  local FAKE=$PWD/$OUT/first-bin
  mkdir -p "$FAKE"
  cat > "$FAKE/claude" <<'FIRST'
#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    if json.loads(line).get("type") == "user":
        print(json.dumps({"type":"assistant","uuid":"one","message":{"content":[{"type":"text","text":"Received the image."}]}}), flush=True)
        print(json.dumps({"type":"result","subtype":"success","result":"Done."}), flush=True)
FIRST
  chmod +x "$FAKE/claude"
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_CODEX_BIN=/usr/bin/false
  start_app
  local bid=$($H board new Sketch --root "$PITWALL_HOME")
  $H ui mode harness >/dev/null; sleep 1
  $H ui keys "Check this image" >/dev/null; sleep 1.2
  $H ui snapshot "$PWD/$OUT/composer.png" >/dev/null
  stop_app
  local data="$PITWALL_HOME/boards/$bid.json"
  local cid=$(python3 - "$data" "$OUT/composer.png" <<'DRAFT'
import json, pathlib, shutil, sys
p = pathlib.Path(sys.argv[1])
board = json.loads(p.read_text())
h = board["harness"]
assert not h["sessions"] and h["firstDraft"]["text"] == "Check this image"
d = h["firstDraft"]
image = p.parent.parent / "attachments" / d["id"] / "123abc-Preview.png"
image.parent.mkdir(parents=True, exist_ok=True)
shutil.copyfile(sys.argv[2], image)
d["files"] = [image.as_uri()]
p.write_text(json.dumps(board))
print(d["id"])
DRAFT
)
  check "draft persisted before allocating a chat" '[[ -n "$cid" ]]'
  if [[ -n "$cid" ]]; then
    start_app
    $H ui window 760x520 >/dev/null
    $H ui mode code >/dev/null; sleep 0.5
    $H ui mode harness >/dev/null; sleep 0.5
    $H ui keys " now" >/dev/null; sleep 0.6
    $H ui snapshot "$PWD/$OUT/composer-restored.png" >/dev/null
    $H ui keys $'\r' >/dev/null
    check "Return sends the restored draft" 'wait_chat done 8'
    sleep 1
    $H ui snapshot "$PWD/$OUT/composer-sent.png" >/dev/null
    stop_app
    python3 - "$data" "$PITWALL_HOME/chats/$cid.log" <<'CHECK' || FAILED=1
import json, pathlib, sys
h = json.loads(pathlib.Path(sys.argv[1]).read_text())["harness"]
assert not h.get("firstDraft") and len(h["sessions"]) == 1
lines = pathlib.Path(sys.argv[2]).read_text().splitlines()
user = [line for line in lines if line.startswith("i\t") and "Check this image now" in line]
assert len(user) == 1 and "Preview.png" in user[0], "Expected one message with the draft and its attachment"
assert any(block.get("type") == "image" for block in json.loads(user[0][2:])["message"]["content"])
print("  ✓ One message with the draft, appended text and attachment")
CHECK
  fi
  unset PITWALL_CLAUDE_BIN PITWALL_CODEX_BIN
}

scenario_drafts() {
  echo "drafts: returning to the composer preserves text on the next keystroke"
  reset; start_app
  $H ui mode harness >/dev/null; sleep 0.6
  local chat=$($H ui newchat)
  sleep 0.6; $H ui keys "Draft" >/dev/null
  $H ui settings appearance >/dev/null; sleep 0.5
  $H ui settings close >/dev/null; sleep 0.5
  $H ui keys "A" >/dev/null; sleep 1.1
  check "returning from Settings keeps the draft" '[[ $($H ui chatdraft) == DraftA ]]'
  $H ui settings activity >/dev/null; sleep 0.5
  $H ui settings close >/dev/null; sleep 0.5
  $H ui mode code >/dev/null; sleep 0.6
  $H ui type "Code draft" >/dev/null; sleep 1
  $H ui mode harness >/dev/null; sleep 0.6
  $H ui keys "B" >/dev/null; sleep 1.1
  check "typing after Insights and Code appends" '[[ $($H ui chatdraft) == DraftAB ]]'
  $H ui newchat >/dev/null; sleep 0.5
  $H ui chat "--open $chat" >/dev/null; sleep 0.6
  $H ui keys "C" >/dev/null; sleep 1.1
  check "a recreated composer starts at the end" '[[ $($H ui chatdraft) == DraftABC ]]'
  stop_app
}

scenario_mentions() {
  echo "mentions: @Name in the composer becomes a chip, and start_agent takes the name"
  reset
  local FAKE=$PWD/$OUT/mention-bin
  mkdir -p $FAKE
  for e in claude codex; do print -r -- $'#!/bin/zsh\ncat >/dev/null' > $FAKE/$e; chmod +x $FAKE/$e; done
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_CODEX_BIN=$FAKE/codex
  start_app
  $H ui mode harness >/dev/null; $H ui window 1100x720 >/dev/null; sleep 0.6
  local chat=$($H ui newchat | tr -d '"'); sleep 0.8
  $H ui keys "Nice, ask @lu" >/dev/null; sleep 0.8
  $H ui snapshot $PWD/$OUT/mentions-menu.png >/dev/null
  $H ui keys $'\r' >/dev/null; sleep 0.4
  $H ui keys "to review it and @ha" >/dev/null; sleep 0.5
  $H ui keys $'\r' >/dev/null; sleep 0.4
  $H ui keys "to build it" >/dev/null; sleep 1.1
  $H ui snapshot $PWD/$OUT/mentions-chips.png >/dev/null
  check "the menu completes both names" '[[ $($H ui chatdraft) == "Nice, ask @Luna to review it and @Haiku to build it" ]]'
  $H ui keys $'\r' >/dev/null; sleep 1.5
  $H ui snapshot $PWD/$OUT/mentions-sent.png >/dev/null
  check "Return sends it as plain text" 'grep -q "ask @Luna to review it and @Haiku to build it" $PITWALL_HOME/chats/$chat.log'
  # Still working: the one button stops it, or queues what you write.
  $H ui keys "Then tell me" >/dev/null; sleep 0.8
  $H ui snapshot $PWD/$OUT/mentions-queue.png >/dev/null
  $H ui keys $'\r' >/dev/null; sleep 0.5
  check "Return queues while it works" '$H ui sendnow list | grep -q "Then tell me"'
  local BID=$($H ui windows | grep -o 'b-[0-9a-f]\{8\}' | head -1)
  local kid=$(as_chat $chat start_agent '{"task":"Review it","model":"@Luna","worktree":false}' | grep -o 'h-[0-9a-f]\{8\}' | head -1)
  sleep 0.8
  check "start_agent turns Luna into Codex and its model" 'python3 - $PITWALL_HOME $kid <<PY
import glob, json, sys
for f in glob.glob(sys.argv[1] + "/boards/*.json"):
    h = json.load(open(f)).get("harness") or {}
    for s in h.get("sessions", []):
        if s["id"] == sys.argv[2]:
            a = next(a for a in h["agents"] if a["id"] == s["agentID"])
            sys.exit(0 if a["engine"] == "codex" and s["model"] == "gpt-6-luna" else 1)
sys.exit(1)
PY'
  unset PITWALL_CLAUDE_BIN PITWALL_CODEX_BIN
  stop_app
}

# as_chat <chat> <tool> <json args>: what a chat's agent gets from Pitwall's MCP server.
as_chat() { local c=$1 t=$2 a=$3; printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"$t\",\"arguments\":$a}}" \
  | (HABS="$PWD/$H"; cd /tmp && env -u PITWALL_TILE_ID -u PITWALL_SOCKET PITWALL_CHAT_ID=$c PITWALL_BOARD_ID=$BID "$HABS" mcp) | tail -1; }

scenario_subagents() {
  echo "subagents: what a chat starts can be opened, read, messaged and stopped"
  reset
  local FAKE=$PWD/$OUT/fake-bin LOG=$PWD/$OUT/headless.log ID
  mkdir -p $FAKE
  for e in claude codex; do
    print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py $FAKE/sub-$e.jsonl \"\$@\"" > $FAKE/$e
    chmod +x $FAKE/$e
  done
  print "Reading additional input from stdin..." > $LOG
  python3 - $FAKE $LOG <<'PY'
import json, sys
fake, log = sys.argv[1:]
def write(name, rows):
    open(f"{fake}/{name}", "w").write("".join(json.dumps({"dir": d, "msg": m}) + "\n" for d, m in rows))
user = ("send", {"type": "user"})
write("sub-claude.jsonl", [user,
    ("recv", {"type": "assistant", "uuid": "a", "message": {"content": [{"type": "tool_use", "id": "c1", "name": "Bash", "input": {
        "command": f"cd ~/torre && long-build --all > {log} 2>&1", "description": "Build three directions", "run_in_background": True}}]}}),
    ("recv", {"type": "system", "subtype": "task_started", "task_id": "b1", "tool_use_id": "c1", "description": "Build three directions", "task_type": "local_bash", "is_backgrounded": True}),
    ("recv", {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "c1", "content": "Command running in background with ID: b1. Output is being written to: /nonexistent/b1.output. You will be notified."}]}}),
    ("recv", {"type": "result", "subtype": "success", "result": "Started."}),
    ("send", {"type": "control_request"}),
    ("recv", {"type": "system", "subtype": "task_notification", "task_id": "b1", "tool_use_id": "c1", "status": "stopped"})])
def note(m, t, **p): return ("recv", {"method": m, "params": {"threadId": t, **p}})
kid = {"type": "subAgentActivity", "id": "call_1", "kind": "started", "model": "gpt-6.3-astra", "agentThreadId": "kid", "agentPath": "/root/crypto_economics"}
ls = {"type": "commandExecution", "id": "x1", "command": "/bin/zsh -lc 'rg -n fees docs'"}
write("sub-codex.jsonl", [
    ("send", {"method": "thread/start", "id": 1}), ("recv", {"id": 1, "result": {"thread": {"id": "main"}}}),
    ("send", {"method": "turn/start", "id": 2}), ("recv", {"id": 2, "result": {}}),
    note("turn/started", "main", turn={"id": "t1"}),
    note("item/started", "main", item=kid), note("item/completed", "main", item=kid),
    note("turn/started", "kid", turn={"id": "k1"}),
    note("item/completed", "kid", item={"type": "agentMessage", "id": "m1", "text": "I'll check the fee schedule against the docs first."}),
    note("item/started", "kid", item=ls), note("item/completed", "kid", item={**ls, "exitCode": 0, "aggregatedOutput": "docs/fees.md:12"}),
    note("item/started", "kid", item={**ls, "id": "x2", "command": "/bin/zsh -lc 'python3 replay.py --fees'"}),
    ("send", {"method": "turn/interrupt", "id": 3}), ("recv", {"id": 3, "result": {}}),
    note("turn/completed", "kid", turn={"id": "k1", "status": "interrupted"})])
write("strict-codex.jsonl", [
    ("send", {"method": "thread/start", "id": 1}), ("recv", {"id": 1, "result": {"thread": {"id": "strict"}}}),
    ("send", {"method": "turn/start", "id": 2}), ("recv", {"id": 2, "result": {}}),
    note("turn/started", "strict", turn={"id": "asking"}),
    ("recv", {"id": 19, "method": "item/commandExecution/requestApproval",
              "params": {"threadId": "strict", "itemId": "cmd", "command": "ls"}}),
    ("send", {"method": "turn/interrupt", "id": 3}), ("recv", {"id": 3, "result": {}}),
    note("turn/completed", "strict", turn={"id": "asking", "status": "interrupted"}),
    ("send", {"method": "turn/start", "id": 4}), ("recv", {"id": 4, "result": {}}),
    note("turn/started", "strict", turn={"id": "auto"}),
    note("turn/completed", "strict", turn={"id": "auto", "status": "completed"})])
PY
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_CODEX_BIN=$FAKE/codex
  start_app
  $H ui mode harness >/dev/null; $H ui window 1100x720 >/dev/null

  ID=$($H ui chat "--agent claude Build the directions"); wait_chat done 20
  touch $LOG; $H ui subagent open >/dev/null; sleep 1.5
  $H ui snapshot $PWD/$OUT/subagent-command.png >/dev/null
  $H ui subagent stop >/dev/null; sleep 1
  check "Stop reached the background command" 'grep -q "\"subtype\":\"stop_task\"" $PITWALL_HOME/chats/$ID.log'

  ID=$($H ui chat "--agent codex Research the fees")
  for i in {1..60}; do grep -q '"kid"' $PITWALL_HOME/chats/$ID.log 2>/dev/null && break; sleep 0.25; done; sleep 1.5
  $H ui subagent open >/dev/null; $H ui subagent "say Also check maker rebates" >/dev/null; sleep 1
  $H ui snapshot $PWD/$OUT/subagent-codex.png >/dev/null
  check "a message goes to the subagent through its parent" 'grep "turn.*/steer" $PITWALL_HOME/chats/$ID.log | grep -q "maker rebates"'
  # From its box: a picture and a few words, sent with return.
  $H ui subagent "attach $PWD/docs/images/inbox.png" >/dev/null; $H ui pane "draft Match this layout" >/dev/null; sleep 0.8
  $H ui snapshot $PWD/$OUT/subagent-box.png >/dev/null
  $H ui pane "key enter" >/dev/null; sleep 1; $H ui snapshot $PWD/$OUT/subagent-box-sent.png >/dev/null
  check "a picture attached in its box goes along" 'grep "turn.*/steer" $PITWALL_HOME/chats/$ID.log | grep "Match this layout" | grep "Attached:" | grep -q "localImage"'
  check "and the box is empty again" '[[ $($H ui pane | tr -d "\"") == *"draft=" ]]'
  $H ui subagent stop >/dev/null; sleep 1.5
  check "Stop interrupts the subagent's own turn" 'grep "turn.*/interrupt" $PITWALL_HOME/chats/$ID.log | grep -q "\"threadId\":\"kid\""'
  check "the chat itself is still working" '$H ui chatstate | grep -q "^working"'
  $H ui subagent close >/dev/null; sleep 0.8
  $H ui snapshot $PWD/$OUT/subagent-row.png >/dev/null

  # A Claude chat on auto starts a Codex one: that one works on auto too.
  ID=$($H ui chat "--agent claude Coordinate"); $H ui perm auto >/dev/null; wait_chat done 20
  local BID=$($H ui windows | grep -o 'b-[0-9a-f]\{8\}' | head -1)
  local CHILD=$(as_chat $ID start_agent '{"agent":"codex","task":"Review changes","worktree":false}' | grep -o 'h-[0-9a-f]\{8\}' | head -1)
  sleep 2
  check "an agent on auto starts agents on auto, across engines" 'grep "thread.*/start" $PITWALL_HOME/chats/$CHILD.log | grep "\"approvalPolicy\":\"on-request\"" | grep -q "\"approvalsReviewer\":\"auto_review\""'

  # A child already waiting for approval must pick up its parent's later change.
  $H ui perm default >/dev/null
  cp "$FAKE/strict-codex.jsonl" "$FAKE/sub-codex.jsonl"
  local STRICT=$(as_chat $ID start_agent '{"agent":"codex","task":"Check an existing approval","worktree":false}' | grep -o 'h-[0-9a-f]\{8\}' | head -1)
  $H ui chat "--open $STRICT" >/dev/null
  check "Codex starts under Ask and reaches an approval" 'wait_chat waiting 10 && [[ $($H ui perm) == untrusted ]]'
  $H ui chat "--open $ID" >/dev/null
  $H ui perm auto >/dev/null
  $H ui chat "--open $STRICT" >/dev/null
  check "switching the parent to Auto resumes a waiting child" 'wait_chat done 10 && [[ $($H ui perm) == auto_review ]]'
  python3 - "$PITWALL_HOME/chats/$STRICT.log" <<'POLICY' || FAILED=1
import json, sys
sent = [json.loads(line[2:]) for line in open(sys.argv[1]) if line.startswith("i\t")]
turns = [m["params"] for m in sent if m.get("method") == "turn/start"]
assert sum(m.get("method") == "turn/interrupt" for m in sent) == 1
assert len(turns) == 2 and turns[0]["approvalPolicy"] == "untrusted"
assert turns[1]["approvalPolicy"] == "on-request" and turns[1]["approvalsReviewer"] == "auto_review"
print("  ✓ The child restarts its turn once under Auto")
POLICY
  $H ui chat "--open $ID" >/dev/null
  $H ui perm default >/dev/null
  $H ui chat "--open $STRICT" >/dev/null
  check "switching the parent back restores Ask" '[[ $($H ui perm) == untrusted ]]'
  unset PITWALL_CLAUDE_BIN PITWALL_CODEX_BIN
  stop_app
}

scenario_split() {
  echo "split: an agent opens beside its chat, which keeps its draft, place and requests"
  reset
  local FAKE=$PWD/$OUT/fake-bin FIX=$PWD/Tests/Fixtures/harness ID LOG
  mkdir -p $FAKE
  for e in claude codex; do
    print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"\$(cat $FAKE/$e.fixture)\" \"\$@\"" > $FAKE/$e
    chmod +x $FAKE/$e
  done
  python3 - $FAKE/ask.jsonl <<'PY'
import json, sys
rows = [("send", {"method": "thread/start", "id": 1}), ("recv", {"id": 1, "result": {"thread": {"id": "kid"}}}),
    ("send", {"method": "turn/start", "id": 2}), ("recv", {"id": 2, "result": {}}),
    ("recv", {"method": "turn/started", "params": {"threadId": "kid", "turn": {"id": "t"}}}),
    ("recv", {"method": "item/completed", "params": {"threadId": "kid", "item": {"type": "agentMessage", "id": "m", "text": "I need to list the folder first."}}}),
    ("recv", {"id": 19, "method": "item/commandExecution/requestApproval", "params": {"threadId": "kid", "itemId": "cmd", "command": "ls -la"}}),
    ("send", {"id": 19, "result": {}}),
    ("recv", {"method": "turn/completed", "params": {"threadId": "kid", "turn": {"id": "t", "status": "completed"}}})]
open(sys.argv[1], "w").write("".join(json.dumps({"dir": d, "msg": m}) + "\n" for d, m in rows))
PY
  echo $FIX/claude/06_resume_after_restart.jsonl > $FAKE/claude.fixture
  echo $FAKE/ask.jsonl > $FAKE/codex.fixture
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_CODEX_BIN=$FAKE/codex
  start_app
  $H ui mode harness >/dev/null; $H ui window 1400x800 >/dev/null
  ID=$($H ui chat "--agent claude Hello" | tr -d '"'); wait_chat done 20
  stop_app
  echo '{"op":"shutdown"}' | nc -U $PITWALL_HOME/run/daemon.sock >/dev/null 2>&1; sleep 0.5
  LOG=$PITWALL_HOME/chats/$ID.log
  python3 - $LOG <<'PY'
import json,sys
with open(sys.argv[1],"w") as f:
    w=lambda tag,o: f.write(tag+"\t"+json.dumps(o,separators=(",",":"))+"\n")
    w("m",{"start":"x"})
    for n in range(1,31):
        w("i",{"type":"user","message":{"role":"user","content":f"Prompt number {n}"}})
        w("o",{"type":"assistant","uuid":f"b{n}","message":{"content":[{"type":"text","text":f"Answer number {n}. "+"It goes on for a few lines. "*(8+n%5*6)}]}})
        if n==30:
            w("o",{"type":"assistant","uuid":"s","message":{"content":[{"type":"tool_use","id":"sub1","name":"Agent","input":{"description":"Trace retry offsets","subagent_type":"Explore","prompt":"Find where retries lose the offset."}}]}})
            w("o",{"type":"system","subtype":"task_started","task_id":"k1","tool_use_id":"sub1","description":"Trace retry offsets","subagent_type":"Explore","task_type":"local_agent"})
            w("o",{"type":"assistant","uuid":"s1","parent_tool_use_id":"sub1","message":{"content":[{"type":"text","text":"The offset is reset in the consumer."}]}})
            w("o",{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"sub1","content":"Found it."}]}})
            w("o",{"type":"system","subtype":"task_notification","task_id":"k1","tool_use_id":"sub1","status":"completed"})
        w("o",{"type":"result","subtype":"success","uuid":f"r{n}","duration_ms":1000})
    w("m",{"exit":0})
PY
  start_app; $H ui mode harness >/dev/null; $H ui window 1400x800 >/dev/null
  wait_chat done 20; sleep 1
  local BID=$(cd "$PITWALL_HOME/boards" && ls -t | head -1 | sed 's/\.json$//')
  pane() { $H ui pane "$@" | tr -d '"'; }
  f() { sed -E "s/.*(^| )$1=([^ ]*).*/\2/" <<< "$P"; }
  local P S0

  # The main risk: what you wrote and what you were reading.
  pane "draft half a thought" >/dev/null; sleep 0.3
  S0=$($H ui chatscroll | tr -d '"'); $H ui chatscroll $(( ${S0#* of } / 2 )) >/dev/null; sleep 1.2
  P=$(pane); S0=$(f at); local Y0=$(pane "where $S0") Y1
  # Where the row ends up, once the chat settles (slower with other tests beside it).
  near() { local n=0; until Y1=$(pane "where $S0"); [[ $Y1 != gone ]] && (( Y1 - Y0 < 12 && Y0 - Y1 < 12 )); do (( ++n > 12 )) && return 1; sleep 0.25; done; }
  check "the cursor starts in the chat ($P)" '[[ $(f cursor) == 0 && $P == *"draft=half a thought" ]]'
  $H ui subagent open >/dev/null; sleep 1.2
  P=$(pane); $H ui snapshot $PWD/$OUT/split-subagent.png >/dev/null
  check "a subagent opens beside the chat with the cursor ($P)" '[[ $(f side) == $ID/sub1 && $(f active) == side && $(f cursor) == 1 && $(f covered) == none ]]'
  check "both halves are equal ($(f widths))" 'local a=${$(f widths)%,*} b=${$(f widths)#*,}; (( a >= 350 && b >= 350 && a - b < 3 && b - a < 3 ))'
  near; check "the chat still shows what you were reading, in the same spot ($Y0 → $Y1)" '[[ $S0 != none ]] && near'
  pane "draft ask about it" >/dev/null; sleep 0.3
  pane "key f6" >/dev/null; sleep 0.5; P=$(pane)
  check "F6 returns to the chat's own draft ($P)" '[[ $(f active) == main && $(f cursor) == 0 && $P == *"draft=half a thought" ]]'
  pane "key shift-f6" >/dev/null; sleep 0.5; pane "draft , then more" >/dev/null; sleep 0.3; P=$(pane)
  check "⇧F6 goes back, and typing adds to what was there" '[[ $(f active) == side && $P == *"draft=ask about it, then more" ]]'
  pane full >/dev/null; sleep 0.6; P=$(pane); $H ui snapshot $PWD/$OUT/split-full.png >/dev/null
  check "full width covers the chat, keeping the subagent's draft ($P)" '[[ $(f covered) == main && $(f widths) != *,* && $P == *"draft=ask about it, then more" ]]'
  pane "key esc" >/dev/null; sleep 0.6; P=$(pane)
  check "esc goes back to the split" '[[ $(f covered) == none && $(f side) == $ID/sub1 ]]'
  pane "key esc" >/dev/null; sleep 1; P=$(pane)
  check "esc again closes it, back in the chat's draft ($P)" '[[ $(f side) == none && $(f cursor) == 0 && $P == *"draft=half a thought" ]]'
  near; check "still reading the same thing ($Y0 → $Y1)" near
  # Where a row is, once it stops moving.
  settled() { local a b n=0; b=$(pane "where $1"); until [[ $b != gone && $a == $b ]] || (( ++n > 20 )); do a=$b; sleep 0.2; b=$(pane "where $1"); done; echo $b; }
  # Its row, clicked: the chat scrolls to the end, where it is.
  # The transcript starts under the 56-point header.
  $H ui chatscroll end >/dev/null; sleep 1; $H ui chatscroll end >/dev/null; sleep 0.6; $H ui snapshot $PWD/$OUT/split-row.png >/dev/null
  Y1=$(settled sub1); $H ui click window 500 $(( Y1 + 82 )) >/dev/null; sleep 1; P=$(pane)
  check "clicking its row opens it beside the chat ($P)" '[[ $(f side) == $ID/sub1 && $(f cursor) == 1 ]]'
  Y1=$(settled b30-0); local KEY=$(pane "key?"); $H ui click window 500 $(( Y1 + 65 )) >/dev/null; sleep 0.8; P=$(pane)
  # macOS only selects text in the active window, which another test app may be.
  if [[ $KEY == no && $(f cursor) == 0 ]]; then echo "  – not checked: clicking text to select it (this window isn't the active one)"
  else check "clicking text in the chat makes it the active side, ready to select (row at $Y1; $P)" '[[ $(f active) == main && $(f cursor) == none ]]'; fi
  $H ui click window 1100 400 >/dev/null; sleep 0.6; $H ui click window 520 28 >/dev/null; sleep 0.8; P=$(pane)
  check "clicking anywhere else in it moves the cursor there too ($P)" '[[ $(f active) == main && $(f cursor) == 0 ]]'
  $H ui click window 1100 400 >/dev/null; sleep 0.8; P=$(pane)
  check "and clicking in the agent's pane goes back ($P)" '[[ $(f active) == side && $(f cursor) == 1 ]]'
  pane "key f6" >/dev/null; sleep 0.4; pane "key esc" >/dev/null; sleep 0.6; P=$(pane)
  check "esc in the chat's box closes the pane too ($P)" '[[ $(f side) == none && $P == *"draft=half a thought" ]]'
  $H ui subagent open >/dev/null; sleep 0.8; P=$(pane)
  check "the subagent's draft was kept ($P)" '[[ $P == *"draft=ask about it, then more" ]]'

  # A chat it started, asking for approval, is answered on the right only.
  local KID=$(as_chat $ID start_agent '{"agent":"codex","task":"List the folder","worktree":false}' | grep -o 'h-[0-9a-f]\{8\}' | head -1)
  asked() { local n=0; until grep -q requestApproval $PITWALL_HOME/chats/$1.log 2>/dev/null; do (( ++n > 60 )) && return 1; sleep 0.25; done; sleep 0.8; }
  asked $KID; P=$(pane)
  check "a new request doesn't take the pane or the cursor" '[[ $(f side) == $ID/sub1 && $(f cursor) == 1 ]]'
  $H ui snapshot $PWD/$OUT/split-elsewhere.png >/dev/null
  pane "open $KID" >/dev/null; sleep 1.2; P=$(pane); $H ui snapshot $PWD/$OUT/split-child.png >/dev/null
  check "the chat it started opens beside it too ($P)" '[[ $(f main) == $ID && $(f side) == $KID && $(f cursor) == 1 && $(f keys) == side ]]'
  pane other >/dev/null; sleep 0.4; P=$(pane)
  check "one request: ⌘⇧⏎ answers it from either side ($(f keys))" '[[ $(f active) == main && $(f keys) == mainside ]]'

  # Another chat and back: the pair is remembered.
  local OTHER=$($H ui newchat | tr -d '"'); sleep 0.8; P=$(pane)
  check "another chat opens alone" '[[ $(f main) == $OTHER && $(f side) == none ]]'
  $H ui chat "--open $ID" >/dev/null; sleep 1; P=$(pane)
  check "coming back brings the agent back, with the cursor in the chat ($P)" '[[ $(f side) == $KID && $(f active) == main && $(f cursor) == 0 ]]'

  # Review borrows the right side.
  $H ui inspect >/dev/null; sleep 1; P=$(pane)
  check "Review takes the agent's place" '[[ $(f active) == main && $(f covered) == side ]]'
  $H ui inspect close >/dev/null; sleep 0.6; P=$(pane)
  check "and gives it back" '[[ $(f covered) == none && $(f side) == $KID ]]'

  # No room for two: tabs.
  $H ui window 760x620 >/dev/null; sleep 1; P=$(pane)
  check "a narrow window shows the active side only ($P)" '[[ $(f covered) == side && $(f widths) != *,* ]]'
  $H ui snapshot $PWD/$OUT/split-narrow-main.png >/dev/null
  pane other >/dev/null; sleep 0.6; P=$(pane); $H ui snapshot $PWD/$OUT/split-narrow-agent.png >/dev/null
  check "F6 switches tabs ($P)" '[[ $(f covered) == main && $(f cursor) == 0 ]]'
  $H ui window 1400x800 >/dev/null; sleep 1; P=$(pane)
  check "a wide one shows both again ($(f widths))" '[[ $(f covered) == none && $(f widths) == *,* ]]'

  # Both sides ask: only the active side's keys work.
  echo $FIX/claude/04_permissions_allow_deny_always.jsonl > $FAKE/claude.fixture
  ID=$($H ui chat "--agent claude Use the Bash tool to run exactly: touch p_allow.txt" | tr -d '"'); wait_chat waiting 20
  KID=$(as_chat $ID start_agent '{"agent":"codex","task":"List it","worktree":false}' | grep -o 'h-[0-9a-f]\{8\}' | head -1); asked $KID
  pane "open $KID" >/dev/null; sleep 1; P=$(pane); $H ui snapshot $PWD/$OUT/split-both-ask.png >/dev/null
  check "with a request on both sides, the agent's keys answer the agent's ($(f keys))" '[[ $(f active) == side && $(f keys) == side ]]'
  pane other >/dev/null; sleep 0.4; P=$(pane)
  check "and the chat's answer the chat's ($(f keys))" '[[ $(f active) == main && $(f keys) == main ]]'
  answered() { grep -a "^i" $PITWALL_HOME/chats/$KID.log | grep -c "\"decision\"" ; }
  allowed() { grep -c "\"behavior\":\"allow\"" $PITWALL_HOME/chats/$ID.log; }
  pane "key allow" >/dev/null; sleep 1
  check "⌘⇧⏎ in the chat answers only the chat's ($(allowed) $(answered))" '[[ $(allowed) == 1 && $(answered) == 0 ]]'
  pane other >/dev/null; sleep 0.4; pane "key allow" >/dev/null; sleep 1
  check "and in the agent's pane the agent's ($(answered))" '[[ $(answered) == 1 ]]'
  $H ui archivestop $KID >/dev/null; sleep 1; P=$(pane)
  check "archiving the agent leaves the chat, with the cursor ($P)" '[[ $(f side) == none && $(f cursor) == 0 ]]'
  unset PITWALL_CLAUDE_BIN PITWALL_CODEX_BIN
  stop_app
}

scenario_harness() {
  echo "harness: chats replay recorded engines (no network, no cost): approvals, questions, Codex"
  reset
  # Fake claude/codex commands that play back Tests/Fixtures/harness recordings.
  local FAKE=$PWD/$OUT/fake-bin FIX=$PWD/Tests/Fixtures/harness ID
  mkdir -p $FAKE
  for e in claude codex; do
    print -r -- "#!/bin/zsh
PITWALL_FAKE_ARGV_LOG=$PWD/$OUT/argv.log exec python3 $PWD/scripts/fake-engine.py \"\$(cat $FAKE/$e.fixture)\" \"\$@\"" > $FAKE/$e
    chmod +x $FAKE/$e
  done
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_CODEX_BIN=$FAKE/codex
  rm -f $OUT/argv.log
  start_app
  $H ui mode harness >/dev/null

  # 0. A chat error (here: the old background service) never makes the window grow.
  $H ui window 1100x700 >/dev/null; $H ui newchat >/dev/null; sleep 1; $H ui chaterror >/dev/null; sleep 1.5
  local WSIZE=$($H ui window)
  check "chat error keeps the window size ($WSIZE)" '[[ ${WSIZE#*x} -lt 900 ]]'

  # 1. Claude asks before running a command; Allow lets it finish.
  echo $FIX/claude/04_permissions_allow_deny_always.jsonl > $FAKE/claude.fixture
  ID=$($H ui chat "--agent claude Use the Bash tool to run exactly: touch p_allow.txt")
  wait_chat waiting 20
  check "Claude approval waits for you" '$H ui chatstate | grep -q "^waiting"'
  $H ui snapshot $PWD/$OUT/harness-approval.png >/dev/null
  $H ui answer allow >/dev/null
  wait_chat done 20
  check "Allow went to Claude and the turn finished" 'grep -q "\"behavior\":\"allow\"" $PITWALL_HOME/chats/$ID.log && $H ui chatstate | grep -q "^done"'

  # 1b. Fork the finished chat: a new chat resumes a copy of the conversation.
  local FORK=$($H ui fork)
  $H ui chat "--same Go on" >/dev/null 2>&1
  sleep 3
  check "fork made a new chat ($FORK)" '[[ $FORK == h-* && $FORK != $ID ]]'
  check "fork launched Claude with --fork-session" 'grep -q -- "--fork-session" $OUT/argv.log'

  # 1c. A schedule into this chat runs now and shows up in its history.
  local SCH=$($H ui schedule "0 9 * * 1-5 | Say hi")
  sleep 3
  check "scheduled run recorded ($($H ui schedule list | head -1))" '$H ui schedule list | grep -q "$SCH 0 9 \* \* 1-5 runs=\(running\|ran\)"'
  check "schedules saved to disk" 'grep -q "$SCH" $PITWALL_HOME/harness/schedules.json'

  # 2. A question card: the pick goes back as the tool's answer.
  echo $FIX/claude/12_ask_user_question.jsonl > $FAKE/claude.fixture
  ID=$($H ui chat "--agent claude Ask me which colour I prefer")
  wait_chat waiting 20
  $H ui snapshot $PWD/$OUT/harness-question.png >/dev/null
  $H ui pick Blue >/dev/null
  wait_chat done 20
  check "question answered with Blue" 'grep -q "Which colour do you prefer?\":\"Blue" $PITWALL_HOME/chats/$ID.log && $H ui chatstate | grep -q "^done"'

  # 2b. Delegation: the chat's Pitwall MCP server starts a wall agent (a shell
  # command here, so nothing costs anything), and its Stop comes back to the chat.
  local BID=$(cd "$PITWALL_HOME/boards" && ls -t | head -1 | sed 's/\.json$//')
  local START='{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"start_agent","arguments":{"task":"echo wall-done","agent":"shell","worktree":false}}}'
  local TILE=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' "$START" \
    | (HABS="$PWD/$H"; cd /tmp && env -u PITWALL_TILE_ID -u PITWALL_SOCKET PITWALL_CHAT_ID=$ID PITWALL_BOARD_ID=$BID "$HABS" mcp) | grep -o 't-[0-9a-f]\{8\}' | head -1)
  echo '{"last_assistant_message":"Printed wall-done."}' | env -u PITWALL_SOCKET PITWALL_TILE_ID=$TILE PITWALL_BOARD_ID=$BID $H hook Stop
  sleep 2
  check "chat started a wall agent" '[[ -n "$TILE" ]] && grep -q "\"delegatedBy\" *: *\"$ID\"" $PITWALL_HOME/boards/$BID.json'
  check "wall agent's result came back to the chat" 'grep -q "Pitwall message from .*Printed wall-done" $PITWALL_HOME/chats/$ID.log'
  $H ui snapshot $PWD/$OUT/harness-delegation.png >/dev/null

  # 2b'. Chats of a workspace see each other in list_links and message both ways;
  # pairing marks two as working together; a chat can't pair with a tile.
  local CA CB CC
  CA=$($H ui newchat | tr -d '"'); sleep 1; CB=$($H ui newchat | tr -d '"'); sleep 1; CC=$($H ui newchat | tr -d '"'); sleep 1
  check "three chats to link ($CA $CB $CC)" '[[ $CA == h-* && $CB == h-* && $CC == h-* && $CA != $CB ]]'
  # relation <chat> <peer>: what <chat>'s list_links says <peer> is (paired | workspace | absent).
  relation() { as_chat $1 list_links "{}" | python3 -c "import json,sys; r=json.loads(json.loads(sys.stdin.read())['result']['content'][0]['text']); print(next((x['relation'] for x in r if x['id']=='$2'), 'absent'))"; }
  check "chats in a workspace see each other before pairing ($(relation $CA $CB) $(relation $CB $CC))" '[[ $(relation $CA $CB) == workspace && $(relation $CC $CA) == workspace ]]'
  check "a chat doesn't link to a tile" '! $H link $CA $TILE 2>/dev/null'
  $H link $CA $CB >/dev/null; sleep 1
  check "chat link saved" 'grep -q "\"chatLinks\"" $PITWALL_HOME/boards/$BID.json'
  check "A and B show each other as paired" '[[ $(relation $CA $CB) == paired && $(relation $CB $CA) == paired ]]'
  check "C still sees both, unpaired" '[[ $(relation $CC $CA) == workspace && $(relation $CA $CC) == workspace ]]'
  $H ui chat "--open $CA" >/dev/null; sleep 1; $H ui snapshot $PWD/$OUT/harness-paired.png >/dev/null
  check "A → B delivered" 'as_chat $CA send_message "{\"tile_id\":\"$CB\",\"text\":\"ping-from-a\"}" | grep -q delivered'
  check "B → A delivered" 'as_chat $CB send_message "{\"tile_id\":\"$CA\",\"text\":\"pong-from-b\"}" | grep -q delivered'
  sleep 2
  check "B got A's message" 'grep -q "Pitwall message from .*$CA.*ping-from-a" $PITWALL_HOME/chats/$CB.log'
  check "A got B's message" 'grep -q "Pitwall message from .*$CB.*pong-from-b" $PITWALL_HOME/chats/$CA.log'
  check "unpaired C can message A too" 'as_chat $CC send_message "{\"tile_id\":\"$CA\",\"text\":\"hello-from-c\"}" | grep -q delivered'
  check "wall agent can't message another chat" 'mcp_call $TILE send_message "{\"tile_id\":\"$CB\",\"text\":\"hi\"}" | grep -q "Only tiles"'
  $H link $CA $CB --remove >/dev/null; sleep 0.5
  check "unpaired again" '[[ $(relation $CA $CB) == workspace ]]'
  check "an unknown chat is refused" 'as_chat $CA send_message "{\"tile_id\":\"h-nope0000\",\"text\":\"hi\"}" | grep -q "isError\":true"'

  # 2c. Starring a chat lists it under Favorites; its wall agent nests under it.
  local STAR=$($H ui favorite $ID); sleep 2
  check "starring a chat saves it ($STAR)" '[[ $STAR == true ]] && grep -q "\"favorite\" *: *true" $PITWALL_HOME/boards/$BID.json'
  sleep 1
  $H ui snapshot $PWD/$OUT/harness-sidebar.png >/dev/null

  # 2d. "!" in the composer runs a shell command in the chat's folder; its output
  # waits for the next message (or Send now) in Claude Code's bash-mode tags.
  local SHC=$($H ui newchat | tr -d '"'); sleep 0.5
  $H ui chat "--open $FORK" >/dev/null; sleep 0.5
  $H ui setdraft "$SHC ! aws sso login --sso-session coup" >/dev/null
  $H ui chat "--open $SHC" >/dev/null; sleep 0.5
  $H ui shell 'echo pw-shell-out; echo pw-err >&2; exit 3' >/dev/null
  sleep 2
  check "shell command ran ($($H ui shell state | tr -d '\n'))" '$H ui shell state | grep -q "exit=3 echo pw-shell-out.*| pw-shell-out"'
  $H ui snapshot $PWD/$OUT/harness-shell.png >/dev/null
  $H ui shell send >/dev/null; sleep 3
  check "shell output went to the agent" 'grep -q "bash-input>echo pw-shell-out" $PITWALL_HOME/chats/$SHC.log && grep -q "pw-err.*exit code 3" $PITWALL_HOME/chats/$SHC.log'
  $H ui snapshot $PWD/$OUT/harness-shell-sent.png >/dev/null

  # 3. Codex asks before a command; Allow sends "accept".
  echo $FIX/codex/05_approvals_command_filechange.jsonl > $FAKE/codex.fixture
  ID=$($H ui chat "--agent codex Run touch cx_accept.txt")
  wait_chat waiting 30
  check "Codex approval waits for you" '$H ui chatstate | grep -q "^waiting"'
  $H ui answer allow >/dev/null
  wait_chat done 20
  check "accept went to Codex and the turn finished" 'grep -q "\"decision\":\"accept\"" $PITWALL_HOME/chats/$ID.log && $H ui chatstate | grep -q "^done"'
  $H ui snapshot $PWD/$OUT/harness-codex.png >/dev/null

  # 4. Real start_agent requests through MCP, with both engines replaying fixtures.
  # A new child stays in Harness, keeps the caller selected and can report back.
  local BEFORE=$($H tile list | python3 -c 'import json,sys; print([t["id"] for t in json.load(sys.stdin)])')
  local DELEGATOR=$($H ui chat "--agent claude Coordinate a review")
  wait_chat waiting 10; $H ui pick Blue >/dev/null; wait_chat done 10
  local CHILD=$(as_chat $DELEGATOR start_agent '{"agent":"codex","model":"gpt-6-luna","effort":"high","task":"Review changes","worktree":false}' | grep -o 'h-[0-9a-f]\{8\}' | head -1)
  sleep 2
  check "Claude delegated to a Codex chat without changing selection" '[[ $CHILD == h-* && $($H ui chat "--same " | tr -d "\"") == $DELEGATOR ]]'
  check "parent and child can find one another" '[[ $(relation $DELEGATOR $CHILD) == started && $(relation $CHILD $DELEGATOR) == "started you" ]]'
  $H ui snapshot $PWD/$OUT/harness-child-waiting.png >/dev/null
  $H ui chat "--open $CHILD" >/dev/null
  wait_chat waiting 10
  check "child approval waits in Harness" '$H ui chatstate | grep -q "^waiting"'
  check "child uses the requested model and effort" 'grep "turn.*start" $PITWALL_HOME/chats/$CHILD.log | grep gpt-6-luna | grep -q high'
  $H ui answer allow >/dev/null
  wait_chat done 10; sleep 1
  $H ui snapshot $PWD/$OUT/harness-child.png >/dev/null
  check "Codex result delivered to Claude once" '[[ $(grep -c "chat $CHILD.*Ran .*cx_accept.txt" $PITWALL_HOME/chats/$DELEGATOR.log) == 1 ]]'
  $H ui chat "--open $DELEGATOR" >/dev/null; sleep 0.6
  $H ui snapshot $PWD/$OUT/harness-report.png >/dev/null
  local REVERSE=$(as_chat $ID start_agent '{"agent":"claude","task":"Choose a colour","worktree":false}' | grep -o 'h-[0-9a-f]\{8\}' | head -1)
  $H ui chat "--open $REVERSE" >/dev/null
  wait_chat waiting 10; $H ui pick Blue >/dev/null; wait_chat done 10; sleep 1
  check "Claude result delivered to Codex" '[[ $REVERSE == h-* ]] && grep -q "chat $REVERSE.*Blue" $PITWALL_HOME/chats/$ID.log'
  local AFTER=$($H tile list | python3 -c 'import json,sys; print([t["id"] for t in json.load(sys.stdin)])')
  check "neither provider creates a tile or switches to Code" '[[ $BEFORE == $AFTER ]] && $H ui windows | grep -q "\"mode\":\"harness\""'
  stop_app; start_app
  $H ui chat "--open $CHILD" >/dev/null; sleep 1
  check "opening a child after restart does not resend its answer" '[[ $(grep -c "chat $CHILD.*Ran .*cx_accept.txt" $PITWALL_HOME/chats/$DELEGATOR.log) == 1 ]]'

  unset PITWALL_CLAUDE_BIN PITWALL_CODEX_BIN
  stop_app
}

scenario_longchat() {
  echo "longchat: a long chat opens at its latest turns; earlier ones load as you scroll up"
  reset
  local FAKE=$PWD/$OUT/fake-bin FIX=$PWD/Tests/Fixtures/harness ID LOG
  mkdir -p $FAKE
  print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"\$(cat $FAKE/claude.fixture)\" \"\$@\"" > $FAKE/claude
  chmod +x $FAKE/claude
  echo $FIX/claude/06_resume_after_restart.jsonl > $FAKE/claude.fixture
  export PITWALL_CLAUDE_BIN=$FAKE/claude
  start_app
  $H ui mode harness >/dev/null; $H ui window 1100x720 >/dev/null
  ID=$($H ui chat "--agent claude Hello" | tr -d '"'); wait_chat done 20
  stop_app
  echo '{"op":"shutdown"}' | nc -U $PITWALL_HOME/run/daemon.sock >/dev/null 2>&1; sleep 0.5
  LOG=$PITWALL_HOME/chats/$ID.log
  python3 - $LOG <<'PY'
import json,sys
with open(sys.argv[1],"w") as f:
    w=lambda tag,o: f.write(tag+"\t"+json.dumps(o,separators=(",",":"))+"\n")
    w("m",{"start":"x"})
    for n in range(1,61):
        w("i",{"type":"user","message":{"role":"user","content":f"Prompt number {n}"}})
        w("o",{"type":"assistant","uuid":f"a{n}","message":{"content":[{"type":"tool_use","id":f"t{n}","name":"Bash","input":{"command":f"step {n}"}}]}})
        w("o",{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":f"t{n}","content":"x"*30000}]}})
        w("o",{"type":"assistant","uuid":f"b{n}","message":{"content":[{"type":"text","text":f"Answer number {n}. "+"It goes on for a few lines. "*(8+n%5*6)}]}})
        w("o",{"type":"result","subtype":"success","uuid":f"r{n}","duration_ms":1000})
    w("m",{"exit":0})
PY
  start_app; $H ui mode harness >/dev/null; $H ui window 1100x720 >/dev/null
  wait_chat done 20; sleep 1
  items() { $H ui chatstate | sed -E 's/.*items=([0-9]+).*/\1/'; }
  local n0=$(items)
  check "it opens with its last turns only ($n0 items)" '(( n0 > 0 && n0 < 60 )) && $H ui chatstate | grep -q older=true'
  local at=$($H ui chatscroll | tr -d '"')
  check "and at the latest message ($at)" '(( ${at#* of } - ${at% of *} < 60 ))'
  check "which it follows" '$H ui chatstate | grep -q pinned=true'
  $H ui snapshot $PWD/$OUT/longchat-open.png >/dev/null
  $H ui chatscroll 300 >/dev/null; sleep 0.3; $H ui chatscroll 0 >/dev/null; sleep 1.2
  local n1=$(items); at=$($H ui chatscroll | tr -d '"')
  check "scrolling up loads the ones before ($n1 items)" '(( n1 > n0 && n1 < 240 ))'
  check "without moving away from what was on screen ($at)" '(( ${at% of *} > 500 )) && $H ui chatstate | grep -q pinned=false'
  $H ui snapshot $PWD/$OUT/longchat-earlier.png >/dev/null
  local k; for k in 1 2 3 4 5 6 7 8 9 10; do $H ui chatscroll 300 >/dev/null; sleep 0.2; $H ui chatscroll 0 >/dev/null; sleep 0.7; done
  check "up to the first one ($(items) items)" '(( $(items) == 240 )) && $H ui chatstate | grep -q older=false'
  $H ui chatscroll 0 >/dev/null; sleep 0.5
  $H ui snapshot $PWD/$OUT/longchat-first.png >/dev/null
  stop_app
  unset PITWALL_CLAUDE_BIN
}

scenario_archive() {
  echo "archive: archived chats leave the lists and keep everything; finished ones are suggested; rows slide"
  reset
  local FAKE=$PWD/$OUT/fake-bin FIX=$PWD/Tests/Fixtures/harness A B C D
  mkdir -p $FAKE
  print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"\$(cat $FAKE/claude.fixture)\" \"\$@\"" > $FAKE/claude
  chmod +x $FAKE/claude
  echo $FIX/claude/06_resume_after_restart.jsonl > $FAKE/claude.fixture
  export PITWALL_CLAUDE_BIN=$FAKE/claude
  start_app
  $H ui mode harness >/dev/null; $H ui window 1100x720 >/dev/null
  A=$($H ui chat "--agent claude Fix the flaky login test" | tr -d '"'); wait_chat done 20
  B=$($H ui chat "--agent claude Bump Sparkle" | tr -d '"'); wait_chat done 20
  C=$($H ui chat "--agent claude Review the zoom change" | tr -d '"'); wait_chat done 20
  D=$($H ui chat "--agent claude License review" | tr -d '"'); wait_chat done 20
  $H ui chatage $A 80 >/dev/null; $H ui chatage $B 100 >/dev/null; $H ui chatage $C 30 >/dev/null
  local HINTS=$($H ui archivehints)
  check "quiet for days: suggested ($HINTS)" '[[ $HINTS == *"$A Nothing happened for 3 days"* && $HINTS == *"$B Nothing happened for 4 days"* ]]'
  check "a day quiet, or just finished: not suggested" '[[ $HINTS != *$C* && $HINTS != *$D* ]]'
  $H ui keepchat $A >/dev/null
  check "Not Finished stops suggesting it" '! $H ui archivehints | grep -q $A'
  $H ui snapshot $PWD/$OUT/archive-hints.png >/dev/null
  local SEL=$($H ui archive $D | tr -d '"')
  check "archive: out of the list, the open chat moves on, transcript kept" '$H ui archived | grep -q $D && [[ $SEL != $D && -e $PITWALL_HOME/chats/$D.log ]]'
  $H ui archived open >/dev/null
  $H ui swipe $C -110 >/dev/null; sleep 0.8
  $H ui snapshot $PWD/$OUT/archive-slide.png >/dev/null
  check "a short slide only shows the actions" '! $H ui archived | grep -q $C'
  $H ui swipe $C 200 >/dev/null; sleep 0.5
  $H ui swipe $B -240 >/dev/null; sleep 0.8
  check "a long slide archives" '$H ui archived | grep -q $B'
  $H ui chat "--open $D" >/dev/null; sleep 1
  $H ui snapshot $PWD/$OUT/archive-open.png >/dev/null
  check "opening an archived chat keeps it archived" '$H ui archived | grep -q $D'
  $H ui chat "--open $D Pick it back up" >/dev/null; sleep 2
  check "a message brings it back" '! $H ui archived | grep -q $D && grep -q "Pick it back up" $PITWALL_HOME/chats/$D.log'
  $H ui unarchive $B >/dev/null
  check "unarchive" '! $H ui archived | grep -q $B'
  $H ui deletechat $C >/dev/null; sleep 0.5
  check "delete is still delete" '[[ ! -e $PITWALL_HOME/chats/$C.log ]]'
  unset PITWALL_CLAUDE_BIN
  stop_app
}

scenario_away() {
  echo "away: approvals go to a (fake) Telegram bot and are answered from the phone"
  reset
  local FAKE=$PWD/$OUT/fake-bin FIX=$PWD/Tests/Fixtures/harness ID TG=18765
  mkdir -p $FAKE $PITWALL_HOME
  print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"\$(cat $FAKE/claude.fixture)\" \"\$@\"" > $FAKE/claude
  chmod +x $FAKE/claude
  python3 scripts/fake-telegram.py $TG >/dev/null 2>&1 & local TGPID=$!
  # A paired bot: owner 777. The token only reaches the fake server.
  print -r -- '{"telegram-bot":"123:test"}' > $PITWALL_HOME/secrets.json; chmod 600 $PITWALL_HOME/secrets.json
  print -r -- '{"telegram":{"ownerID":"777","chatID":"777","botName":"fake_bot"},"slack":{}}' > $PITWALL_HOME/channels.json
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_TELEGRAM_API=http://127.0.0.1:$TG
  start_app
  $H ui mode harness >/dev/null
  $H ui away on >/dev/null
  echo $FIX/claude/04_permissions_allow_deny_always.jsonl > $FAKE/claude.fixture
  ID=$($H ui chat "--agent claude Use the Bash tool to run exactly: touch p_allow.txt")
  wait_chat waiting 20
  sleep 4
  local TOKEN=$(curl -s http://127.0.0.1:$TG/_log | python3 -c "
import json,sys
for c in json.load(sys.stdin):
    if c['method']=='sendMessage' and 'reply_markup' in c['params']:
        print(c['params']['reply_markup']['inline_keyboard'][0][0]['callback_data'].split(':')[0])")
  check "approval sent to the phone with buttons" '[[ -n "$TOKEN" ]]'
  # A stranger's tap does nothing; the owner's tap allows.
  curl -s -X POST http://127.0.0.1:$TG/_push -d "{\"callback_query\":{\"id\":\"cq1\",\"from\":{\"id\":999},\"data\":\"${TOKEN}:a\",\"message\":{\"message_id\":100,\"chat\":{\"id\":999}}}}" >/dev/null
  sleep 3
  check "stranger can't answer" '$H ui chatstate | grep -q "^waiting"'
  curl -s -X POST http://127.0.0.1:$TG/_push -d "{\"callback_query\":{\"id\":\"cq2\",\"from\":{\"id\":777},\"data\":\"${TOKEN}:a\",\"message\":{\"message_id\":100,\"chat\":{\"id\":777}}}}" >/dev/null
  wait_chat done 20
  check "owner's Allow reached Claude" 'grep -q "\"behavior\":\"allow\"" $PITWALL_HOME/chats/$ID.log && $H ui chatstate | grep -q "^done"'
  sleep 2
  check "phone message edited after the answer" 'curl -s http://127.0.0.1:$TG/_log | grep -q editMessageText'
  check "done notice sent" 'curl -s http://127.0.0.1:$TG/_log | grep -q "finished"'
  check "messages are formatted (HTML)" 'curl -s http://127.0.0.1:$TG/_log | grep -q "\"parse_mode\": \"HTML\""'
  check "Always allow offered" 'curl -s http://127.0.0.1:$TG/_log | grep -q "Always allow"'
  # /chats lists the chat; its card changes the model; a reply to the card goes to the chat.
  curl -s -X POST http://127.0.0.1:$TG/_push -d "{\"message\":{\"message_id\":200,\"from\":{\"id\":777},\"chat\":{\"id\":777},\"text\":\"/chats\"}}" >/dev/null
  sleep 2
  check "/chats lists the chat" 'curl -s http://127.0.0.1:$TG/_log | grep -q "c|$ID|card"'
  curl -s -X POST http://127.0.0.1:$TG/_push -d "{\"callback_query\":{\"id\":\"cq3\",\"from\":{\"id\":777},\"data\":\"c|$ID|model|haiku\",\"message\":{\"message_id\":300,\"chat\":{\"id\":777}}}}" >/dev/null
  sleep 2
  check "model changed from the phone" 'curl -s http://127.0.0.1:$TG/_log | grep -q "Model: Haiku"'
  curl -s -X POST http://127.0.0.1:$TG/_push -d "{\"message\":{\"message_id\":301,\"from\":{\"id\":777},\"chat\":{\"id\":777},\"text\":\"hello from the phone\",\"reply_to_message\":{\"message_id\":300}}}" >/dev/null
  sleep 3
  check "reply went to the chat" 'grep -q "hello from the phone" $PITWALL_HOME/chats/$ID.log'
  curl -s http://127.0.0.1:$TG/_log > $OUT/away-telegram.json   # what the phone got, to read
  [[ -n ${AWAY_DEBUG:-} ]] && { curl -s http://127.0.0.1:$TG/_log | python3 -m json.tool | cut -c1-160 | tail -40; $H ui chatstate; tail -c 1500 $PITWALL_HOME/chats/$ID.log; }
  $H ui away off >/dev/null
  unset PITWALL_CLAUDE_BIN PITWALL_TELEGRAM_API
  stop_app
  kill $TGPID 2>/dev/null
}

win_field() { $H ui windows | python3 -c "import json,sys; print(next((str(w.get('$2')) for w in json.load(sys.stdin) if w['board']=='$1'), ''))"; }
win_count() { $H ui windows | python3 -c "import json,sys; print(len(json.load(sys.stdin)))"; }

scenario_tabs() {
  echo "tabs: workspaces open in their own tabs and windows, and come back after a restart"
  reset; start_app
  $H board new Alpha >/dev/null; $H board new Beta >/dev/null; $H board new Gamma >/dev/null
  $H board switch Alpha >/dev/null
  A=$($H tile new --cwd $PWD --title "Alpha term"); sleep 1
  $H ui opentab Beta >/dev/null; sleep 1.5
  check "Beta opened in a second tab" '[[ $(win_count) == 2 && $(win_field Beta tabs) == 2 ]]'
  check "tab bar shows and chrome moves below it" '[[ $(win_field Beta tab_bar) == True && $(win_field Beta tab_inset) != 0 ]]'
  B=$($H tile new --cwd $PWD --title "Beta term"); sleep 1
  check "new tile lands in the front tab" '$H tile list --board Beta | grep -q "$B"'
  $H ui opentab Beta >/dev/null; sleep 0.5
  check "a workspace opens only once" '[[ $(win_count) == 2 ]]'
  $H ui selecttab Alpha; sleep 0.5
  $H board switch Beta >/dev/null; sleep 0.5
  check "switching to an open workspace brings its tab forward" '[[ $(win_field Beta on_screen) == True && $(win_field Alpha board_id) != "" ]]'
  $H ui selecttab Alpha; sleep 0.5
  PITWALL_TILE_ID=$B $H tile new --cwd $PWD --title "From Beta agent" >/dev/null; sleep 1.5
  check "an agent's tile appears in its own (background) tab" '[[ $(win_field Beta tiles_on_screen) == 2 ]]'
  echo '{"prompt":"go"}' | PITWALL_TILE_ID=$B $H hook UserPromptSubmit
  echo '{"message":"Claude needs your permission to use Bash","notification_type":"permission_prompt"}' | PITWALL_TILE_ID=$B $H hook Notification; sleep 1.2
  check "hook reaches a background tab's agent" '[[ $($H tile list --board Beta | python3 -c "import json,sys; print(next(t[\"state\"] for t in json.load(sys.stdin) if t[\"id\"]==\"$B\"))") == waiting ]]'
  check "the hidden tab gets a needs-you dot" '[[ $(win_field Beta tab_dot) == True ]]'
  check "its toast shows in the tab you can see" '$H ui windows | python3 -c "import json,sys; w={x[\"board\"]:x for x in json.load(sys.stdin)}; sys.exit(0 if w[\"Alpha\"][\"toasts\"] and not w[\"Beta\"][\"toasts\"] else 1)"'
  echo '{}' | PITWALL_TILE_ID=$B $H hook Stop; sleep 0.8
  check "dot clears once it's answered" '[[ $(win_field Beta tab_dot) == False ]]'
  $H ui opentab Gamma >/dev/null; sleep 1; $H ui mode harness; sleep 1
  check "each tab keeps its own mode" '[[ $(win_field Gamma mode) == harness && $(win_field Alpha mode) == code ]]'
  $H ui detachtab; sleep 1.2
  check "a tab moves to a window of its own" '[[ $(win_field Gamma tabs) == 1 && $(win_field Alpha tabs) == 2 ]]'
  stop_app; start_app; sleep 1
  check "windows and tabs come back after a restart" '[[ $(win_count) == 3 && $(win_field Gamma tabs) == 1 && $(win_field Beta tabs) == 2 && $(win_field Gamma mode) == harness ]]'
  $H ui selecttab Beta; sleep 0.3; $H ui closetab >/dev/null; sleep 1
  check "closing a tab closes it (agents keep running)" '[[ $(win_count) == 2 ]] && $H tile list --board Beta | grep -q "$B"'
  $H ui removeboard Gamma >/dev/null; sleep 1
  check "removing a workspace closes its window" '[[ $(win_count) == 1 ]]'
  $H tile send $A $'echo tabs-ok-$((6*7))\n'; sleep 1
  check "the remaining window's terminal still works" '$H tile read $A --bytes 2000 | grep -q "tabs-ok-42"'
  stop_app
}

# Signed Telegram launch data for user $1 with bot token $2 (what the Mini App sends).
scenario_phone() {
  echo "phone: agents send messages and files to Telegram, highlighted in the chat and the Mini App"
  reset
  local FAKE=$PWD/$OUT/fake-bin TG=18767 FILES=$PWD/$OUT/phone-files
  mkdir -p $FAKE $PITWALL_HOME $FILES
  print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"\$(cat $FAKE/claude.fixture)\" \"\$@\"" > $FAKE/claude
  chmod +x $FAKE/claude
  python3 scripts/fake-telegram.py $TG >/dev/null 2>&1 & local TGPID=$!
  print -r -- '{"telegram-bot":"123:test"}' > $PITWALL_HOME/secrets.json; chmod 600 $PITWALL_HOME/secrets.json
  print -r -- '{"telegram":{"ownerID":"777","chatID":"777","botName":"fake_bot"},"slack":{}}' > $PITWALL_HOME/channels.json
  defaults write dev.pitwall.app.isolated miniApp -bool true
  # A real (small) PNG and an HTML report to send.
  python3 - $FILES/lap-chart.png <<'PY'
import struct, sys, zlib
w, h = 240, 120
rows = b"".join(b"\x00" + bytes(c for x in range(w) for c in ((40, 110, 230) if (x // 20 + y // 20) % 2 else (230, 240, 255))) for y in range(h))
chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
open(sys.argv[1], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
PY
  print -r -- '<!doctype html><title>Lap report</title><h1>Lap report</h1><p>Best lap 1:42.3</p>' > $FILES/lap-report.html
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_TELEGRAM_API=http://127.0.0.1:$TG PITWALL_MINIAPP_DIR=$PWD/miniapp
  start_app
  $H ui mode harness >/dev/null
  tglog() { curl -s http://127.0.0.1:$TG/_log; }

  # 1. The CLI sends what the tool sends: the message, then the files as replies.
  local OUTP=$($H phone "Best lap **1:42.3** on the new setup." --title "Setup B is faster" --file $FILES/lap-chart.png --file $FILES/lap-report.html)
  local P=$(print -r -- "$OUTP" | grep -o 'p-[0-9a-f]\{8\}' | head -1)
  check "send accepted ($P)" '[[ $P == p-* ]]'
  sleep 3
  local SENT=$(tglog | python3 -c "
import json,sys
log=json.load(sys.stdin)
msg=[c for c in log if c['method']=='sendMessage' and 'Setup B is faster' in c['params'].get('text','')]
ph=[c for c in log if c['method']=='sendPhoto']; doc=[c for c in log if c['method']=='sendDocument']
ok = msg and '<b>Setup B is faster</b>' in msg[0]['params']['text'] and '<b>1:42.3</b>' in msg[0]['params']['text']
ok = ok and ph and ph[0]['params']['photo']['file']=='lap-chart.png' and ph[0]['params']['photo']['size']>100
ok = ok and doc and doc[0]['params']['document']['file']=='lap-report.html' and ph[0]['params']['reply_to_message_id']==doc[0]['params']['reply_to_message_id']
print('yes' if ok else 'no')")
  check "Telegram got the message (HTML), the chart as a photo and the report as a document" '[[ $SENT == yes ]]'
  check "the send is marked delivered, with copies of its files" 'grep -q "\"status\":\"sent\"" $PITWALL_HOME/phone/sends.json && [[ -s $PITWALL_HOME/phone/$P/lap-report.html ]]'
  check "a missing file is refused" '! $H phone "x" --file $FILES/nope.png 2>/dev/null'
  check "an empty send is refused" '! $H phone "" 2>/dev/null'

  # 2. From a chat's Pitwall MCP server: named after the chat's agent.
  local ID=$($H ui newchat | tr -d '"'); sleep 1
  local BID=$(cd "$PITWALL_HOME/boards" && ls -t | head -1 | sed 's/\.json$//')
  local R=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"send_to_phone","arguments":{"text":"From the chat","files":["lap-chart.png"]}}}' \
    | (HABS="$PWD/$H"; cd $FILES && env -u PITWALL_TILE_ID -u PITWALL_SOCKET PITWALL_CHAT_ID=$ID PITWALL_BOARD_ID=$BID "$HABS" mcp) | tail -1)
  local P2=$(print -r -- "$R" | grep -o 'p-[0-9a-f]\{8\}' | head -1)
  check "send_to_phone works from a chat, relative paths too ($P2)" '[[ $P2 == p-* ]]'
  sleep 2
  check "the message names the chat's agent and workspace" 'tglog | python3 -c "import json,sys; sys.exit(0 if any(c[\"params\"].get(\"text\",\"\").startswith(\"📲 <b>Claude</b> · \") for c in json.load(sys.stdin)) else 1)"'

  # 3. A chat whose agent called send_to_phone shows it as a highlighted card.
  python3 - $FAKE/phone.jsonl "$P" <<'PY'
import json, sys
p = sys.argv[2]
rows = [
  {"dir": "send", "msg": {"type": "user"}},
  {"dir": "recv", "msg": {"type": "system", "subtype": "init", "session_id": "s-phone", "model": "claude-haiku-5-5"}},
  {"dir": "recv", "msg": {"type": "assistant", "message": {"content": [{"type": "text", "text": "Setup B is faster; sending you the chart and the report."}]}}},
  {"dir": "recv", "msg": {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_p1", "name": "mcp__pitwall__send_to_phone",
     "input": {"title": "Setup B is faster", "text": "Best lap 1:42.3", "files": ["lap-chart.png", "lap-report.html"]}}]}}},
  {"dir": "recv", "msg": {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_p1",
     "content": [{"type": "text", "text": f"Sending to the user's phone on Telegram with 2 files ({p})."}]}]}}},
  {"dir": "recv", "msg": {"type": "assistant", "message": {"content": [{"type": "text", "text": "Sent to your phone."}]}}},
  {"dir": "recv", "msg": {"type": "result", "subtype": "success", "result": "Sent to your phone.", "duration_ms": 900}},
]
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
  echo $FAKE/phone.jsonl > $FAKE/claude.fixture
  local CH=$($H ui chat "--agent claude Compare the setups and send me the results"); sleep 1
  wait_chat done 20
  sleep 1
  $H ui snapshot $PWD/$OUT/phone-card.png >/dev/null
  check "the chat finished" '$H ui chatstate | grep -q "^done"'

  # 4. The Mini App shows the card and serves the files, only to the paired owner.
  local n=0; until [[ -s $PITWALL_HOME/run/miniapp.json ]] || (( ++n > 20 )); do sleep 0.25; done
  local PORT=$(python3 -c "import json; print(json.load(open('$PITWALL_HOME/run/miniapp.json'))['port'])" 2>/dev/null)
  local U=http://127.0.0.1:$PORT AUTH=$(initdata 777 123:test) STRANGER=$(initdata 999 123:test)
  check "Mini App chat has the phone card" 'curl -s -H "X-Init-Data: $AUTH" "$U/api/chat?id=$CH" | grep -q "\"k\":\"phone\".*\"sent\":\"$P\"\|\"sent\":\"$P\".*\"k\":\"phone\""'
  check "Mini App serves the HTML report" 'curl -s "$U/api/sentfile?id=$P&i=1&auth=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))" "$AUTH")" | grep -q "Best lap 1:42.3"'
  check "and not to a stranger" '[[ $(curl -s -o /dev/null -w "%{http_code}" -H "X-Init-Data: $STRANGER" "$U/api/sentfile?id=$P&i=1") == 401 ]]'
  curl -s http://127.0.0.1:$TG/_log > $OUT/phone-telegram.json
  defaults delete dev.pitwall.app.isolated miniApp 2>/dev/null
  unset PITWALL_CLAUDE_BIN PITWALL_TELEGRAM_API PITWALL_MINIAPP_DIR
  stop_app
  kill $TGPID 2>/dev/null
}

scenario_aws() {
  echo "aws: SSO sign-in approved from the phone, with a fake aws CLI and Telegram"
  reset
  local FAKE=$PWD/$OUT/fake-aws TG=18768
  rm -rf $FAKE; mkdir -p $FAKE $PITWALL_HOME
  # Prints what aws-cli 2.34 prints, then waits for "approve" or "expire".
  print -r -- "#!/bin/zsh
print -r -- \"\$*\" >> $FAKE/args
[[ -e $FAKE/mute ]] && { print 'Something Pitwall has never seen'; sleep 60; exit 0; }
print 'Browser will not be automatically opened.\nPlease visit the following URL:\n\nhttps://x.awsapps.test/start/#/device\n\nThen enter the code:\n\nABCD-EFGH\n\nAlternatively, you may visit the following URL which will autofill the code upon loading:\nhttps://x.signin.test/platform/authorize?request_uri=urn%3Aietf%3AAAAA-b_c&identitystore_id=d-1'
while true; do
  [[ -e $FAKE/approve ]] && { rm $FAKE/approve; print 'Successfully logged into Start URL'; exit 0; }
  [[ -e $FAKE/expire ]] && { rm $FAKE/expire; print -u2 'The pending authorization to retrieve an SSO token has expired.'; exit 255; }
  sleep 0.2
done" > $FAKE/aws
  chmod +x $FAKE/aws
  print -r -- "[sso-session work]
sso_start_url = https://x.awsapps.test/start
[profile work-staging]
sso_session = work
[sso-session other]
sso_start_url = https://y.awsapps.test/start" > $FAKE/config
  print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"$PWD/Tests/Fixtures/harness/claude/04_permissions_allow_deny_always.jsonl\" \"\$@\"" > $FAKE/claude
  chmod +x $FAKE/claude
  python3 scripts/fake-telegram.py $TG >/dev/null 2>&1 & local TGPID=$!
  print -r -- '{"telegram-bot":"123:test"}' > $PITWALL_HOME/secrets.json; chmod 600 $PITWALL_HOME/secrets.json
  print -r -- '{"telegram":{"ownerID":"777","chatID":"777","botName":"fake_bot"},"slack":{}}' > $PITWALL_HOME/channels.json
  defaults write dev.pitwall.app.isolated miniApp -bool true
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_TELEGRAM_API=http://127.0.0.1:$TG PITWALL_MINIAPP_DIR=$PWD/miniapp PITWALL_AWS_BIN=$FAKE/aws AWS_CONFIG_FILE=$FAKE/config
  start_app
  $H ui mode harness >/dev/null
  tghas() { curl -s http://127.0.0.1:$TG/_log | python3 -c "import json,sys; sys.exit(0 if any(c['method']=='$1' and all(w in json.dumps(c['params'], ensure_ascii=False) for w in sys.argv[1:]) for c in json.load(sys.stdin)) else 1)" "${@:2}"; }
  tap() { curl -s -X POST -d "{\"callback_query\":{\"id\":\"1\",\"from\":{\"id\":$1},\"data\":\"$2\",\"message\":{\"message_id\":100,\"chat\":{\"id\":$1}}}}" http://127.0.0.1:$TG/_push >/dev/null; sleep 1.5; }

  # 1. The CLI: a profile finds its session, the link goes to the phone, approval ends it with 0.
  check "with two sessions, it asks which" '! $H sso 2>/dev/null'
  check "a name that isn't in the config is refused" '! $H sso nope 2>/dev/null'
  $H sso work-staging > $FAKE/out 2>&1 & local CLI=$!
  sleep 3
  check "aws ran with a device code for that session" 'grep -qx -- "sso login --sso-session=work --use-device-code --no-browser" $FAKE/args'
  check "the CLI shows the link and code" 'grep -q "Code: ABCD-EFGH" $FAKE/out'
  check "Telegram got the code and a link button" 'tghas sendMessage "Sign in to AWS · work" "ABCD-EFGH" "\"url\": \"https://x.signin.test/platform/authorize?request_uri=urn%3Aietf%3AAAAA-b_c&identitystore_id=d-1\""'
  check "both say to log in to the AWS portal first" 'grep -q "First log in to AWS in that browser: https://x.awsapps.test/start" $FAKE/out && tghas sendMessage "1. Log in" "2. Approve code" "\"url\": \"https://x.awsapps.test/start\""'
  touch $FAKE/approve
  check "approved: the CLI exits 0" 'wait $CLI'
  sleep 0.5
  check "the message says signed in" 'tghas editMessageText "Signed in on your Mac"'

  # 2. A chat's agent asks through MCP and is woken with the result.
  local ID=$($H ui newchat | tr -d '"'); sleep 1
  local BID=$(cd "$PITWALL_HOME/boards" && ls -t | head -1 | sed 's/\.json$//')
  local R=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"aws_sign_in","arguments":{"session":"work"}}}' \
    | env -u PITWALL_TILE_ID -u PITWALL_SOCKET PITWALL_CHAT_ID=$ID PITWALL_BOARD_ID=$BID $H mcp | tail -1)
  check "aws_sign_in tells the agent to end its turn" '[[ $R == *"End your turn"* ]]'
  sleep 1.5; touch $FAKE/approve; sleep 3
  check "the agent is told when it's done" 'grep -q "The user signed in to AWS (work)" $PITWALL_HOME/chats/$ID.log'

  check "from a chat, the phone isn't messaged while you're here" '[[ $(curl -s http://127.0.0.1:$TG/_log | grep -o "Asked by Claude" | wc -l) -eq 0 ]]'

  # 2b. A reply that says to run it: the chat offers a card, whatever tools the agent has.
  python3 - $FAKE/suggest.jsonl <<'PY'
import json, sys
text = "I can't see Monday's costs yet because the AWS login expired overnight. Please run this and approve it in the browser:\n\n! aws sso login --sso-session work\n\nOnce you're signed in, I'll compare Monday with the weekend."
rows = [
  {"dir": "send", "msg": {"type": "user"}},
  {"dir": "recv", "msg": {"type": "system", "subtype": "init", "session_id": "s-aws", "model": "claude-haiku-5-5"}},
  {"dir": "recv", "msg": {"type": "assistant", "message": {"content": [{"type": "text", "text": text}]}}},
  {"dir": "recv", "msg": {"type": "result", "subtype": "success", "result": text, "duration_ms": 900}},
]
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
  print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"$FAKE/suggest.jsonl\" \"\$@\"" > $FAKE/claude
  local CH=$($H ui chat "--agent claude How are Monday's costs?"); wait_chat done 20; sleep 1
  $H ui snapshot $PWD/$OUT/aws-card.png >/dev/null
  check "the reply's command becomes a sign-in card" '[[ $($H ui awscard) == *work* ]]'
  sleep 2; $H ui snapshot $PWD/$OUT/aws-card-code.png >/dev/null
  check "pressing it opens the page in the Mac's browser" 'grep -q "x.signin.test/platform/authorize?request_uri=" $PITWALL_HOME/run/aws-opened'
  touch $FAKE/approve; sleep 2.5
  check "then the agent is told to carry on" 'grep -q "The user signed in to AWS (work)" $PITWALL_HOME/chats/$CH.log'
  check "and the card is gone" '! $H ui awscard 2>/dev/null'

  # 2c. Output it can't read: an error with a way on, not a spinner for ever.
  touch $FAKE/mute; $H sso work > $FAKE/out2 2>&1 & CLI=$!
  sleep 8; rm $FAKE/mute
  check "no code: it says so and gives up" '! wait $CLI && grep -q "give Pitwall a code" $FAKE/out2'

  # 3. From Telegram: only the owner's buttons work; an expired code can be tried again.
  local BEFORE=$(wc -l < $FAKE/args)
  tap 999 "s|go|work"
  check "a stranger can't start one" '[[ $(wc -l < $FAKE/args) == $BEFORE ]]'
  tap 777 "s|go|work"
  check "the owner can" '(( $(wc -l < $FAKE/args) == BEFORE + 1 ))'
  touch $FAKE/expire; sleep 2
  check "expired: says so, with Try again" 'tghas editMessageText "expired" "Try again" "s|go|work"'

  # 4. The Mini App: start, see the code, cancel (which stops the CLI).
  local PORT=$(python3 -c "import json; print(json.load(open('$PITWALL_HOME/run/miniapp.json'))['port'])" 2>/dev/null)
  local U=http://127.0.0.1:$PORT AUTH=$(initdata 777 123:test)
  awsf() { curl -s -H "X-Init-Data: $AUTH" $U/api/state | python3 -c "import json,sys; print(next(a for a in json.load(sys.stdin)['aws'] if a['name']=='other').get('$1',''))"; }
  curl -s -X POST -H "X-Init-Data: $AUTH" -d '{"name":"other"}' $U/api/awssignin >/dev/null; sleep 1.5
  check "the Mini App gets the code" '[[ $(awsf status) == waiting && $(awsf code) == ABCD-EFGH ]]'
  curl -s -X POST -H "X-Init-Data: $AUTH" -d "{\"id\":\"$(awsf id)\"}" $U/api/awscancel >/dev/null; sleep 1
  check "cancel stops the CLI" '[[ $(awsf status) == failed && $(awsf error) == Canceled ]] && ! pgrep -f "$FAKE/aws" >/dev/null'
  defaults delete dev.pitwall.app.isolated miniApp 2>/dev/null
  unset PITWALL_CLAUDE_BIN PITWALL_TELEGRAM_API PITWALL_MINIAPP_DIR PITWALL_AWS_BIN AWS_CONFIG_FILE
  stop_app
  kill $TGPID 2>/dev/null
}

initdata() { python3 - "$1" "$2" <<'PY'
import hmac, hashlib, json, sys, time, urllib.parse
user, token = sys.argv[1], sys.argv[2]
f = {"auth_date": str(int(time.time())), "query_id": "AAtest", "user": json.dumps({"id": int(user), "first_name": "Test"}, separators=(",", ":"))}
check = "\n".join(f"{k}={f[k]}" for k in sorted(f))
secret = hmac.new(b"WebAppData", token.encode(), hashlib.sha256).digest()
f["hash"] = hmac.new(secret, check.encode(), hashlib.sha256).hexdigest()
print(urllib.parse.urlencode(f, quote_via=urllib.parse.quote))
PY
}

scenario_miniapp() {
  echo "miniapp: the Telegram Mini App's API, signed by Telegram for the paired owner only"
  reset
  local FAKE=$PWD/$OUT/fake-bin FIX=$PWD/Tests/Fixtures/harness ID TG=18766
  mkdir -p $FAKE $PITWALL_HOME
  print -r -- "#!/bin/zsh
exec python3 $PWD/scripts/fake-engine.py \"\$(cat $FAKE/claude.fixture)\" \"\$@\"" > $FAKE/claude
  chmod +x $FAKE/claude
  python3 scripts/fake-telegram.py $TG >/dev/null 2>&1 & local TGPID=$!
  print -r -- '{"telegram-bot":"123:test"}' > $PITWALL_HOME/secrets.json; chmod 600 $PITWALL_HOME/secrets.json
  print -r -- '{"telegram":{"ownerID":"777","chatID":"777","botName":"fake_bot"},"slack":{}}' > $PITWALL_HOME/channels.json
  defaults write dev.pitwall.app.isolated miniApp -bool true
  export PITWALL_CLAUDE_BIN=$FAKE/claude PITWALL_TELEGRAM_API=http://127.0.0.1:$TG PITWALL_MINIAPP_DIR=$PWD/miniapp
  echo $FIX/claude/04_permissions_allow_deny_always.jsonl > $FAKE/claude.fixture
  # MINIAPP_TUNNEL=1 also checks the real Cloudflare quick tunnel (needs cloudflared and the network).
  [[ -n ${MINIAPP_TUNNEL:-} ]] && export PITWALL_MINIAPP_TUNNEL=1
  start_app
  $H ui mode harness >/dev/null
  local n=0; until [[ -s $PITWALL_HOME/run/miniapp.json ]] || (( ++n > 20 )); do sleep 0.25; done
  local PORT=$(python3 -c "import json; print(json.load(open('$PITWALL_HOME/run/miniapp.json'))['port'])" 2>/dev/null)
  local U=http://127.0.0.1:$PORT AUTH=$(initdata 777 123:test) STRANGER=$(initdata 999 123:test) FORGED=$(initdata 777 456:other)
  check "serves the app" 'curl -sf $U/ | grep -q "<title>Pitwall</title>"'
  check "no files outside the app" '[[ $(curl -s -o /dev/null -w "%{http_code}" "$U/../../secrets.json") == 404 ]]'
  check "no auth: refused" '[[ $(curl -s -o /dev/null -w "%{http_code}" $U/api/state) == 401 ]]'
  check "a stranger: refused" '[[ $(curl -s -o /dev/null -w "%{http_code}" -H "X-Init-Data: $STRANGER" $U/api/state) == 401 ]]'
  check "signed with another bot: refused" '[[ $(curl -s -o /dev/null -w "%{http_code}" -H "X-Init-Data: $FORGED" $U/api/state) == 401 ]]'
  api() { curl -s -H "X-Init-Data: $AUTH" "$@"; }
  ID=$($H ui chat "--agent claude Use the Bash tool to run exactly: touch p_allow.txt")
  wait_chat waiting 20
  local S=$(api $U/api/state)
  check "owner sees workspaces and chats" 'print -r -- "$S" | python3 -c "import json,sys; s=json.load(sys.stdin); assert s[\"workspaces\"] and any(c[\"id\"]==\"$ID\" for c in s[\"chats\"])"'
  local ASK=$(print -r -- "$S" | python3 -c "import json,sys; print(next(a['id'] for a in json.load(sys.stdin)['asks'] if a.get('chat')=='$ID'))" 2>/dev/null)
  check "the approval is in Needs you" '[[ -n "$ASK" ]]'
  check "the chat shows the ask in line" 'api "$U/api/chat?id=$ID" | grep -q "\"k\":\"ask\""'
  longpoll() {  # $1 = base URL: a long poll must hold, then answer when something changes
    zmodload zsh/datetime
    local V=$(api "$1/api/wait?v=" | python3 -c "import json,sys; print(json.load(sys.stdin)['v'])")
    ( sleep 1.5; api -X POST -H "Content-Type: application/json" -d "{\"chat\":\"$ID\"}" $U/api/favorite >/dev/null ) &
    local T0=$EPOCHREALTIME V2=$(api --max-time 20 "$1/api/wait?v=$V" | python3 -c "import json,sys; print(json.load(sys.stdin)['v'])")
    local DT=$(( EPOCHREALTIME - T0 ))
    wait $!
    [[ -n $V && -n $V2 && $V2 != $V ]] && (( DT > 1.2 && DT < 6 ))
  }
  check "long poll waits, then wakes on a change" 'longpoll $U'
  api -X POST -H "Content-Type: application/json" -d "{\"ask\":\"$ASK\",\"decision\":\"allow\"}" $U/api/answer >/dev/null
  wait_chat done 20
  check "Allow from the app reached Claude" 'grep -q "\"behavior\":\"allow\"" $PITWALL_HOME/chats/$ID.log'
  check "the chat notes it was answered from Telegram" 'api "$U/api/chat?id=$ID" | grep -q "from Telegram"'
  api -X POST -H "Content-Type: application/json" -d "{\"chat\":\"$ID\",\"key\":\"model\",\"value\":\"haiku\"}" $U/api/option >/dev/null
  check "model changed from the app" 'api $U/api/state | python3 -c "import json,sys; assert next(c for c in json.load(sys.stdin)[\"chats\"] if c[\"id\"]==\"$ID\")[\"model\"]==\"haiku\""'
  api -X POST -H "Content-Type: application/json" -d "{\"chat\":\"$ID\",\"text\":\"hello from the mini app\"}" $U/api/send >/dev/null
  sleep 2
  check "message went to the chat" 'grep -q "hello from the mini app" $PITWALL_HOME/chats/$ID.log'
  local WS=$(api $U/api/state | python3 -c "import json,sys; s=json.load(sys.stdin); c=next(c for c in s['chats'] if c['id']=='$ID'); print(c['ws'], c['agent'])")
  local NEW=$(api -X POST -H "Content-Type: application/json" -d "{\"ws\":\"${WS% *}\",\"agent\":\"${WS#* }\",\"text\":\"Use the Bash tool to run exactly: touch p_new.txt\"}" $U/api/new | python3 -c "import json,sys; print(json.load(sys.stdin).get('id',''))")
  sleep 3
  check "new chat started from the app" '[[ -n "$NEW" ]] && grep -q "p_new.txt" $PITWALL_HOME/chats/$NEW.log'
  # Files from the phone: uploaded into the chat's folder, sent as the Mac's "Attached:" list.
  python3 -c "import os; open('$OUT/up.bin','wb').write(os.urandom(5*1024*1024))"
  sips -s format png -z 64 64 /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns --out $OUT/up.png >/dev/null 2>&1
  local UP=$(api -X POST --data-binary @$OUT/up.png -H "Content-Type: application/octet-stream" "$U/api/upload?name=shot.png&chat=$ID")
  local UPATH=$(print -r -- "$UP" | python3 -c "import json,sys; print(json.load(sys.stdin).get('path',''))")
  local ATT=${UPATH:h:h}   # the attachments folder (support is the home itself in test instances)
  check "photo uploads into the chat's folder" '[[ ${ATT:t} == attachments && $UPATH == $ATT/$ID/*shot.png ]] && cmp -s $UPATH $OUT/up.png'
  check "a 5 MB file uploads (over the 4 MB API limit)" 'api -X POST --data-binary @$OUT/up.bin -H "Content-Type: application/octet-stream" "$U/api/upload?name=big.bin&chat=$ID" | grep -q big.bin'
  check "stranger can't upload" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Init-Data: $STRANGER" --data-binary @$OUT/up.png "$U/api/upload?name=x.png") == 401 ]]'
  check "the upload can be shown back" 'api -o $OUT/up-back.png "$U/api/attachment?path=$UPATH" && cmp -s $OUT/up-back.png $OUT/up.png'
  # As the phone loads an <img>: URLSearchParams query (spaces become "+"), the launch data in the query.
  local SPATH=$(api -X POST --data-binary @$OUT/up.png -H "Content-Type: application/octet-stream" "$U/api/upload?name=Screenshot+2026-12-14+at+10.02.png&chat=$ID" | python3 -c "import json,sys; print(json.load(sys.stdin).get('path',''))")
  local SQ=$(python3 -c "import urllib.parse,sys; print(urllib.parse.urlencode({'path': sys.argv[1], 'auth': sys.argv[2]}))" "$SPATH" "$AUTH")
  check "an image named with spaces loads like the phone asks for it" '[[ $SPATH == *"Screenshot 2026-12-14 at 10.02.png" ]] && curl -sf -o $OUT/up-sp.png "$U/api/attachment?$SQ" && cmp -s $OUT/up-sp.png $OUT/up.png'
  check "nothing outside attachments can be read" '[[ $(api -s -o /dev/null -w "%{http_code}" "$U/api/attachment?path=$PITWALL_HOME/secrets.json") == 404 && $(api -s -o /dev/null -w "%{http_code}" "$U/api/attachment?path=$ATT/../secrets.json") == 404 ]]'
  # The fixture's next turn asks again: answer it, so the file message goes out instead of queueing.
  local ASK2=$(api $U/api/state | python3 -c "import json,sys; print(next((a['id'] for a in json.load(sys.stdin)['asks'] if a.get('chat')=='$ID'), ''))")
  [[ -n $ASK2 ]] && api -X POST -H "Content-Type: application/json" -d "{\"ask\":\"$ASK2\",\"decision\":\"deny\"}" $U/api/answer >/dev/null
  wait_chat done 20
  api -X POST -H "Content-Type: application/json" -d "{\"chat\":\"$ID\",\"text\":\"look at this\",\"files\":[\"$UPATH\"]}" $U/api/send >/dev/null
  sleep 2
  check "message with a file reached the chat" 'grep -q "Attached:" $PITWALL_HOME/chats/$ID.log && grep -q "shot.png" $PITWALL_HOME/chats/$ID.log'
  check "the chat shows the file on the phone" 'api "$U/api/chat?id=$ID" | grep -q "\"image\":true"'
  check "a path outside attachments is refused" '[[ $(api -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" -d "{\"chat\":\"$ID\",\"files\":[\"$PITWALL_HOME/secrets.json\"]}" $U/api/send) == 400 ]]'
  local NUP=$(api -X POST --data-binary @$OUT/up.png -H "Content-Type: application/octet-stream" "$U/api/upload?name=first.png" | python3 -c "import json,sys; print(json.load(sys.stdin).get('path',''))")
  local NEW2=$(api -X POST -H "Content-Type: application/json" -d "{\"ws\":\"${WS% *}\",\"agent\":\"${WS#* }\",\"files\":[\"$NUP\"]}" $U/api/new | python3 -c "import json,sys; print(json.load(sys.stdin).get('id',''))")
  sleep 3
  check "new chat from just a file; the file moves into its folder" '[[ -n $NEW2 && ! -e $NUP ]] && ls $ATT/$NEW2/*first.png >/dev/null 2>&1 && grep -q "first.png" $PITWALL_HOME/chats/$NEW2.log'
  check "stranger can't act" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Init-Data: $STRANGER" -d "{\"chat\":\"$ID\",\"text\":\"x\"}" $U/api/send) == 401 ]]'
  check "stranger can't delete a chat" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Init-Data: $STRANGER" -d "{\"chat\":\"$NEW2\"}" $U/api/delete) == 401 ]]'
  api -X POST -H "Content-Type: application/json" -d "{\"chat\":\"$NEW2\"}" $U/api/delete >/dev/null
  sleep 1
  check "delete removes the chat, its transcript and files" '! api $U/api/state | grep -q "\"$NEW2\"" && [[ ! -e $PITWALL_HOME/chats/$NEW2.log && ! -e $ATT/$NEW2 ]]'
  # Archive is not delete: out of the list, everything kept; a message brings it back.
  post() { api -X POST -H "Content-Type: application/json" -d "$2" $U/api/$1; }
  chatf() { api $U/api/state | python3 -c "import json,sys; c=next((c for c in json.load(sys.stdin)['chats'] if c['id']=='$1'), None); print('gone' if c is None else c.get('$2', ''))"; }
  check "stranger can't archive" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Init-Data: $STRANGER" -d "{\"chat\":\"$NEW\"}" $U/api/archive) == 401 ]]'
  local NST=$(chatf $NEW state)
  if [[ $NST == working || $NST == waiting ]]; then
    check "a busy chat isn't archived unless told to stop" 'post archive "{\"chat\":\"$NEW\"}" | grep -q "still working" && [[ -z $(chatf $NEW archived) ]]'
  fi
  post archive "{\"chat\":\"$NEW\",\"stop\":true}" >/dev/null; sleep 0.5
  check "archive: listed as archived, transcript kept" '[[ -n $(chatf $NEW archived) && -e $PITWALL_HOME/chats/$NEW.log ]]'
  post unarchive "{\"chat\":\"$NEW\"}" >/dev/null; sleep 0.3
  check "unarchive: back in the list" '[[ -z $(chatf $NEW archived) ]]'
  post archive "{\"chat\":\"$NEW\"}" >/dev/null; sleep 0.3
  post send "{\"chat\":\"$NEW\",\"text\":\"back from the archive\"}" >/dev/null; sleep 2
  check "a message to an archived chat unarchives it" '[[ -z $(chatf $NEW archived) ]] && grep -q "back from the archive" $PITWALL_HOME/chats/$NEW.log'
  check "archive all finished answers" 'post archivefinished "{\"ws\":\"${WS% *}\"}" | grep -q "\"archived\""'
  local RB=$($H board new "Doomed" | tr -d '"[:space:]'); sleep 0.5
  $H tile new --title "Doomed sleeper" -- python3 -c 'import time; time.sleep(600)  # pw-doomed-ws' >/dev/null; sleep 1.5
  $H board switch "${WS%% *}" >/dev/null 2>&1; sleep 0.5
  check "a second workspace with a running terminal" '[[ -n $RB ]] && pgrep -f pw-doomed-ws >/dev/null'
  check "stranger can't remove a workspace" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Init-Data: $STRANGER" -d "{\"ws\":\"$RB\"}" $U/api/removews) == 401 ]]'
  api -X POST -H "Content-Type: application/json" -d "{\"ws\":\"$RB\"}" $U/api/removews >/dev/null
  sleep 1.5
  check "remove workspace from the app: gone, and its terminal stopped" '! api $U/api/state | grep -q "\"$RB\"" && ! pgrep -f pw-doomed-ws >/dev/null'
  # The real UI against the real API, as Telegram opens it (launch data in the URL hash).
  local CH="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
  if [[ -x $CH ]]; then
    local HASH="tgWebAppData=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$AUTH")&tgWebAppVersion=8.0&tgWebAppPlatform=ios"
    print -r -- "<body style='margin:0;background:#2a2c31;display:flex;gap:20px;padding:20px'>
<iframe src='$U/?theme=dark#$HASH' style='width:390px;height:844px;border:0;border-radius:24px'></iframe>
<iframe src='$U/?theme=dark&chat=$ID#$HASH' style='width:390px;height:844px;border:0;border-radius:24px'></iframe>
<iframe src='$U/?theme=dark&tab=agents#$HASH' style='width:390px;height:844px;border:0;border-radius:24px'></iframe></body>" > $OUT/miniapp-frame.html
    "$CH" --headless=new --disable-gpu --hide-scrollbars --window-size=1270,884 --virtual-time-budget=5000 --screenshot=$PWD/$OUT/miniapp-live.png "file://$PWD/$OUT/miniapp-frame.html" >/dev/null 2>&1
    check "live UI rendered" '[[ -s $OUT/miniapp-live.png ]]'
  fi
  if [[ -n ${MINIAPP_TUNNEL:-} ]]; then
    local PUB=""; n=0
    until [[ -n "$PUB" ]] || (( ++n > 60 )); do PUB=$(python3 -c "import json; print(json.load(open('$PITWALL_HOME/run/miniapp.json'))['url'] or '')" 2>/dev/null); sleep 0.5; done
    echo "  tunnel: ${PUB:-none}"
    # A new trycloudflare.com name can take a few seconds to resolve.
    n=0; until curl -sf -o /dev/null -H "X-Init-Data: $AUTH" $PUB/api/state || (( ++n > 30 )); do sleep 1; done
    check "reachable over HTTPS through the tunnel" 'curl -sf -H "X-Init-Data: $AUTH" $PUB/api/state | grep -q workspaces'
    check "stranger refused through the tunnel too" '[[ $(curl -s -o /dev/null -w "%{http_code}" -H "X-Init-Data: $STRANGER" $PUB/api/state) == 401 ]]'
    check "long poll wakes on a change through the tunnel" 'longpoll $PUB'
    check "bot menu button points at the tunnel" 'curl -s http://127.0.0.1:$TG/_log | grep -q "setChatMenuButton" && curl -s http://127.0.0.1:$TG/_log | grep -q "${PUB#https://}"'
  fi
  defaults delete dev.pitwall.app.isolated miniApp 2>/dev/null
  unset PITWALL_CLAUDE_BIN PITWALL_TELEGRAM_API PITWALL_MINIAPP_DIR PITWALL_MINIAPP_TUNNEL
  stop_app
  kill $TGPID 2>/dev/null
}

scenario_mesh() {
  echo "mesh: Connected Macs, two isolated instances (A = hub, B = joiner) on this Mac"
  reset
  local MA=$PITWALL_HOME-mesh-a MB=$PITWALL_HOME-mesh-b TG=18767 PA PB
  rm -rf $MA $MB; mkdir -p $MA $MB
  python3 scripts/fake-telegram.py $TG >/dev/null 2>&1 & local TGPID=$!
  print -r -- '{"telegram-bot":"123:test"}' > $MA/secrets.json; chmod 600 $MA/secrets.json
  print -r -- '{"telegram":{"ownerID":"777","chatID":"777","botName":"fake_bot"},"slack":{}}' > $MA/channels.json
  defaults write dev.pitwall.app.isolated miniApp -bool true
  export PITWALL_MESH_RING=uitest-$$ PITWALL_TELEGRAM_API=http://127.0.0.1:$TG PITWALL_MINIAPP_DIR=$PWD/miniapp
  ma() { PITWALL_HOME=$MA $H "$@"; }
  mb() { PITWALL_HOME=$MB $H "$@"; }
  up_a() { PITWALL_HOME=$MA PITWALL_MESH_NAME="Hub Mac" $APP/Contents/MacOS/Pitwall >$OUT/mesh-a.log 2>&1 & PA=$!; disown; }
  up_b() { env PITWALL_HOME=$MB PITWALL_MESH_NAME="Mini" "$@" $APP/Contents/MacOS/Pitwall >$OUT/mesh-b.log 2>&1 & PB=$!; disown; }
  q() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
  # waits until $1 (a python expression on B's or A's status) is True
  until_a() { local n=0; until [[ $(ma mesh status 2>/dev/null | q "$1") == True ]] || (( ++n > ${2:-40} )); do sleep 0.5; done; }
  until_b() { local n=0; until [[ $(mb mesh status 2>/dev/null | q "$1") == True ]] || (( ++n > ${2:-40} )); do sleep 0.5; done; }
  up_a; up_b; sleep 5
  check "nothing listens before pairing" '[[ $(ma mesh status | q "d[\"listening\"]") == 0 ]]'

  # 1. QR path, as the hub's Mini App receives it from Telegram's scanner.
  mb mesh join >/dev/null; until_b '"offer" in d and d["listening"] > 0'
  local URI=$(mb mesh status | q 'd["offer"]["uri"]') CODE=$(mb mesh status | q 'd["offer"]["code"]')
  check "the QR doesn't carry the typed code" '[[ -n $CODE && $URI != *"$CODE"* ]]'
  local n=0; until [[ -s $MA/run/miniapp.json ]] || (( ++n > 20 )); do sleep 0.25; done
  local MP=$(python3 -c "import json; print(json.load(open('$MA/run/miniapp.json'))['port'])" 2>/dev/null)
  local AUTH=$(initdata 777 123:test) STRANGER=$(initdata 999 123:test)
  check "a stranger can't pair a Mac" '[[ $(curl -s -o /dev/null -w "%{http_code}" -H "X-Init-Data: $STRANGER" -H "Content-Type: application/json" -d "{\"offer\":\"$URI\"}" http://127.0.0.1:$MP/api/macpair) == 401 ]]'
  curl -s -H "X-Init-Data: $AUTH" -H "Content-Type: application/json" -d "{\"offer\":\"$URI\"}" http://127.0.0.1:$MP/api/macpair >/dev/null
  until_b 'd["role"] == "satellite" and d["macs"][0]["online"]'
  check "paired from the phone: B is A's satellite" '[[ $(mb mesh status | q "d[\"role\"]") == satellite && $(ma mesh status | q "d[\"role\"]") == hub ]]'
  local FA=$(ma mesh status | q 'd["pairing"].split()[-1]') FB=$(mb mesh status | q 'd["pairing"].split()[-1]')
  check "both Macs show the same fingerprint" '[[ -n $FA && $FA == $FB ]]'
  check "the phone lists the new Mac" 'curl -s -H "X-Init-Data: $AUTH" http://127.0.0.1:$MP/api/state | q "any(m[\"name\"]==\"Mini\" and m[\"online\"] for m in d[\"macs\"])" | grep -q True'

  # 2. Presence: a new workspace on A shows up on B.
  ma board new mesh-ws >/dev/null 2>&1
  until_b 'any(s["name"]=="mesh-ws" for s in d["macs"][0]["spaces"])' 20
  check "B sees A's new workspace" '[[ $(mb mesh status | q "any(s[\"name\"]==\"mesh-ws\" for s in d[\"macs\"][0][\"spaces\"])") == True ]]'
  PITWALL_HOME=$MB $H ui offscreen "sidebar $PWD/$OUT/mesh-sidebar.png" >/dev/null
  PITWALL_HOME=$MA $H ui offscreen "macs $PWD/$OUT/mesh-hub.png" >/dev/null

  # 3. The hub restarts: B comes back by itself.
  kill $PA; sleep 1.5
  check "B notices the hub is gone" '[[ $(mb mesh status | q "d[\"macs\"][0][\"online\"]") == False ]]'
  up_a; until_b 'd["macs"][0]["online"]'
  check "B reconnects after the hub restarts" '[[ $(mb mesh status | q "d[\"macs\"][0][\"online\"]") == True ]]'

  # 4. Without Bonjour, B finds the restarted hub through the bot's menu button.
  kill $PB; sleep 1; up_b PITWALL_MESH_NO_LAN=1; until_b 'd["macs"] and d["macs"][0]["online"]'
  local OLD=$(mb mesh status | q 'd["peers"][0]["hubURL"]')
  kill $PA; sleep 1.5; up_a; until_b 'd["macs"][0]["online"] and d["peers"][0]["hubURL"] != "'$OLD'"' 60
  check "B rediscovers the hub's new address via the bot" '[[ $(mb mesh status | q "d[\"macs\"][0][\"online\"] and d[\"macs\"][0][\"via\"] == \"tunnel\"") == True ]]'
  check "B read the hub's address from the bot's menu button" 'curl -s http://127.0.0.1:$TG/_log | grep -q getChatMenuButton'

  # 5. Removing: both forget each other.
  local BID=$(mb mesh status | q 'd["id"]')
  ma mesh drop $BID >/dev/null; until_b 'd["role"] == "alone"' 10
  check "removed on both sides" '[[ $(mb mesh status | q "d[\"role\"]") == alone && $(ma mesh status | q "d[\"role\"]") == alone ]]'
  check "B says who removed it" 'mb mesh status | q "d[\"hubStatus\"]" | grep -q "Removed by Hub Mac"'

  # 6. PIN on the same network: a wrong code is refused, the right one pairs.
  kill $PB; sleep 1; up_b; sleep 4
  mb mesh join >/dev/null; ma mesh add >/dev/null
  until_a 'any(x["id"]=="'$BID'" for x in d["nearby"])' 30
  check "A sees B offering to join" '[[ $(ma mesh status | q "any(x[\"id\"]==\"$BID\" for x in d[\"nearby\"])") == True ]]'
  CODE=$(mb mesh status | q 'd["offer"]["code"]')
  ma mesh pin $BID $(printf "%06d" $(( (10#$CODE + 1) % 1000000 ))) >/dev/null; sleep 3
  check "a wrong code is refused" 'ma mesh status | q "d[\"pairing\"]" | grep -q "Wrong code" && [[ $(mb mesh status | q "len(d[\"peers\"])") == 0 ]]'
  ma mesh pin $BID $CODE >/dev/null; until_b 'd["role"] == "satellite"' 20
  check "the right code pairs" '[[ $(mb mesh status | q "d[\"role\"]") == satellite ]]'
  PITWALL_HOME=$MB $H ui offscreen "macs $PWD/$OUT/mesh-satellite.png" >/dev/null

  kill $PA $PB 2>/dev/null; kill $TGPID 2>/dev/null
  defaults delete dev.pitwall.app.isolated miniApp 2>/dev/null
  unset PITWALL_MESH_RING PITWALL_TELEGRAM_API PITWALL_MINIAPP_DIR
  sleep 1
  for h in $MA $MB; do [[ -S $h/run/daemon.sock ]] && echo '{"op":"shutdown"}' | nc -U $h/run/daemon.sock >/dev/null 2>&1; done
}

scenario_remote() {
  echo "remote: MCP for agents elsewhere (Codex on Windows) at /mcp with a token per client"
  q() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
  reset; start_app
  local J=$($H remote add "Codex test" see) TOK ID PORT U
  TOK=$(print -r -- $J | q 'd["token"]'); ID=$(print -r -- $J | q 'd["id"]')
  local n=0; until [[ -s $PITWALL_HOME/run/miniapp.json ]] || (( ++n > 20 )); do sleep 0.25; done
  PORT=$(python3 -c "import json; print(json.load(open('$PITWALL_HOME/run/miniapp.json'))['port'])"); U=http://127.0.0.1:$PORT/mcp
  rpc() { curl -s -m 20 -X POST $U -H "Authorization: Bearer ${2:-$TOK}" -d "$1"; }
  call() { rpc '{"jsonrpc":"2.0","id":"c'$RANDOM'","method":"tools/call","params":{"name":"'$1'","arguments":'$2'}}'; }
  tools() { rpc '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | q '",".join(t["name"] for t in d["result"]["tools"])'; }
  check "a wrong token gets 401" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST $U -H "Authorization: Bearer pw_nope" -d "{}") == 401 ]]'
  check "initialize answers with the client's id" '[[ $(rpc "{\"jsonrpc\":\"2.0\",\"id\":\"init-1\",\"method\":\"initialize\",\"params\":{}}" | q "d[\"id\"]") == init-1 ]]'
  check "a notification gets 202" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST $U -H "Authorization: Bearer $TOK" -d "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}") == 202 ]]'
  check "See only lists the read tools" '[[ $(tools) == list_tiles,list_boards,search_terminals,read_tile ]]'
  check "See can't call send_message" 'call send_message "{\"tile_id\":\"x\",\"text\":\"x\"}" | grep -q "unknown tool"'
  # The app checks the level too, whatever the helper believes.
  check "the app refuses what the level doesn't allow" 'print -r -- "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"start_agent\",\"arguments\":{\"task\":\"x\"}}}" | env -u PITWALL_TILE_ID PITWALL_REMOTE_CLIENT=$ID PITWALL_REMOTE_LEVEL=full $H mcp | grep -q "isn.t allowed"'
  $H remote level $ID full >/dev/null; sleep 0.5
  check "Full adds start_agent and messaging" '[[ $(tools) == *start_agent* && $(tools) == *send_message* ]]'
  local T=$($H tile new --cwd $PWD --title "Agent") T2=$($H tile new --cwd $PWD --title "Other")
  sleep 1
  print -r -- '{"session_id":"s1","hook_event_name":"UserPromptSubmit","prompt":"hi"}' | PITWALL_TILE_ID=$T $H hook UserPromptSubmit
  print -r -- '{"session_id":"s1","hook_event_name":"Stop"}' | PITWALL_TILE_ID=$T $H hook Stop; sleep 0.5
  check "remote → wall agent is delivered" 'call send_message "{\"tile_id\":\"$T\",\"text\":\"echo remote-ping\"}" | grep -q delivered'
  sleep 1
  check "the agent sees who sent it" '$H tile read $T | grep -q "Codex test (remote agent)"'
  reply() { print -r -- '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send_message","arguments":{"tile_id":"'$ID'","text":"'$2'"}}}' | PITWALL_TILE_ID=$1 $H mcp; }
  check "an agent it messaged can reply" 'reply $T remote-pong | grep -q delivered'
  check "other tiles can't message it" 'reply $T2 spam | grep -q "hasn.t messaged you"'
  check "read_messages returns the reply" 'call read_messages "{}" | grep -q remote-pong'
  check "start_agent refuses an unknown board" 'call start_agent "{\"task\":\"x\",\"board\":\"nope\"}" | grep -q "no board named nope"'
  $H remote add "Keeps the server up" see >/dev/null; $H remote drop $ID >/dev/null
  check "a removed client's token stops working" '[[ $(curl -s -o /dev/null -w "%{http_code}" -X POST $U -H "Authorization: Bearer $TOK" -d "{}") == 401 ]]'
  $H remote drop $($H remote list | q 'd[0]["id"]') >/dev/null; sleep 1
  check "with no clients and no Mini App, nothing listens" '[[ $(curl -s -o /dev/null -w "%{http_code}" -m 3 -X POST $U -d "{}") == 000 ]]'
  stop_app
}

if (( $# )); then scenarios=("$@"); else scenarios=(restore zoom status background fullscreen approvals handoff watch boardtools frames bgoutput portal workspace composer annotate drafts mentions subagents split harness longchat archive away miniapp phone aws tabs mesh remote); fi
for s in $scenarios; do scenario_$s; done
reset
echo; [[ $FAILED == 0 ]] && echo "All UI scenarios passed. Screenshots: $OUT/" || { echo "Some UI scenarios FAILED. See $OUT/"; exit 1; }
