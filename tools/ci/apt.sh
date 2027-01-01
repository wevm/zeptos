#!/bin/sh
# tools/ci/apt.sh PACKAGE... - install packages of the lists in /etc/apt on a runner. As in wevm/zembed at 3529baf4.
#
# A mirror that stalls took a whole job: one update hung for 583 s, and one download of 37 MB took 285 s.
# Each transfer stops after a time and starts again up to three times, and the packages that
# arrived stay. The install itself runs once, since a stopped one leaves half a package.
set -eu
transfer() {
  for limit in 60 90 150; do
    sudo timeout -k 5 "$limit" apt-get -q -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 "$@" && return 0
    echo "apt: no end within $limit s, or a failure: $1" >&2
  done
  return 1
}
transfer update
transfer install -y --no-install-recommends --download-only "$@"
sudo apt-get install -y -q --no-install-recommends "$@"
