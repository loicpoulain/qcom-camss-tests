#!/bin/sh
#
# CAMSS unload/reload stability test.
#
# Two modes, run one after the other:
#   bind     unbind/bind the CAMSS platform device(s) through sysfs
#   module   rmmod/modprobe the CAMSS module(s), skipped if built-in
#
# After each iteration:
#   - the media device(s) must come back with the same topology as after
#     the first reload (entities, pads and links; device node numbers and
#     entity IDs are ignored),
#   - the kernel log must not contain warnings, oopses, KASAN reports, ...,
#   - optionally, camss-simple-capture is run (-c true).
#
# If a userspace process holds a CAMSS device node, the mode is skipped,
# unless -f is given, in which case the process is killed.
#
# A mode stops at its first failing iteration. Results, per mode <m>:
#   <m>_unload, <m>_load, <m>_topology, <m>_kernel_log, <m>_capture (-c)
#   <m>_iterations: number of iterations completed (measurement)

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "${SCRIPT_DIR}/../../lib/common.sh"

ITERATIONS=10
MODES=bind,module
MODULES=qcom_camss
DRIVER=qcom-camss
PROBE_TIMEOUT=30
CAPTURE=false
FORCE=false

usage()
{
	cat <<EOF
Usage: $0 [options]

  -i N        Number of iterations per mode. Default: ${ITERATIONS}
  -M MODES    Comma separated modes: bind (sysfs unbind/bind), module
              (rmmod/modprobe). Default: ${MODES}
  -m MODULES  Comma separated modules to unload, in that order, and load
              in reverse order (e.g. a sensor driver). Default: ${MODULES}
  -d DRIVER   CAMSS platform/media driver name. Default: ${DRIVER}
  -w SECS     Time to wait for the media device to (dis)appear.
              Default: ${PROBE_TIMEOUT}
  -c BOOL     Run camss-simple-capture after each reload.
              Default: ${CAPTURE}
  -f BOOL     Kill userspace processes holding CAMSS device nodes, instead
              of skipping. Default: ${FORCE}
  -o DIR      Output directory. Default: output/camss-reload
  -v          Verbose.
  -h          Show this help.
EOF
	exit "${1:-0}"
}

while getopts "i:M:m:d:w:c:f:o:vh" opt; do
	case "$opt" in
	i) ITERATIONS=$OPTARG ;;
	M) MODES=$OPTARG ;;
	m) MODULES=$OPTARG ;;
	d) DRIVER=$OPTARG ;;
	w) PROBE_TIMEOUT=$OPTARG ;;
	c) CAPTURE=$OPTARG ;;
	f) FORCE=$OPTARG ;;
	o) OUTPUT_DIR=$OPTARG ;;
	v) VERBOSE=1 ;;
	h) usage 0 ;;
	*) usage 1 ;;
	esac
done

DRV_SYSFS="/sys/bus/platform/drivers/${DRIVER}"
MODULES=$(echo "$MODULES" | tr ',' ' ')
MODES=$(echo "$MODES" | tr ',' ' ')

for _v in "$ITERATIONS" "$PROBE_TIMEOUT"; do
	case "$_v" in
	'' | *[!0-9]* | 0) error_msg "invalid number '$_v'" ;;
	esac
done

# Kernel log patterns that make an iteration fail.
SPLAT_RE='WARNING:|BUG:|Oops|Unable to handle|Internal error|KASAN|UBSAN|refcount_t:|list_(add|del) corruption|use-after-free|double-free|sysfs: cannot create duplicate|kobject_add_internal failed|unreferenced object'

# Print the media devices of DRIVER.
camss_media()
{
	for _media in /dev/media*; do
		[ -c "$_media" ] || continue
		_drv=$(media-ctl -d "$_media" -p 2>/dev/null |
		       awk '$1 == "driver" { print $2; exit }')
		[ "$_drv" = "$DRIVER" ] && echo "$_media"
	done
}

# Print all device nodes of the CAMSS media devices, media nodes included.
camss_nodes()
{
	for _media in $(camss_media); do
		echo "$_media"
		media-ctl -d "$_media" -p 2>/dev/null |
			sed -n 's/.*device node name \(.*\)$/\1/p'
	done
}

# Print "<pid> <comm>" of the processes holding a CAMSS device node.
holders()
{
	_nodes=" $(camss_nodes | tr '\n' ' ') "
	[ "$_nodes" = "  " ] && return 0

	# One ls for all processes, rather than one readlink per fd.
	ls -l /proc/[0-9]*/fd 2>/dev/null | awk -v nodes="$_nodes" -v self="$$" '
		/^\/proc\/[0-9]+\/fd:$/ { split($0, p, "/"); pid = p[3]; next }
		NF > 2 && $(NF - 1) == "->" && index(nodes, " " $NF " ") && pid != self { print pid }
	' | sort -u | while read -r _pid; do
		echo "${_pid} $(cat "/proc/${_pid}/comm" 2>/dev/null)"
	done
}

