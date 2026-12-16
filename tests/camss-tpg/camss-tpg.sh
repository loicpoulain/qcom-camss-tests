#!/bin/sh
#
# CAMSS hardware test pattern generator (TPG) test, on platforms with TPGs
# (msm_tpgN entities); skipped otherwise.
#
# For each TPG, captures are run (see lib/camss.sh, tools/camss-capture.sh):
#   - every test pattern, on the first route in ROUTE_MODE,
#   - every TPG format, on the first route at the ROUTE_MODE size,
#   - every size of TPG_SIZES, on the first route in the ROUTE_MODE format,
#   - every route (TPG -> csid -> vfe rdi/pix), in ROUTE_MODE,
# with ROUTE_PATTERN (color bars) unless testing the patterns. Settings
# are in configs/sensors/msm_tpg.conf.
#
# On top of the camss-capture results, the TPG is deterministic, so:
#   - payload patterns with known bytes (PATTERN_BYTES_<pattern> in the
#     config, e.g. 0x55/0xAA) are checked byte exact (<pipeline>_bytes),
#   - <tpg>_routes_consistent: the frame is identical on every RDI route,
#   - <tpg>_patterns_distinct: every pattern gives a different frame,
#   - tpg_instances_consistent: every TPG gives the same frame.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "${SCRIPT_DIR}/../../lib/common.sh"
. "${SCRIPT_DIR}/../../lib/camss.sh"

usage()
{
	cat <<EOF2
Usage: $0 [options]

  -m DRIVER   Media device driver. Default: ${DRIVER}
  -s REGEX    Only test TPGs whose name matches REGEX (e.g. 'msm_tpg0').
  -r REGEX    Only test routes whose name matches REGEX (e.g. 'csid1').
  -l          List the pipelines and exit.
  -n FRAMES   Frames to capture per pipeline (camss-capture -n).
  -T TOOL     Capture tool (camss-capture -T).
  -t SECS     Timeout per capture (camss-capture -t).
  -i BOOL     Save a sample image per pipeline (camss-capture -i).
  -o DIR      Output directory. Default: output/camss-tpg
  -v          Verbose.
  -h          Show this help.
EOF2
	exit "${1:-0}"
}

while getopts "m:s:r:ln:T:t:i:o:vh" opt; do
	case "$opt" in
	m) DRIVER=$OPTARG ;;
	s) SENSOR_FILTER=$OPTARG ;;
	r) ROUTE_FILTER=$OPTARG ;;
	l) LIST=1 ;;
	n | T | t | i) CAPTURE_ARGS="${CAPTURE_ARGS} -${opt} ${OPTARG}" ;;
	o) OUTPUT_DIR=$OPTARG ;;
	v) VERBOSE=1 ;;
	h) usage 0 ;;
	*) usage 1 ;;
	esac
done

CONF="${CAMSS_SENSOR_CONFIGS}/msm_tpg.conf"

# tpg_patterns <media> <tpg>: print "<index> <name>" of the test_pattern
# menu items, except Disabled.
tpg_patterns()
{
	_node=$(media-ctl -d "$1" -e "$2")
	v4l2-ctl -d "$_node" --list-ctrls-menus 2>/dev/null | awk '
		$1 == "test_pattern" { in_menu = 1; next }
		in_menu && /^[ \t]+[0-9]+: / {
			idx = $1
			sub(/:$/, "", idx)
			name = $0
			sub(/^[ \t]+[0-9]+: /, "", name)
			if (name != "Disabled") print idx, name
			next
		}
		in_menu { exit }'
}

# add_pipeline <media> <tpg> <route> <mode> <pattern index> <pattern name>
# Generate the pipeline unless already generated, print its name.
add_pipeline()
{
	_pat=$(sanitize_name "$6")
	_name=$(sanitize_name "${_tname}-$3-${4%%/*}-${4#*/}-${_pat}")
	_file="${GEN_DIR}/${_name}.conf"
	[ -f "$_file" ] && return 0

	gen_pipeline "$2" "$CONF" "${_rdir}/$3.route" "$_name" "$4"
	{
		echo "SENSOR_CTRLS=test_pattern=$5"
		# Reference digests (MD5_<mode>) are for ROUTE_PATTERN only.
		[ "$6" = "$ROUTE_PATTERN" ] || echo 'FRAME_MD5=""'
		# RDI routes only: PIX processes the data.
		_bytes=""
		case "$3" in
		*_rdi*)
			eval "_bytes=\${$(var_name "PATTERN_BYTES_$6"):-}"
			[ -n "$_bytes" ] && echo "FRAME_BYTES='${_bytes}'"
			;;
		esac
	} >>"$_file"
	echo "    ${_name}"
}

