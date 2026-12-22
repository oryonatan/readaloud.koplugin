#!/bin/sh
# Get speech from the voice service into the cache, in the background.
#
#   fetch.sh one  CURLCONF BODY OUT     one sentence; BODY is a file
#   fetch.sh list CURLCONF LIST         a whole book, two requests at a time
#
# CURLCONF holds the address and headers, so no key shows in the process list.
# OUT appears only when whole; on failure OUT.err says why:
#   "<curl exit code> <HTTP status> <start of the answer>"
# LIST has lines "OUT<tab>JSON body".  Beside it: LIST.progress
#   "<done> <total> <failed> <state> <words fetched>"   running, done, stopped or offline
# and LIST.pid while running.  LIST.stop stops it.
#
# With READALOUD_PACK (the folder of the plugin) and READALOUD_OPUS (the
# library) set, clips are kept packed:
# X.wav becomes X.opus.  Runs in KOReader's folder, which has luajit.
#
# With READALOUD_BATCH (a second CURLCONF) set, "list" asks for many sentences
# in one request, which is much less work for the Kindle.  Only the server
# that comes with the plugin knows this; with others it goes one by one.

# whole FILE: a WAV of the length its header gives (or streamed, without one).
whole() {
    [ "$(head -c 4 "$1" 2>/dev/null)" = "RIFF" ] || return 1
    riff=$(od -An -tu4 -j4 -N4 "$1" 2>/dev/null | tr -d ' ')
    size=$(wc -c < "$1" | tr -d ' ')
    case "$riff" in ''|0|*[!0-9]*) [ "$size" -gt 100 ]; return ;; esac
    [ "$riff" -ge 2147483647 ] 2>/dev/null && { [ "$size" -gt 100 ]; return; }
    [ ${#riff} -ge 10 ] && [ "$riff" != "$((riff + 0))" ] && { [ "$size" -gt 100 ]; return; }
    [ "$size" -ge $((riff + 8)) ] && [ "$size" -gt 100 ]
}

# pack FILE OUT: keep FILE as OUT, packed if wanted and possible.
pack() {
    if [ -n "$READALOUD_PACK" ] && LD_LIBRARY_PATH=libs:$LD_LIBRARY_PATH ./luajit \
            "$READALOUD_PACK/bin/pack.lua" "$READALOUD_PACK" "$READALOUD_OPUS" "$1" "$1.p" 2>/dev/null; then
        mv -f "$1.p" "${2%.wav}.opus" && rm -f "$1"
    else
        rm -f "$1.p"
        [ "$1" = "$2" ] || mv -f "$1" "$2"
    fi
}

# get CONF BODYFILE OUT
get() {
    part="$3.part$$"
    [ -d "${3%/*}" ] || mkdir -p "${3%/*}"
    code=$(curl -sS -K "$1" --data-binary "@$2" -o "$part" -w '%{http_code}' 2>/dev/null)
    rc=$?
    if [ "$rc" = 0 ] && [ "$code" = 200 ] && whole "$part"; then
        pack "$part" "$3" && rm -f "$3.err" && return 0
    fi
    echo "$rc ${code:-0} $(head -c 200 "$part" 2>/dev/null | tr '\n' ' ')" > "$part.e"
    mv -f "$part.e" "$3.err"
    rm -f "$part"
    return 1
}

if [ "$1" = one ]; then
    get "$2" "$3" "$4"
    rc=$?
    rm -f "$3"
    exit $rc
fi

[ "$1" = list ] || exit 2
conf="$2"; list="$3"; tmp="/tmp/readaloud-book.$$"; tab=$(printf '\t')
echo $$ > "$list.pid"
rm -f "$list.stop"
total=$(wc -l < "$list" | tr -d ' ')
n=0; failed=0; streak=0; words=0; state=running
batch="$READALOUD_BATCH"
size=1; most=1
if [ -n "$batch" ]; then
    size=4; most=32
    [ -n "$READALOUD_PACK" ] || most=8 # WAV files are large, /tmp is memory
fi

report() { echo "$n $total $failed $state $words" > "$list.progress.tmp" && mv -f "$list.progress.tmp" "$list.progress"; }

# one_by_one SLOT: get the sentences in $tmp.SLOT; leaves how many failed.
one_by_one() {
    bad=0
    while IFS="$tab" read -r o b; do
        printf '%s' "$b" > "$tmp.$1.body"
        get "$conf" "$tmp.$1.body" "$o" || bad=$((bad + 1))
        rm -f "$o.err"
    done < "$tmp.$1"
    echo $bad > "$tmp.$1.bad"
}

# together SLOT: the same in one request, answered with a tar of 0.opus,
# 1.opus ... or .wav.  Leaves $tmp.SLOT.no if the service does not do this.
together() {
    echo 0 > "$tmp.$1.bad"
    [ -s "$tmp.$1" ] || return
    { printf '['; cut -f2- "$tmp.$1" | tr '\n' ',' | sed 's/,$//'; printf ']'; } > "$tmp.$1.body"
    dir="$tmp.$1.d"
    for try in 1 2; do
        code=$(curl -sS -K "$batch" --data-binary "@$tmp.$1.body" -o "$tmp.$1.tar" -w '%{http_code}' 2>/dev/null)
        rc=$?
        [ "$rc" = 0 ] && break
        [ $try = 1 ] && sleep 2
    done
    case "$rc $code" in
        "0 200") ;;
        "0 "[45]*) : > "$tmp.$1.no"; return ;;
    esac
    rm -rf "$dir"; mkdir -p "$dir"
    [ "$rc" = 0 ] && tar xf "$tmp.$1.tar" -C "$dir" 2>/dev/null
    rm -f "$tmp.$1.tar"
    bad=0; i=0
    while IFS="$tab" read -r o b; do
        [ -d "${o%/*}" ] || mkdir -p "${o%/*}"
        # First beside its place under another name, so that it is whole when
        # it appears: /tmp is another disk.
        if [ -s "$dir/$i.opus" ]; then
            mv -f "$dir/$i.opus" "$o.p$$" && mv -f "$o.p$$" "${o%.wav}.opus" || bad=$((bad + 1))
        elif whole "$dir/$i.wav"; then
            mv -f "$dir/$i.wav" "$o.part$$" && pack "$o.part$$" "$o" || bad=$((bad + 1))
        else bad=$((bad + 1)); fi
        i=$((i + 1))
    done < "$tmp.$1"
    rm -rf "$dir"
    echo $bad > "$tmp.$1.bad"
}

