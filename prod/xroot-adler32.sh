#!/bin/sh

#echo $@ > /var/log/xrootd/xroot-adler32.log
file="$1"

gfal-sum "xroot://xrootd@shire.astro.washington.edu:1095/$file" adler32 | cut -d ' ' -f2