# test_tpg <media> <tpg>: generate the pipelines of a TPG.
test_tpg()
{
	_tname=$(sanitize_name "$2")
	info "TPG '$2' on $1"

	_rdir="${GEN_DIR}/routes/${_tname}"
	mkdir -p "$_rdir"
	_routes=$(filter "$(gen_routes "$1" "$2" "$_rdir")" "$ROUTE_FILTER" | sed '/^$/d')
	_first=$(echo "$_routes" | head -n 1)
	echo "$_first" >"${_rdir}/first"
	_patterns=$(tpg_patterns "$1" "$2")
	_codes=$(sensor_modes "$1" "$2" | sed 's|/.*||' | sort -u)

	if [ -z "$_routes" ] || [ -z "$_patterns" ]; then
		warn "${_tname}: no route or no test pattern"
		report_result "${_tname}_pipelines" fail
		return
	fi

	_rcode=${ROUTE_MODE%%/*}
	_rsize=${ROUTE_MODE#*/}
	_rpat=$(echo "$_patterns" | awk -v n="$ROUTE_PATTERN" \
		'{ i = $1; $1 = ""; sub(/^ /, ""); if ($0 == n) { print i; exit } }')
	if [ -z "$_rpat" ]; then
		warn "${_tname}: no '${ROUTE_PATTERN}' test pattern"
		report_result "${_tname}_pipelines" fail
		return
	fi

	_n=$(ls "$GEN_DIR"/*.conf 2>/dev/null | wc -l)

	echo "$_patterns" | while read -r _idx _pname; do
		add_pipeline "$1" "$2" "$_first" "$ROUTE_MODE" "$_idx" "$_pname"
	done
	for _c in $_codes; do
		[ -n "$(mbus_fourcc "$_c")" ] || continue
		add_pipeline "$1" "$2" "$_first" "${_c}/${_rsize}" "$_rpat" "$ROUTE_PATTERN"
	done
	for _sz in $TPG_SIZES; do
		add_pipeline "$1" "$2" "$_first" "${_rcode}/${_sz}" "$_rpat" "$ROUTE_PATTERN"
	done
	for _r in $_routes; do
		add_pipeline "$1" "$2" "$_r" "$ROUTE_MODE" "$_rpat" "$ROUTE_PATTERN"
	done

	_n=$(($(ls "$GEN_DIR"/*.conf | wc -l) - _n))
	info "${_tname}: $(echo "$_patterns" | wc -l) pattern(s)," \
	     "$(echo "$_codes" | wc -w) format(s), $(echo "$_routes" | wc -l) route(s)," \
	     "${_n} pipeline(s)"
	report_result "${_tname}_pipelines" pass "$_n" pipelines
}

# digest <pipeline name>: frame digest logged by camss-capture.
digest()
{
	sed -n 's/^frame digest: //p' "${LOG_DIR}/$1.log" 2>/dev/null | tail -n 1
}

# check <name> <expect: same|distinct> <pipeline names...>: compare the
# digests of the pipelines that were captured.
check()
{
	_cname=$1
	_expect=$2
	shift 2

	_digests=""
	for _p in "$@"; do
		_d=$(digest "$_p")
		[ -n "$_d" ] && _digests="${_digests}${_d} ${_p}
"
	done
	_count=$(echo "$_digests" | grep -c .)
	if [ "$_count" -lt 2 ]; then
		report_result "$_cname" skip
		return
	fi

	_uniq=$(echo "$_digests" | awk 'NF { print $1 }' | sort -u | wc -l)
	if { [ "$_expect" = same ] && [ "$_uniq" -eq 1 ]; } ||
	   { [ "$_expect" = distinct ] && [ "$_uniq" -eq "$_count" ]; }; then
		report_result "$_cname" pass
	else
		warn "${_cname}: ${_uniq} different frame(s) for ${_count} capture(s):"
		echo "$_digests" | sed '/^$/d; s/^/    /'
		report_result "$_cname" fail
	fi
}

main()
{
	camss_init camss-tpg

	ROUTE_MODE=SRGGB10_1X10/1920x1080
	ROUTE_PATTERN="Color bars"
	TPG_SIZES=""
	# shellcheck disable=SC1090
	[ -f "$CONF" ] && . "$CONF"

	_tpgs=$(camss_sources "$SENSOR_FILTER" | grep '|msm_tpg[0-9]*$')
	if [ -z "$_tpgs" ]; then
		info "no hardware TPG (msm_tpgN) on ${DRIVER} media devices"
		report_result camss-tpg skip
		exit 0
	fi

	for _t in $_tpgs; do
		test_tpg "${_t%%|*}" "${_t#*|}"
	done

	[ "$LIST" -eq 1 ] && exit 0

	camss_capture_all

	_suffix=$(sanitize_name "-${ROUTE_MODE%%/*}-${ROUTE_MODE#*/}-${ROUTE_PATTERN}")
	_all_first=""
	for _t in $_tpgs; do
		_tname=$(sanitize_name "${_t#*|}")
		_rdi=$(ls "$GEN_DIR" | sed -n "s/^\\(${_tname}-.*_rdi[0-9]*${_suffix}\\)\\.conf\$/\\1/p")
		# shellcheck disable=SC2086
		check "${_tname}_routes_consistent" same $_rdi

		_route=$(cat "${GEN_DIR}/routes/${_tname}/first" 2>/dev/null)
		_pats=$(ls "$GEN_DIR" | sed -n "s/^\\(${_tname}-${_route}-${ROUTE_MODE%%/*}-${ROUTE_MODE#*/}-.*\\)\\.conf\$/\\1/p")
		# shellcheck disable=SC2086
		check "${_tname}_patterns_distinct" distinct $_pats

		_all_first="${_all_first} $(echo "$_rdi" | head -n 1)"
	done
	# shellcheck disable=SC2086
	[ "$(echo "$_tpgs" | wc -l)" -gt 1 ] &&
		check tpg_instances_consistent same $_all_first

	print_summary
}

main
