#!/bin/sh
#
# Capture from every CAMSS source (sensors, TPGs), in its modes and through
# every route discovered from the media graph (csiphy -> csid -> vfe
# rdi/pix ...), without any board specific configuration. See lib/camss.sh.
#
# By default every mode is tested on the first route, and one mode
# (ROUTE_MODE) on every route; -a tests all routes in all modes. Sources
# with a test pattern in their config (configs/sensors/) use it, and frames
# are checked against the reference digests.
#
# Each (route, mode) is run as a tools/camss-capture.sh pipeline named
# <source>-<route>-<mode>, with its results.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "${SCRIPT_DIR}/../../lib/common.sh"
. "${SCRIPT_DIR}/../../lib/camss.sh"

usage()
{
	cat <<EOF2
Usage: $0 [options]

  -m DRIVER   Media device driver. Default: ${DRIVER}
  -s REGEX    Only test sources whose entity name matches REGEX.
  -r REGEX    Only test routes whose name matches REGEX (e.g. 'csid1').
  -f REGEX    Only test modes matching REGEX (e.g. 'SRGGB10.*/1640x1232').
  -a          Test all routes in all modes.
  -l          List the pipelines and exit.
  -n FRAMES   Frames to capture per pipeline (camss-capture -n).
  -T TOOL     Capture tool (camss-capture -T).
  -t SECS     Timeout per capture (camss-capture -t).
  -i BOOL     Save a sample image per pipeline (camss-capture -i).
  -o DIR      Output directory. Default: output/camss-pipeline
  -v          Verbose.
  -h          Show this help.
EOF2
	exit "${1:-0}"
}

while getopts "m:s:r:f:aln:T:t:i:o:vh" opt; do
	case "$opt" in
	m) DRIVER=$OPTARG ;;
	s) SENSOR_FILTER=$OPTARG ;;
	r) ROUTE_FILTER=$OPTARG ;;
	f) MODE_FILTER=$OPTARG ;;
	a) MATRIX=all ;;
	l) LIST=1 ;;
	n | T | t | i) CAPTURE_ARGS="${CAPTURE_ARGS} -${opt} ${OPTARG}" ;;
	o) OUTPUT_DIR=$OPTARG ;;
	v) VERBOSE=1 ;;
	h) usage 0 ;;
	*) usage 1 ;;
	esac
done

camss_run camss-pipeline
