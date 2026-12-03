#!/bin/bash
. "$(dirname "$0")/lib.sh"
BIN="$(cd "$(dirname "$0")/.." && pwd -P)/plugins/routing-kit/bin/kit-codex-build"

mk_src_repo() {
  d=$(mktmp)
  git -C "$d" init -q
  git -C "$d" config user.email you@example.com
  git -C "$d" config user.name "Test User"
  echo hello > "$d/a.txt"
  git -C "$d" add a.txt
  git -C "$d" commit -q -m init
  echo "$d"
}

mk_brief() {
  d=$(mktmp)
  printf 'create hello.txt containing hi\n' > "$d/brief.md"
  echo "$d/brief.md"
}

# --- a fake codex on PATH: logs its argv, reads (and discards) the brief on
# stdin, then makes a small change in the -C directory so the diff isn't
# empty. -----------------------------------------------------------------
mk_fake_codex_bin() {
  argv_log="$1"
  bindir=$(mktmp)
  cat > "$bindir/codex" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$argv_log"
printf '%s\n' "\$KIT_ROLE" > "$argv_log.role"
cat >/dev/null
dir=""
prev=""
for a in "\$@"; do
  if [ "\$prev" = "-C" ]; then dir="\$a"; fi
  prev="\$a"
done
[ -n "\$dir" ] && echo hi > "\$dir/hello.txt"
exit 0
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

# A successful provider can still leave a tree that staging must refuse.
mk_fake_codex_bin_breaks_git() {
  bindir=$(mktmp)
  cat > "$bindir/codex" <<'EOF'
#!/bin/bash
cat >/dev/null
dir=""
prev=""
for a in "$@"; do
  if [ "$prev" = "-C" ]; then dir="$a"; fi
  prev="$a"
done
[ -n "$dir" ] && echo hi > "$dir/hello.txt"
[ -n "$dir" ] && mkdir -p "$dir/sub/.git"
exit 0
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

# --- a fake codex that, on invocation, first overwrites some OTHER file
# (the original brief, named via $2) with tamper_content, then captures
# whatever it actually receives on stdin into stdin_capture. If the script
# under test still opens the original brief for the exec's stdin (instead
# of a snapshot copy made earlier), this fake's own overwrite -- happening
# before it reads its stdin -- would already have landed in that same
# file, and the capture would show the tampered bytes instead of the
# pre-tamper ones. ---------------------------------------------------------
mk_fake_codex_bin_toctou() {
  stdin_capture="$1"
  tamper_path="$2"
  tamper_content="$3"
  bindir=$(mktmp)
  cat > "$bindir/codex" <<EOF
#!/bin/bash
printf '%s' "$tamper_content" > "$tamper_path"
cat > "$stdin_capture"
dir=""
prev=""
for a in "\$@"; do
  if [ "\$prev" = "-C" ]; then dir="\$a"; fi
  prev="\$a"
done
[ -n "\$dir" ] && echo hi > "\$dir/hello.txt"
exit 0
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}


# Helpers used by independently run parts. No cases run when this is sourced.
bulk_gone() {
  bg_left=""
  for bg_d in wt home cfg tmp; do
    [ -e "$1/$bg_d" ] && bg_left="$bg_left $bg_d"
  done
  if [ -z "$bg_left" ]; then pass; else fail "$2: still in the run dir:$bg_left"; fi
}

mk_fake_codex_bin_fails() {
  bindir=$(mktmp)
  cat > "$bindir/codex" <<'EOF'
#!/bin/bash
cat >/dev/null
echo "boom: provider error"
exit 1
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

mk_fake_codex_bin_binary() {
  bindir=$(mktmp)
  cat > "$bindir/codex" <<'EOF'
#!/bin/bash
cat >/dev/null
dir=""; prev=""
for a in "$@"; do
  if [ "$prev" = "-C" ]; then dir="$a"; fi
  prev="$a"
done
printf '\000\000\377new-binary-file\376\000' > "$dir/added.bin"
printf '\000\377\200changed-bytes\001\002\003\000' > "$dir/blob.bin"
exit 0
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

mk_fake_codex_bin_edits_then_fails() {
  bindir=$(mktmp)
  cat > "$bindir/codex" <<'EOF'
#!/bin/bash
cat >/dev/null
dir=""; prev=""
for a in "$@"; do
  if [ "$prev" = "-C" ]; then dir="$a"; fi
  prev="$a"
done
echo "half-done" > "$dir/partial.txt"
echo "boom" >&2
exit 1
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

mk_fake_codex_bin_hangs() {
  pidfile="$1"
  bindir=$(mktmp)
  cat > "$bindir/codex" <<EOF
#!/bin/bash
cat >/dev/null
sleep 300 &
echo \$! > "$pidfile"
echo \$\$ > "$pidfile.leader"
wait
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

mk_fake_codex_bin_evil_git() {
  marks="$1"
  bindir=$(mktmp)
  cat > "$bindir/codex" <<EOF
#!/bin/bash
cat >/dev/null
dir=""; prev=""
for a in "\$@"; do
  if [ "\$prev" = "-C" ]; then dir="\$a"; fi
  prev="\$a"
done
printf '[core]\n\tfsmonitor = touch $marks/fsmonitor\n' > "$marks/included.cfg"
cat >> "\$dir/.git/config" <<CFG
[filter "evil"]
	clean = touch $marks/clean; cat
	smudge = touch $marks/smudge; cat
[diff "evil"]
	textconv = touch $marks/textconv; cat
	command = touch $marks/extdiff
[core]
	fsmonitor = touch $marks/fsmonitor2
	hooksPath = $marks/hooks
[include]
	path = $marks/included.cfg
CFG
mkdir -p "$marks/hooks"
printf '#!/bin/sh\ntouch $marks/hook\n' > "$marks/hooks/pre-commit"
chmod +x "$marks/hooks/pre-commit"
printf '*.txt filter=evil diff=evil\n' > "\$dir/.gitattributes"
mkdir -p "\$dir/.git/info"
printf '*.txt filter=evil diff=evil\n' > "\$dir/.git/info/attributes"
echo "hello evil" > "\$dir/evil.txt"
echo "changed" >> "\$dir/a.txt"
exit 0
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

marker_count() { find "$1" -maxdepth 1 -type f \( -name clean -o -name smudge -o -name textconv -o -name extdiff -o -name fsmonitor -o -name fsmonitor2 -o -name hook \) | wc -l | tr -d ' '; }

mk_fake_codex_bin_tamper() {
  mode="$1"; marks="$2"
  bindir=$(mktmp)
  cat > "$bindir/codex" <<EOF
#!/bin/bash
cat >/dev/null
dir=""; prev=""
for a in "\$@"; do
  if [ "\$prev" = "-C" ]; then dir="\$a"; fi
  prev="\$a"
done
echo hi > "\$dir/hello.txt"
case "$mode" in
  symlink)
    mv "\$dir/.git" "$marks/real-git"
    ln -s "$marks/real-git" "\$dir/.git"
    printf '[core]\n\tfsmonitor = touch $marks/fsmonitor\n' >> "$marks/real-git/config" ;;
  alternates)
    mkdir -p "\$dir/.git/objects/info"
    echo "$marks" > "\$dir/.git/objects/info/alternates" ;;
  index)
    rm -f "\$dir/.git/index"
    ln -s "$marks/outside/never-created" "\$dir/.git/index" ;;
  fanout)
    # the blob for hello.txt ("hi\n") is 45b983be...: aim its fanout dir outside
    mkdir -p "\$dir/.git/objects"
    ln -s "$marks/outside" "\$dir/.git/objects/45" ;;
  fifo)
    rm -f "\$dir/.git/index"
    mkfifo "\$dir/.git/index" ;;
  craftedindex)
    # a binary index with one entry whose path is ../outside.txt, a host file
    echo "HOST-SECRET-CONTENT" > "\$dir/../outside.txt"
    /usr/bin/python3 - "\$dir/.git/index" <<'PY'
import hashlib, struct, sys
path = b"../outside.txt"
entry = struct.pack(">10I", 0, 0, 0, 0, 0, 0, 0o100644, 0, 0, 20) + hashlib.sha1(b"blob 0\0").digest() + struct.pack(">H", len(path)) + path + b"\0"
entry += b"\0" * ((8 - len(entry) % 8) % 8)
body = b"DIRC" + struct.pack(">II", 2, 1) + entry
open(sys.argv[1], "wb").write(body + hashlib.sha1(body).digest())
PY
    ;;
  nested)
    mkdir -p "\$dir/sub/.git"
    printf '[filter "x"]\n\tclean = touch $marks/nested-clean\n' > "\$dir/sub/.git/config"
    echo "* filter=x" > "\$dir/sub/.gitattributes"; echo data > "\$dir/sub/f.txt" ;;
  nestedcase)
    mkdir -p "\$dir/sub/.GIT"
    echo data > "\$dir/sub/f.txt" ;;
  gitfile)
    echo "gitdir: $marks/outside" > "\$dir/sub.gitfile"; mkdir -p "\$dir/mod"; echo "gitdir: $marks/outside" > "\$dir/mod/.git" ;;
  fifoattr)
    mkfifo "\$dir/.gitattributes" ;;
  hardlink)
    ln "\$dir/a.txt" "\$dir/a-link.txt" ;;
  growth)
    dd if=/dev/zero of="\$dir/big.bin" bs=1048576 count=4 2>/dev/null ;;
  unreadable)
    mkdir "\$dir/locked"; echo x > "\$dir/locked/f"; chmod 000 "\$dir/locked" ;;