# Get what is in $tmp.a and $tmp.b: while the answer to one travels here, the
# service already works on the other.
round() {
    t0=$(date +%s)
    if [ -n "$batch" ]; then
        together a & together b & wait
        if [ -f "$tmp.a.no" ] || [ -f "$tmp.b.no" ]; then
            batch=""; size=1; most=1
            [ -f "$tmp.a.no" ] && one_by_one a
            [ -f "$tmp.b.no" ] && one_by_one b
        fi
    else
        one_by_one a & one_by_one b & wait
    fi
    bad=$(($(cat "$tmp.a.bad") + $(cat "$tmp.b.bad")))
    failed=$((failed + bad))
    if [ $bad = $held ]; then streak=$((streak + bad)); else streak=0; fi
    words=$((words + $(cat "$tmp.a" "$tmp.b" | cut -f2- | wc -w)))
    n=$((n + held))
    took=$(($(date +%s) - t0))
    # Large requests save work; rounds of some seconds keep the display and
    # the stop button lively.
    if [ $took -lt 4 ] && [ $size -lt $most ]; then size=$((size * 2))
    elif [ $took -gt 12 ] && [ $size -gt 1 ]; then size=$((size / 2)); fi
    held=0; : > "$tmp.a"; : > "$tmp.b"
    report
}

report
held=0; : > "$tmp.a"; : > "$tmp.b"
while IFS= read -r line; do
    [ -f "$list.stop" ] && { state=stopped; break; }
    out="${line%%$tab*}"
    if [ -s "${out%.wav}.opus" ] || [ -s "$out" ]; then
        # Kept from before packing was turned on: pack it now.
        [ -n "$READALOUD_PACK" ] && [ -s "$out" ] && pack "$out" "$out"
        n=$((n + 1))
        [ $((n % 200)) = 0 ] && report
        continue
    fi
    if [ $held -lt $size ]; then printf '%s\n' "$line" >> "$tmp.a"
    else printf '%s\n' "$line" >> "$tmp.b"; fi
    held=$((held + 1))
    [ $held -lt $((size * 2)) ] && continue
    round
    [ $streak -ge 6 ] && { state=offline; break; }
done < "$list"
[ $held -gt 0 ] && [ "$state" = running ] && round
[ "$state" = running ] && state=done
rm -rf "$tmp".* "$list.pid" "$list.stop"
report
