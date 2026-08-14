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
export XrdSecDEBUG=1
echo "xrdcp $TCPstreamOpts -f $src xroot://xrootd@shire.astro.washington.edu:1095/${dst}" > "/var/log/xrootd/xrdcp-tpc_$$.log"
xrdcp $TCPstreamOpts -f "$src" "xroot://xrootd@shire.astro.washington.edu:1095/${dst}" >> "/var/log/xrootd/xrdcp-tpc_$$.log" 2>&1