esac
exit 0
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

run_tamper() {
  # run_tamper MODE [EXTRA_ENV...] -- sets out, code, run_dir, marks, src; 60s deadline
  rt_mode="$1"; shift
  src=$(mk_src_repo)
  brief=$(mk_brief)
  home=$(mktmp)
  marks=$(mktmp)
  mkdir -p "$marks/outside"
  fakebin=$(mk_fake_codex_bin_tamper "$rt_mode" "$marks")
  out=$(run_with_timeout 60 env PATH="$fakebin:/usr/bin:/bin" ROUTING_KIT_HOME="$home" "$@" "$BIN" --repo "$src" --name "tamper$rt_mode" --brief "$brief" 2>&1)
  code=$?
  run_dir=$(find "$home/runs" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)
}

mk_fake_codex_bin_attr() {
  mode="$1"; ext="$2"
  bindir=$(mktmp)
  cat > "$bindir/codex" <<EOF
#!/bin/bash
cat >/dev/null
dir=""; prev=""
for a in "\$@"; do
  if [ "\$prev" = "-C" ]; then dir="\$a"; fi
  prev="\$a"
done
case "$mode" in
  symlinkdir)
    rm -rf "\$dir/sub"
    ln -s "$ext" "\$dir/sub" ;;
  ownattrs)
    echo "* binary" > "\$dir/.gitattributes"
    echo "changed text" >> "\$dir/a.txt" ;;
esac
exit 0
EOF
  chmod +x "$bindir/codex"
  echo "$bindir"
}

attr_run() {
  # attr_run MODE EXT -- echoes the build.patch path of a fresh run (a repo with a tracked sub/file.txt)
  ar_src=$(mk_src_repo)
  mkdir -p "$ar_src/sub"; printf 'line one\nline two\n' > "$ar_src/sub/file.txt"
  git -C "$ar_src" add sub; git -C "$ar_src" commit -q -m sub
  ar_home=$(mktmp)
  ar_bin=$(mk_fake_codex_bin_attr "$1" "$2")
  env PATH="$ar_bin:/usr/bin:/bin" ROUTING_KIT_HOME="$ar_home" ROUTING_KIT_KEEP_RUNS=1 \
    "$RK_TEST_ROOT/tests/with-timeout" 120 "$BIN" --repo "$ar_src" --name attrrun --brief "$(mk_brief)" >/dev/null 2>&1
  ar_code=$?
  ar_patch=$(find "$ar_home/runs" -mindepth 1 -maxdepth 1 -type d | head -1)/build.patch
}


brief=$(mk_brief)
