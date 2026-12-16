#!/bin/sh
#
# Run v4l2-compliance on every media controller and V4L2 device node.
#
# Each node (media, video, v4l-subdev, ...) is tested in its own
# v4l2-compliance run, so a hang or crash on one node does not prevent the
# others from being tested. One result is reported per node, and optionally
# one result per individual v4l2-compliance test (-p).

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "${SCRIPT_DIR}/../../lib/common.sh"

DRIVER=""
STREAMING="false"
PER_TEST="false"
TIMEOUT=300
EXTRA_ARGS=""

usage()
{
	cat <<EOF
Usage: $0 [options]

  -d DRIVER   Only test media devices whose driver is DRIVER or one of
              its sub-drivers (e.g. qcom-camss also matches
              qcom-camss-ope), and the nodes attached to them. Several
              drivers can be given as a comma separated list.
              Default: test all nodes.
  -s BOOL     Run streaming tests on video nodes (v4l2-compliance -s).
              Default: ${STREAMING}
  -p BOOL     Also report each individual v4l2-compliance test as a
              result. Default: ${PER_TEST}
  -t SECS     Timeout for each v4l2-compliance run. Default: ${TIMEOUT}
  -a ARGS     Extra arguments passed to v4l2-compliance.
  -o DIR      Output directory. Default: output/v4l2-compliance
  -v          Verbose, always print the full v4l2-compliance logs.
  -h          Show this help.
EOF
	exit "${1:-0}"
}

while getopts "d:s:p:t:a:o:vh" opt; do
	case "$opt" in
	d) DRIVER=$OPTARG ;;
	s) STREAMING=$OPTARG ;;
	p) PER_TEST=$OPTARG ;;
	t) TIMEOUT=$OPTARG ;;
	a) EXTRA_ARGS=$OPTARG ;;
	o) OUTPUT_DIR=$OPTARG ;;
	v) VERBOSE=1 ;;
	h) usage 0 ;;
	*) usage 1 ;;
	esac
done

USED_NAMES=" "

case "$TIMEOUT" in
'' | *[!0-9]*) error_msg "invalid timeout '$TIMEOUT'" ;;
esac

# Map a device node to the v4l2-compliance option used to test it.
node_option()
{
	case "$(basename "$1")" in
	media*) echo "-M" ;;
	video*) echo "-d" ;;
	v4l-subdev*) echo "-u" ;;
	vbi*) echo "-V" ;;
	radio*) echo "-r" ;;
	swradio*) echo "-S" ;;
	v4l-touch*) echo "-t" ;;
	*) return 1 ;;
	esac
}

# Build a stable, unique test case name for a node. Device numbering may
# change from one boot to another, so use the entity/model name exposed in
# sysfs and only fall back to the node name when it is not unique.
# The result is stored in NODE_NAME (not echoed) so that USED_NAMES
# survives, as command substitution would run in a subshell.
set_node_name()
{
	_sn_base=$(basename "$1")

	case "$_sn_base" in
	media*) _sn_label=$(cat "/sys/bus/media/devices/${_sn_base}/model" 2>/dev/null) ;;
	*) _sn_label=$(cat "/sys/class/video4linux/${_sn_base}/name" 2>/dev/null) ;;
	esac

	_sn_name=$(sanitize_name "${_sn_label:-$_sn_base}")
	case "$USED_NAMES" in
	*" ${_sn_name} "*) _sn_name="${_sn_name}_${_sn_base}" ;;
	esac
	USED_NAMES="${USED_NAMES}${_sn_name} "
	NODE_NAME=$_sn_name
}

media_driver()
{
	media-ctl -d "$1" -p 2>/dev/null | awk '$1 == "driver" { print $2; exit }'
}

media_nodes()
{
	media-ctl -d "$1" -p 2>/dev/null | sed -n 's/.*device node name \(.*\)$/\1/p'
}

driver_selected()
{
	[ -z "$DRIVER" ] && return 0

	_ds_ifs=$IFS
	IFS=,
	for _ds_drv in $DRIVER; do
		# Match the driver itself and its sub-drivers (<driver>-*).
		case "$1" in
		"$_ds_drv" | "$_ds_drv"-*)
			IFS=$_ds_ifs
			return 0
			;;
		esac
	done
	IFS=$_ds_ifs

	return 1
}

# List the nodes to test, one per line, media devices first followed by
# their interfaces. Nodes that do not belong to any media device are only
# tested when no driver filter is given.
list_nodes()
{
	_seen=""

	for _media in /dev/media*; do
		[ -c "$_media" ] || continue

		_drv=$(media_driver "$_media")
		if ! driver_selected "$_drv"; then
			debug "skipping $_media (driver '${_drv}')"
			continue
		fi

		echo "$_media"
		for _n in $(media_nodes "$_media"); do
			[ -c "$_n" ] && echo "$_n"
			_seen="${_seen} ${_n}"
		done
	done

	[ -n "$DRIVER" ] && return 0

	for _n in /dev/video* /dev/v4l-subdev* /dev/vbi* /dev/radio* \
		  /dev/swradio* /dev/v4l-touch*; do
		[ -c "$_n" ] || continue
		case " ${_seen} " in
		*" ${_n} "*) continue ;;
		esac
		echo "$_n"
	done
}

