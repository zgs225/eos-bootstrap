#!/bin/sh
# pacman XferCommand (installed as /usr/local/bin/pacman-xfer, driven by
# pacman_xfercommand in roles/packages/defaults/main.yml).
#
# Why a wrapper and not a bare `curl` line in pacman.conf:
#
# 1. HTTP/1.1 is forced. Through the TUN proxy chain libalpm's internal libcurl
#    regularly has its HTTP/2 streams reset by the server
#    ("HTTP/2 stream 1 reset by server (error 0x1 PROTOCOL_ERROR)") and stalls
#    310-byte *.sig files past pacman's 10 s low-speed abort, so downloads die
#    with "failed to retrieve some files". Identical transfers over HTTP/1.1
#    never fail, and pacman exposes no HTTP-version knob - so curl does the
#    fetching. (2026-11-30; same failure class as the 2026-10-08 osbeck drop,
#    but mirror independent: switching mirrors does not help, HTTP/1.1 does.)
#
# 2. The expected 404 on *.db.sig is kept quiet. Arch no longer publishes
#    detached database signatures (404 on every mirror, geo.mirror.pkgbuild.com
#    included) and libalpm's own downloader ignores that silently because
#    SigLevel is DatabaseOptional. XferCommand has no such notion, so a bare
#    curl would spray "curl: (22) The requested URL returned error: 404" on
#    every DB sync and make a healthy update look broken. The exit status is
#    still 22, i.e. pacman sees exactly what it sees from its own downloader:
#    an optional file that is not there.
#
# pacman runs this as `/bin/sh -c '<xfercommand> %o %u'`, so $1 is the output
# path and $2 the URL; neither contains spaces.
set -u

out=$1
url=$2

case "$url" in
    *.db.sig) quiet='-s -S' ;;   # expected to 404, do not render a progress bar
    *)        quiet='--progress-bar' ;;
esac

err="${out}.err"
/usr/bin/curl -L -f --http1.1 --retry 3 --retry-delay 2 --connect-timeout 15 \
    $quiet -o "$out" "$url" 2>"$err"
rc=$?

if [ "$rc" -eq 22 ] && [ "$out" != "${out%.db.sig.part}" ]; then
    :   # optional DB signature is not published any more - stay silent
else
    cat "$err" >&2
fi

rm -f "$err"
exit "$rc"
