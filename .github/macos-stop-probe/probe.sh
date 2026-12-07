#!/usr/bin/env bash
# Fork-only probe helper (pylaterreur/xquic), not meant for upstream: run the
# stop cases of alibaba/xquic#1331 (demo_server) or #1293 (MoQ demo servers)
# on macOS.
#
#   probe.sh setup | boringssl | build | cases | summary

set -o pipefail

SRC="${GITHUB_WORKSPACE:-$(pwd)}"
LOGS="$SRC/logs"
SSL="$SRC/third_party/boringssl"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NCPU="$(sysctl -n hw.ncpu)"
RESULTS="$LOGS/results.txt"
mkdir -p "$LOGS"
export EVENT_NOKQUEUE=1

if [ -f "$SRC/tests/case_test/demo/demo_server_stop_test.py" ]; then
    TARGET=demo
    OLD=1747912db39f34464aead5b7b9fa52173442e530
    GROUP=demo.hq
    CASE_DIR=tests/case_test/demo
    CASE_MOD=demo_server_stop
    SELFTEST=demo_server_stop_test.py
    IDLE=demo_server_stop_idle
    BUSY=demo_server_stop_busy
    SERVERS="demo/demo_server"
    MOQ=()
else
    TARGET=moq
    OLD=e2cb8e48ba8b0e0ea860d5255901c8964bc56bd4
    GROUP=moq.demo
    CASE_DIR=scripts/moq_scripts
    CASE_MOD=moq_stop_test
    SELFTEST=moq_stop_selftest.py
    IDLE=moq_demo_stop
    BUSY=moq_demo_stop_busy
    SERVERS="moq/demo/moq_demo_server moq/demo/moq_demo_audio_server"
    MOQ=(-DXQC_ENABLE_MOQ=1)
fi

FLAGS=(
    -DPLATFORM=mac
    -DCMAKE_BUILD_TYPE=Debug
    -DXQC_ENABLE_TESTING=1
    -DXQC_ENABLE_WEBTRANSPORT=1
    -DXQC_PRINT_SECRET=1
    -DXQC_ENABLE_EVENT_LOG=1
    -DXQC_ENABLE_BBR2=1
    -DXQC_ENABLE_RENO=1
    -DXQC_ENABLE_UNLIMITED=1
    -DXQC_ENABLE_COPA=1
    -DXQC_COMPAT_DUPLICATE=1
    -DXQC_ENABLE_FEC=1
    -DXQC_ENABLE_XOR=1
    -DXQC_ENABLE_RSC=1
    -DXQC_ENABLE_PKM=1
    -DSSL_TYPE=boringssl
    "-DSSL_PATH=$SSL"
    "-DSSL_INC_PATH=$SSL/include"
    "-DSSL_LIB_PATH=$SSL/build/libssl.a;$SSL/build/libcrypto.a"
)


result() {
    echo "$*" | tee -a "$RESULTS"
}


cmd_setup() {
    {
        echo "target=$TARGET old=$OLD head=$(git -C "$SRC" rev-parse HEAD)"
        echo "ImageOS=${ImageOS:-} ImageVersion=${ImageVersion:-}" \
            "RUNNER_ARCH=${RUNNER_ARCH:-}"
        sw_vers
        uname -a
        sysctl -n machdep.cpu.brand_string hw.ncpu hw.memsize
        sysctl kern.ipc.maxsockbuf net.inet.udp.recvspace
        cc --version | head -n 1
        cmake --version | head -n 1
        echo "python3: $(command -v python3) $(python3 --version 2>&1)"
        echo "/usr/bin/python3: $(/usr/bin/python3 --version 2>&1)"
        python3 -c 'import multiprocessing as m; print("start method", m.get_start_method())'
        ls /proc/net/udp 2>&1
    } 2>&1 | tee "$LOGS/env.txt"
    brew install cunit libevent > "$LOGS/brew.log" 2>&1
    local st=$?
    tail -n 5 "$LOGS/brew.log"
    brew list --versions cunit libevent 2>&1 | tee -a "$LOGS/env.txt"
    return "$st"
}


cmd_boringssl() {
    git clone https://github.com/google/boringssl.git "$SSL" || return 1
    git -C "$SSL" log -1 --format='boringssl %H %cI' | tee -a "$LOGS/env.txt"
    mkdir -p "$SSL/build"
    (
        cd "$SSL/build" \
        && cmake -DBUILD_SHARED_LIBS=0 -DCMAKE_C_FLAGS="-fPIC" \
            -DCMAKE_CXX_FLAGS="-fPIC" .. \
        && make -j"$NCPU" ssl crypto
    ) > "$LOGS/boringssl.log" 2>&1
    local st=$?
    tail -n 5 "$LOGS/boringssl.log"
    return "$st"
}


configure_build() { # source build targets...
    local src=$1 dir=$2
    shift 2
    mkdir -p "$dir"
    (
        cd "$dir" \
        && cmake "${FLAGS[@]}" "${MOQ[@]}" \
            -DCMAKE_PREFIX_PATH="$(brew --prefix)" "$src" \
        && make -j"$NCPU" "$@"
    ) > "$LOGS/build-$(basename "$dir").log" 2>&1
}


