#!/bin/sh
# Called by xrootd (xrootd.chksum in xrootd-rohan.cfg) with the path of a file
# on the backend. Prints that file's adler32 checksum, as hex, on stdout.
#
# The backend computes the checksum; we only ask for it. xrdfs's
# "query checksum" prints "adler32 <hex>", so cut keeps the second field.
# This used to be gfal-sum, which makes the same XrdCl checksum query, but
# gfal2 can no longer be installed next to OSG's xrootd 5 (issue #16).

#echo $@ > /var/log/xrootd/xroot-adler32.log
file="$1"

# Exit non-zero if the query fails, so xrootd reports an error rather than an
# empty checksum.
answer=$(xrdfs xroot://xrootd@shire.infiniband:1095 query checksum "$file") || exit 1
echo "$answer" | cut -d ' ' -f2