# Check that no process holds CAMSS nodes, or kill them with -f.
# Return 1 (busy) if nodes are still held.
check_holders()
{
	_h=$(holders)
	[ -z "$_h" ] && return 0

	echo "device nodes in use by:"
	echo "$_h" | sed 's/^/    /'
	is_true "$FORCE" || return 1

	_pids=$(echo "$_h" | awk '{ print $1 }')
	echo "killing: $(echo "$_pids" | tr '\n' ' ')"
	# shellcheck disable=SC2086
	kill $_pids 2>/dev/null
	_w=0
	while [ "$_w" -lt 5 ] && [ -n "$(holders)" ]; do
		sleep 1
		_w=$((_w + 1))
	done
	_pids=$(holders | awk '{ print $1 }')
	# shellcheck disable=SC2086
	[ -n "$_pids" ] && kill -9 $_pids 2>/dev/null && sleep 1

	_h=$(holders)
	[ -z "$_h" ] && return 0
	echo "still in use by: $(echo "$_h" | tr '\n' ' ')"
	return 1
}

# Print the topology of the CAMSS media devices, without what may change
# from one probe to another (device node numbers, entity IDs), sorted so
# that it does not depend on /dev/media* or async binding order.
topology()
{
	for _media in $(camss_media); do
		media-ctl -d "$_media" -p 2>/dev/null
	done | sed -E '/device node name/d; s/^- entity [0-9]+:/- entity:/' | sort
}

# wait_media <present|absent>
wait_media()
{
	_w=0
	while [ "$_w" -lt "$PROBE_TIMEOUT" ]; do
		_m=$(camss_media)
		case "$1" in
		present) [ -n "$_m" ] && return 0 ;;
		absent) [ -z "$_m" ] && return 0 ;;
		esac
		sleep 1
		_w=$((_w + 1))
	done

	return 1
}

# Wait for the topology to match the baseline. Sensors bind asynchronously,
# so the media device may first appear without them.
wait_topology()
{
	_w=0
	while :; do
		topology >"${LOG_DIR}/${MODE}-topology.cur"
		cmp -s "${LOG_DIR}/${MODE}-topology.base" \
		       "${LOG_DIR}/${MODE}-topology.cur" && return 0
		[ "$_w" -ge "$PROBE_TIMEOUT" ] && break
		sleep 1
		_w=$((_w + 1))
	done

	diff "${LOG_DIR}/${MODE}-topology.base" "${LOG_DIR}/${MODE}-topology.cur"
	return 1
}

kmsg_marker()
{
	MARKER=$1
	echo "camss-reload: $1" >/dev/kmsg 2>/dev/null
}

# Print kernel log lines after the given marker that match SPLAT_RE.
kernel_splats()
{
	if ! dmesg | grep -q "camss-reload: $1\$"; then
		warn "marker '$1' not found in kernel log, cannot check it"
		return 0
	fi
	dmesg | sed -n "/camss-reload: $1\$/,\$p" | grep -E "$SPLAT_RE"
}

unload()
{
	if [ "$MODE" = "module" ]; then
		for _mod in $MODULES; do
			[ -d "/sys/module/${_mod}" ] || continue
			echo "rmmod ${_mod}"
			if ! rmmod "$_mod"; then
				echo "${_mod}: refcnt=$(cat "/sys/module/${_mod}/refcnt" 2>/dev/null)" \
				     "holders=$(ls "/sys/module/${_mod}/holders" 2>/dev/null | tr '\n' ' ')"
				return 1
			fi
		done
	else
		for _dev in $BIND_DEVICES; do
			echo "unbind ${_dev}"
			echo "$_dev" >"${DRV_SYSFS}/unbind" || return 1
		done
	fi
}

load()
{
	if [ "$MODE" = "module" ]; then
		_rev=""
		for _mod in $MODULES; do
			_rev="${_mod} ${_rev}"
		done
		for _mod in $_rev; do
			echo "modprobe ${_mod}"
			modprobe "$_mod" || return 1
		done
	else
		for _dev in $BIND_DEVICES; do
			echo "bind ${_dev}"
			echo "$_dev" >"${DRV_SYSFS}/bind" || return 1
		done
	fi
}

# reload <log>: unload and load again, check the media device(s).
# Sets FAILED to the name of the failed check, or "busy" if CAMSS nodes
# are held by userspace.
reload()
{
	FAILED=""

	if ! check_holders >>"$1" 2>&1; then
		FAILED=busy
	elif ! unload >>"$1" 2>&1; then
		FAILED=unload
		# Opened between the check and the unload.
		[ -n "$(holders)" ] && FAILED=busy
	elif ! wait_media absent; then
		echo "media device still present after unload" >>"$1"
		FAILED=unload
	elif ! load >>"$1" 2>&1; then
		FAILED=load
	elif ! wait_media present; then
		echo "no ${DRIVER} media device after ${PROBE_TIMEOUT}s" >>"$1"
		FAILED=load
	fi
}

