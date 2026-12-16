#!/bin/bash
# Offline microVM job. Stage the test tree and reviewed binaries as described
# in tests/compat/lib/README.md. Nothing is installed on the host.
set -euo pipefail
mount -o ro /dev/disk/by-label/CERALIVE_TEST /mnt
mkdir -m 700 /run/bond-bin
for name in srt_server srtla_rec srtla_send tcpdump curl ffmpeg; do
    libs=/mnt/native
    if [[ $name == srt_server ]]; then libs=/mnt/server:$libs; fi
    printf '#!/bin/bash\nexec /mnt/native/ld-linux-x86-64.so.2 --library-path %s /mnt/native/%s "$@"\n' \
        "$libs" "$name" > "/run/bond-bin/$name"
    chmod 700 "/run/bond-bin/$name"
done
export PATH="/run/bond-bin:$PATH" LC_ALL=C
ulimit -c 0
cd /tmp
sha256sum /mnt/native/{srt_server,srtla_rec,srtla_send,ffmpeg,tcpdump,curl} /mnt/server/libsrt.so.1.5
unshare --mount --pid --net --fork --mount-proc --kill-child \
    python3 -Bu /mnt/lib/dualstack_netns.py /tmp/matrix