cmd_build() {
    local st s

    configure_build "$SRC" "$SRC/build"
    st=$?
    tail -n 5 "$LOGS/build-build.log"
    result "build: status $st"
    (cd "$SRC/build" && openssl req -newkey rsa:2048 -x509 -nodes \
        -keyout server.key -new -out server.crt \
        -subj /CN=test.xquic.com) > "$LOGS/openssl.log" 2>&1
    git -C "$SRC" worktree add -q --detach "$SRC/../unb" HEAD
    sed -i '' 's/^#define XQC_DEMO_SVR_RECV_BATCH 256$/#define XQC_DEMO_SVR_RECV_BATCH 0x7fffffff/' \
        "$SRC/../unb/demo/demo_server.c"
    sed -i '' 's/^#define XQC_RECV_BATCH_MAX 256$/#define XQC_RECV_BATCH_MAX 0x7fffffff/' \
        "$SRC/../unb/moq/demo/xqc_moq_demo_server.c" \
        "$SRC/../unb/moq/demo/xqc_moq_audiodemo_server.c" 2>/dev/null
    git -C "$SRC/../unb" diff | tee "$LOGS/unbounded.diff"
    configure_build "$SRC/../unb" "$SRC/../build-unb" $(for s in $SERVERS; do basename "$s"; done)
    result "unbounded build: status $? $(git -C "$SRC/../unb" diff --stat | tail -1)"
    git -C "$SRC" worktree add -q --detach "$SRC/../old" "$OLD"
    result "old tree: $(git -C "$SRC/../old" log -1 --format='%h %s')"
    return "$st"
}


# run a command in a fresh directory, record exit status and last line
run() { # name cmd...
    local name=$1 st
    shift
    rm -rf "$SRC/../run/$name" && mkdir -p "$SRC/../run/$name"
    (cd "$SRC/../run/$name" && CASE_TEST_PORT=18443 "$@") \
        > "$LOGS/$name.log" 2>&1
    st=$?
    result "$name: exit $st | $(grep -v '^[[:space:]]*$' "$LOGS/$name.log" | tail -n 1)"
}


runner() { # name tree cases-args...
    local name=$1 tree=$2
    shift 2
    (cd "$tree" && XQC_BUILD_DIR="$SRC/build" bash scripts/case_test.sh \
        --execute "$@") > "$LOGS/$name.log" 2>&1
    result "$name: exit $? | $(grep -c '>>>>>>>> pass:1$' "$LOGS/$name.log") pass:1, $(grep -c '>>>>>>>> pass:0$' "$LOGS/$name.log") pass:0"
    grep -E '>>>>>>>> pass:' "$LOGS/$name.log" | tee -a "$RESULTS"
}


cmd_cases() {
    local b="$SRC/build" s i py
    local case_py="$SRC/$CASE_DIR/$CASE_MOD.py"

    runner group-new "$SRC" --group "$GROUP"
    for f in "$b"/case_test_parallel/*/*/case-output-*stop*.log; do
        [ -f "$f" ] && { echo "== $f"; cat "$f"; } >> "$LOGS/group-new-outputs.log"
    done
    grep -h -E 'exit status 0|Error|FAILED|OK$|Ran ' "$LOGS/group-new-outputs.log" \
        | tee -a "$RESULTS"

    # the review's sleeping flood processes: the old case passes, the new fails
    run old-sleeping python3 "$HERE/sleeping_driver.py" "$SRC/../old/$CASE_DIR" \
        "$CASE_MOD" "$b" busy
    run new-sleeping python3 "$HERE/sleeping_driver.py" "$SRC/$CASE_DIR" \
        "$CASE_MOD" "$b" busy
    run new-selftest python3 -B "$SRC/$CASE_DIR/$SELFTEST" "$b"

    # the review's CASE_TEST_SERVER_BIN=/usr/bin/false through the runner
    CASE_TEST_SERVER_BIN=/usr/bin/false runner override-false-old "$SRC/../old" --case "$IDLE"
    CASE_TEST_SERVER_BIN=/usr/bin/false runner override-false-new "$SRC" --case "$IDLE"

    # before/after: the unbounded servers as CASE_TEST_SERVER_BIN
    for s in $SERVERS; do
        CASE_TEST_SERVER_BIN="$SRC/../build-unb/$s" runner "unbounded-$(basename "$s")-idle" "$SRC" --case "$IDLE"
        CASE_TEST_SERVER_BIN="$SRC/../build-unb/$s" runner "unbounded-$(basename "$s")-busy" "$SRC" --case "$BUSY"
        for i in 1 2 3; do
            run "unbounded-$(basename "$s")-direct-$i" env \
                CASE_TEST_SERVER_BIN="$SRC/../build-unb/$s" python3 "$case_py" "$b" busy
        done
    done

    # stability of the bounded servers' busy stops
    for i in $(seq 1 20); do
        run "bounded-busy-$i" python3 "$case_py" "$b" busy
    done
    grep -h 'busy: exit status 0' "$LOGS"/bounded-busy-*.log \
        | awk '{print $5}' | sort -n \
        | awk '{a[NR]=$1} END {print "bounded busy stops:", NR, "ms min", a[1], "median", a[int((NR+1)/2)], "max", a[NR]}' \
        | tee -a "$RESULTS"

    # the system Python of macOS (Xcode command line tools)
    py=/usr/bin/python3
    run sys-python-busy "$py" "$case_py" "$b" busy
    run sys-python-selftest "$py" -B "$SRC/$CASE_DIR/$SELFTEST" "$b"
    run sys-python-old-sleeping "$py" "$HERE/sleeping_driver.py" "$SRC/../old/$CASE_DIR" \
        "$CASE_MOD" "$b" busy
    return 0
}


cmd_summary() {
    {
        echo "### $(sw_vers -productName) $(sw_vers -productVersion)" \
            "$(uname -m), image ${ImageOS:-} ${ImageVersion:-}, target $TARGET"
        echo '```'
        cat "$RESULTS"
        echo '```'
    } >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    cat "$RESULTS"
}


sub="$1"
shift
case "$sub" in
    setup) cmd_setup ;;
    boringssl) cmd_boringssl ;;
    build) cmd_build ;;
    cases) cmd_cases ;;
    summary) cmd_summary ;;
    *) echo "unknown subcommand: $sub" >&2; exit 2 ;;
esac