# Checks run in this order: the ones before the failed check passed, the
# ones after it were not reached. "busy" or "skip" skip all of them.
report_mode()
{
	_checks="unload load topology kernel_log"
	is_true "$CAPTURE" && _checks="${_checks} capture"

	_r=pass
	case "$FAILED" in
	busy | skip) _r=skip ;;
	esac
	for _c in $_checks; do
		if [ "$_c" = "$FAILED" ]; then
			report_result "${MODE}_${_c}" fail
			_r=skip
		else
			report_result "${MODE}_${_c}" "$_r"
		fi
	done
	report_result "${MODE}_iterations" pass "$DONE" iterations
}

# Prepare MODE, return 1 if it cannot run on this system.
setup_mode()
{
	case "$MODE" in
	module)
		# Built-in modules have no initstate, and no .ko for modinfo.
		_mod=${MODULES%% *}
		if [ ! -e "/sys/module/${_mod}/initstate" ]; then
			case "$(modinfo -F filename "$_mod" 2>/dev/null)" in
			*.ko*) ;;
			*)
				warn "module: ${_mod} is not a loadable module"
				return 1
				;;
			esac
			modprobe "$_mod" || error_msg "cannot load ${_mod}"
		fi
		info "module: ${MODULES}"
		;;
	bind)
		BIND_DEVICES=""
		for _d in "$DRV_SYSFS"/*; do
			[ -L "$_d" ] && [ -e "${_d}/driver" ] &&
				BIND_DEVICES="${BIND_DEVICES} $(basename "$_d")"
		done
		if [ -z "$BIND_DEVICES" ]; then
			warn "bind: no device bound to ${DRIVER}"
			return 1
		fi
		info "bind: ${BIND_DEVICES# }"
		;;
	*)
		error_msg "invalid mode '$MODE'"
		;;
	esac
}

run_mode()
{
	FAILED=""
	DONE=0

	if ! setup_mode; then
		FAILED=skip
		report_mode
		return
	fi

	if ! wait_media present; then
		warn "${MODE}: no ${DRIVER} media device"
		FAILED=load
		report_mode
		return
	fi

	# Baseline from a first reload, so that pad formats and link states
	# are the driver defaults.
	_log="${LOG_DIR}/${MODE}-baseline.log"
	kmsg_marker "${MODE} baseline"
	reload "$_log"
	if [ -z "$FAILED" ]; then
		# Give sensors time to bind before taking the baseline.
		sleep 2
		topology >"${LOG_DIR}/${MODE}-topology.base"
		info "${MODE}: baseline with" \
		     "$(grep -c '^- entity:' "${LOG_DIR}/${MODE}-topology.base") entities"
		_splat=$(kernel_splats "${MODE} baseline")
		if [ -n "$_splat" ]; then
			echo "$_splat" >>"$_log"
			FAILED=kernel_log
		fi
	fi

	i=1
	while [ -z "$FAILED" ] && [ "$i" -le "$ITERATIONS" ]; do
		_log="${LOG_DIR}/${MODE}-iteration-${i}.log"
		kmsg_marker "${MODE} iteration ${i}"
		reload "$_log"

		if [ -z "$FAILED" ] && ! wait_topology >>"$_log" 2>&1; then
			FAILED=topology
		fi
		if [ -z "$FAILED" ]; then
			_splat=$(kernel_splats "${MODE} iteration ${i}")
			if [ -n "$_splat" ]; then
				echo "$_splat" >>"$_log"
				FAILED=kernel_log
			fi
		fi
		if [ -z "$FAILED" ] && is_true "$CAPTURE"; then
			"${SCRIPT_DIR}/../camss-simple-capture/camss-simple-capture.sh" -i false \
				-m "$DRIVER" -o "${OUTPUT_DIR}/${MODE}-capture-${i}" \
				>>"$_log" 2>&1 </dev/null || FAILED=capture
		fi

		[ -n "$FAILED" ] && break
		info "${MODE}: iteration ${i}/${ITERATIONS} ok"
		[ "$VERBOSE" = "1" ] && cat "$_log"
		DONE=$i
		i=$((i + 1))
	done

	case "$FAILED" in
	"") ;;
	busy)
		warn "${MODE}: CAMSS device nodes in use, skipping (use -f true to kill)"
		cat "$_log"
		;;
	*)
		warn "${MODE}: ${FAILED} failed"
		cat "$_log"
		echo "---- kernel log since last marker ----"
		dmesg | sed -n "/camss-reload: ${MARKER}\$/,\$p"

		# Best effort to leave CAMSS loaded for the next mode.
		if [ -z "$(camss_media)" ]; then
			load >/dev/null 2>&1
			wait_media present || warn "${MODE}: could not restore ${DRIVER}"
		fi
		;;
	esac

	report_mode
}

main()
{
	create_out_dir

	if [ "$(id -u)" -ne 0 ]; then
		warn "must be run as root"
		report_result camss-reload skip
		exit 0
	fi
	command -v media-ctl >/dev/null 2>&1 || error_msg "media-ctl not found"

	for MODE in $MODES; do
		run_mode
	done

	print_summary
}

main
