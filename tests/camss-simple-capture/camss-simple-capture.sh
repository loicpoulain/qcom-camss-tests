#!/bin/sh
#
# Simple capture test: for each CAMSS source (sensor or TPG), capture
# through the default path, i.e. the first route of the media graph (e.g.
# csiphy -> csid0 -> vfe0 rdi0) in one mode (ROUTE_MODE of the source
# config, or its first mode). See lib/camss.sh.
#
# Sensors capture their real image (test pattern disabled, if any, so the
# content check is on real data), TPGs their test pattern. With -p true,
# sensors use their test pattern and frames are checked against the
# reference digests.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "${SCRIPT_DIR}/../../lib/common.sh"
. "${SCRIPT_DIR}/../../lib/camss.sh"

MATRIX=simple
TEST_PATTERN=false

usage()
{
	cat <<EOF2
Usage: $0 [options]

  -m DRIVER   Media device driver. Default: ${DRIVER}
  -s REGEX    Only test sources whose entity name matches REGEX.
  -p BOOL     Use the sensor test pattern and reference digests.
              Default: ${TEST_PATTERN}
  -n FRAMES   Frames to capture (camss-capture -n).
  -T TOOL     Capture tool (camss-capture -T).
  -t SECS     Timeout per capture (camss-capture -t).
  -i BOOL     Save a sample image (camss-capture -i).
  -o DIR      Output directory. Default: output/camss-simple-capture
  -v          Verbose.
  -h          Show this help.
EOF2
	exit "${1:-0}"
}

while getopts "m:s:p:n:T:t:i:o:vh" opt; do
	case "$opt" in
	m) DRIVER=$OPTARG ;;
	s) SENSOR_FILTER=$OPTARG ;;
	p) TEST_PATTERN=$OPTARG ;;
	n | T | t | i) CAPTURE_ARGS="${CAPTURE_ARGS} -${opt} ${OPTARG}" ;;
	o) OUTPUT_DIR=$OPTARG ;;
	v) VERBOSE=1 ;;
	h) usage 0 ;;
	*) usage 1 ;;
	esac
done

is_true "$TEST_PATTERN" || REAL_IMAGE=1

camss_run camss-simple-capture