# Report each "test <name>: OK|FAIL" line of a v4l2-compliance log.
report_per_test()
{
	_prefix=$1
	_log=$2

	sed -nE 's/^[[:space:]]*test (.*): (OK|FAIL)(.*)$/\2\3|\1/p' "$_log" |
	{
		# Some test names appear in several sections (e.g. G/S_FREQUENCY
		# for both tuners and modulators), suffix duplicates with _<n>.
		_seen=" "
		while IFS='|' read -r _status _test; do
			case "$_status" in
			*"Not Supported"*) _r=skip ;;
			OK*) _r=pass ;;
			*) _r=fail ;;
			esac

			_tc=$(sanitize_name "${_prefix}_${_test}")
			_base=$_tc
			_i=1
			while case "$_seen" in *" ${_tc} "*) true ;; *) false ;; esac; do
				_i=$((_i + 1))
				_tc="${_base}_${_i}"
			done
			_seen="${_seen}${_tc} "

			report_result "$_tc" "$_r"
		done
	}
}

# run_node <node> <test case name>
run_node()
{
	_node=$1
	_name=$2
	_opt=$(node_option "$_node") || return 0
	_log="${LOG_DIR}/$(basename "$_node").log"

	set -- "$_opt" "$_node"
	if [ "$_opt" = "-d" ] && is_true "$STREAMING"; then
		set -- "$@" -s
	fi

	info "testing $_node (${_name}): v4l2-compliance $* ${EXTRA_ARGS}"

	# EXTRA_ARGS is intentionally split on whitespace.
	# shellcheck disable=SC2086
	if [ -n "$TIMEOUT_CMD" ]; then
		$TIMEOUT_CMD "$TIMEOUT" v4l2-compliance "$@" $EXTRA_ARGS </dev/null >"$_log" 2>&1
	else
		v4l2-compliance "$@" $EXTRA_ARGS </dev/null >"$_log" 2>&1
	fi
	_rc=$?

	# e.g. "Total for qcom-camss device /dev/video0: 46, Succeeded: 46, Failed: 0, Warnings: 0"
	_total=$(sed -nE 's/^Total for .*: ([0-9]+), Succeeded: ([0-9]+), Failed: ([0-9]+), Warnings: ([0-9]+)$/\1 \2 \3 \4/p' "$_log" | tail -n 1)

	if [ "$_rc" -eq 124 ]; then
		warn "$_node: timeout after ${TIMEOUT}s"
		_res=fail
	elif [ -z "$_total" ]; then
		warn "$_node: no test summary found (exit code ${_rc})"
		_res=fail
	else
		# shellcheck disable=SC2086
		set -- $_total
		info "$_node: total=$1 succeeded=$2 failed=$3 warnings=$4"
		if [ "$3" -eq 0 ] && [ "$_rc" -eq 0 ]; then
			_res=pass
		else
			_res=fail
		fi
	fi

	if [ "$VERBOSE" = "1" ] || [ "$_res" != "pass" ]; then
		echo "---- ${_log} ----"
		cat "$_log"
		echo "---- end of ${_log} ----"
	fi

	is_true "$PER_TEST" && report_per_test "$_name" "$_log"
	report_result "$_name" "$_res"
}

main()
{
	create_out_dir

	if ! command -v v4l2-compliance >/dev/null 2>&1; then
		warn "v4l2-compliance not found, install v4l-utils"
		report_result v4l2-compliance skip
		exit 0
	fi
	info "$(v4l2-compliance --version 2>&1 | head -n 1)"

	if ! command -v media-ctl >/dev/null 2>&1; then
		[ -n "$DRIVER" ] && error_msg "media-ctl is required with -d"
		warn "media-ctl not found, nodes are not grouped per media device"
	fi

	TIMEOUT_CMD=""
	if command -v timeout >/dev/null 2>&1; then
		TIMEOUT_CMD=timeout
	else
		warn "timeout not found, running without timeout"
	fi

	nodes=$(list_nodes)
	if [ -z "$nodes" ]; then
		warn "no device node found${DRIVER:+ for driver(s) '$DRIVER'}"
		report_result v4l2-compliance-nodes fail
		print_summary
		exit 1
	fi

	# Resolve all test case names first: testing a node may make a device
	# disappear or re-enumerate (e.g. USB reset), and its sysfs name with it.
	plan=""
	for node in $nodes; do
		node_option "$node" >/dev/null || continue
		set_node_name "$node"
		plan="${plan}${node} ${NODE_NAME}
"
	done

	echo "$plan" | while read -r node name; do
		[ -n "$node" ] && run_node "$node" "$name"
	done

	print_summary
}

main
