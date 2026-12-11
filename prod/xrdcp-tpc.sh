#!/bin/sh
set -- `getopt S: -S 1 $*`
while [ $# -gt 0 ]
do
  case $1 in
  -S)
      ((nstreams=$2-1))
      [ $nstreams -ge 1 ] && TCPstreamOpts="-S $nstreams"
      shift 2
      ;;
  --)
      shift
      break
      ;;
  esac
done

src="$1"
dst="$2"

# Per-copy debug logs are off (issue #13): they wrote one
# /var/log/xrootd/xrdcp-tpc_<pid>.log per transfer, logrotate never
# cleaned them up, and nobody read them.
#
# To turn them back on while debugging a TPC problem, uncomment the three
# lines below and comment out the plain xrdcp line after them, then
# redeploy. Remove the files again when done:
#   find /var/log/xrootd -maxdepth 1 -name 'xrdcp-tpc_*.log' -delete
#export XrdSecDEBUG=1
#echo "xrdcp $TCPstreamOpts -f $src xroot://xrootd@shire.infiniband:1095/${dst}" > "/var/log/xrootd/xrdcp-tpc_$$.log"
#xrdcp $TCPstreamOpts -f "$src" "xroot://xrootd@shire.infiniband:1095/${dst}" >> "/var/log/xrootd/xrdcp-tpc_$$.log" 2>&1

# Without the log, xrdcp's output goes back to xrootd on the pipe it reads
# from this program; xrootd uses it for the error text of a failed copy.
xrdcp $TCPstreamOpts -f "$src" "xroot://xrootd@shire.infiniband:1095/${dst}"
