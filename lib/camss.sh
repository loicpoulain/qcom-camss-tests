#!/bin/sh
#
# CAMSS pipeline discovery and generation, shared by the camss-pipeline
# and camss-simple-capture tests. Requires lib/common.sh.
#
# Sources are the sensors (entities of subtype Sensor) and the CAMSS test
# pattern generators (msm_tpgN) of the CAMSS media device(s). For each
# source, its modes are enumerated, and its routes (paths to a video node)
# discovered from the media graph. Pipeline configs are then generated for
# tools/camss-capture.sh, with the optional source config from
# configs/sensors/<sensor driver>.conf.
#
# Settings, set by the caller before camss_run:
#   DRIVER          CAMSS media driver (qcom-camss)
#   MATRIX          default: all modes on the first route + ROUTE_MODE on
#                   all routes, all: all routes x all modes, simple: first
#                   route in ROUTE_MODE only
#   REAL_IMAGE      1: capture the real sensor image (test pattern off,
#                   no checksum), except for sources requiring controls
#   SENSOR_FILTER, ROUTE_FILTER, MODE_FILTER   grep -E filters
#   LIST            1: only list the pipelines
#   CAPTURE_ARGS    extra camss-capture options

CAMSS_LIB_DIR="${CAMSS_TOP_DIR}/lib"
CAMSS_SENSOR_CONFIGS="${CAMSS_TOP_DIR}/configs/sensors"
: "${CAMSS_CAPTURE:=${CAMSS_TOP_DIR}/tools/camss-capture.sh}"

: "${DRIVER:=qcom-camss}"
: "${MATRIX:=default}"
: "${REAL_IMAGE:=0}"
: "${LIST:=0}"

# Capture fourcc for a media bus code (CAMSS RDI/PIX output, MIPI packed).
mbus_fourcc()
{
	case "$1" in
	SBGGR8_1X8) echo BA81 ;;
	SGBRG8_1X8) echo GBRG ;;
	SGRBG8_1X8) echo GRBG ;;
	SRGGB8_1X8) echo RGGB ;;
	SBGGR10_1X10) echo pBAA ;;
	SGBRG10_1X10) echo pGAA ;;
	SGRBG10_1X10) echo pgAA ;;
	SRGGB10_1X10) echo pRAA ;;
	SBGGR12_1X12) echo pBCC ;;
	SGBRG12_1X12) echo pGCC ;;
	SGRBG12_1X12) echo pgCC ;;
	SRGGB12_1X12) echo pRCC ;;
	Y8_1X8) echo GREY ;;
	Y10_1X10) echo Y10P ;;
	UYVY8_1X16 | UYVY8_2X8) echo UYVY ;;
	VYUY8_1X16 | VYUY8_2X8) echo VYUY ;;
	YUYV8_1X16 | YUYV8_2X8) echo YUYV ;;
	YVYU8_1X16 | YVYU8_2X8) echo YVYU ;;
	esac
}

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

# Print the source entities of a media device, one per line: sensors and
# CAMSS TPGs (which have no specific entity function).
list_sensors()
{
	media-ctl -d "$1" -p 2>/dev/null | awk '
		/^- entity [0-9]+: / {
			name = $0
			sub(/^- entity [0-9]+: /, "", name)
			sub(/ \([0-9]+ pads?, .*$/, "", name)
			if (name ~ /^msm_tpg[0-9]+$/) print name
		}
		/^[ \t]+type V4L2 subdev subtype Sensor/ { print name }'
}

# Config name of a source: the sensor driver, first word of the entity
# name ("imx219 2-0010"), or msm_tpg for all TPGs.
source_config_name()
{
	case "$1" in
	msm_tpg[0-9]*) echo msm_tpg ;;
	*) echo "${1%% *}" ;;
	esac
}

# sensor_modes <media> <entity>: print the sensor modes as
# <mbus code>/<width>x<height>. For a continuous size range (e.g. TPG),
# DEFAULT_SIZE (1920x1080 by default) clamped to the range.
sensor_modes()
{
	_node=$(media-ctl -d "$1" -e "$2")
	case "$_node" in
	/dev/*) ;;
	*) return 1 ;;
	esac

	v4l2-ctl -d "$_node" --list-subdev-mbus-codes pad=0 2>/dev/null |
	sed -n 's/^[[:space:]]*\(0x[0-9a-f]*\): MEDIA_BUS_FMT_\(.*\)$/\1 \2/p' |
	while read -r _code _name; do
		v4l2-ctl -d "$_node" --list-subdev-framesizes "pad=0,code=${_code}" 2>/dev/null |
			sed -n 's/.*Size Range: \([0-9]*\)x\([0-9]*\) - \([0-9]*\)x\([0-9]*\).*/\1 \2 \3 \4/p' |
		while read -r _w0 _h0 _w1 _h1; do
			if [ "$_w0" = "$_w1" ] && [ "$_h0" = "$_h1" ]; then
				echo "${_name}/${_w1}x${_h1}"
				continue
			fi
			_d=${DEFAULT_SIZE:-1920x1080}
			_dw=${_d%x*}
			_dh=${_d#*x}
			[ "$_dw" -lt "$_w0" ] && _dw=$_w0
			[ "$_dw" -gt "$_w1" ] && _dw=$_w1
			[ "$_dh" -lt "$_h0" ] && _dh=$_h0
			[ "$_dh" -gt "$_h1" ] && _dh=$_h1
			echo "${_name}/${_dw}x${_dh}"
		done
	done
}

# gen_routes <media> <sensor> <dir>: write one <route>.route file per path
# from the sensor to a video node, setting VIDEO, ROUTE_LINKS, ROUTE_PADS.
# Print the route names in graph order.
gen_routes()
{
	media-ctl -d "$1" -p | awk -v start="$2" -v dir="$3" '
	/^- entity [0-9]+: / {
		name = $0
		sub(/^- entity [0-9]+: /, "", name)
		sub(/ \([0-9]+ pads?, .*$/, "", name)
		next
	}
	/^[ \t]+type Node/ { video[name] = 1 }
	/^\tpad[0-9]+: / {
		pad = $1
		sub(/^pad/, "", pad)
		sub(/:$/, "", pad)
		src = ($2 ~ /^SOURCE/)
		next
	}
	/^\t\t-> "/ && src {
		split($0, q, "\"")
		dpad = q[3]
		sub(/^:/, "", dpad)
		sub(/ .*/, "", dpad)
		n = ++nlinks[name]
		l_spad[name, n] = pad
		l_dst[name, n] = q[2]
		l_dpad[name, n] = dpad
		l_imm[name, n] = (q[3] ~ /IMMUTABLE/)
	}

	function quote(e, p) { return "\"" e "\":" p }

	function dfs(ent, visited, links, pads, rname,   i, d, f, l, p, r, short) {
		if (ent in video) {
			f = dir "/" rname ".route"
			print "VIDEO=\"" ent "\"" > f
			print "ROUTE_LINKS=\047" links "\047" > f
			print "ROUTE_PADS=\047" pads "\047" > f
			close(f)
			print rname
			return
		}
		for (i = 1; i <= nlinks[ent]; i++) {
			d = l_dst[ent, i]
			if (index(visited, SUBSEP d SUBSEP))
				continue
			l = links
			if (!l_imm[ent, i])
				l = l quote(ent, l_spad[ent, i]) "->" quote(d, l_dpad[ent, i]) "[1]\n"
			p = pads
			if (ent != start)
				p = p quote(ent, l_spad[ent, i]) "\n"
			if (!(d in video))
				p = p quote(d, l_dpad[ent, i]) "\n"
			r = rname
			if (!(d in video)) {
				short = d
				sub(/^msm_/, "", short)
				r = r (r == "" ? "" : "-") short
			}
			dfs(d, visited d SUBSEP, l, p, r)
		}
	}

	END {
		if (start in nlinks)
			dfs(start, SUBSEP start SUBSEP, "", quote(start, l_spad[start, 1]) "\n", "")
	}'
}

# gen_pipeline <sensor> <sensor config> <route file> <name> <mode>
gen_pipeline()
{
	_mode=$5
	_mbus=${_mode%%/*}
	_size=${_mode#*/}
	_key=$(var_name "MD5_${_mbus}_${_size}")

	{
		echo "# Generated by lib/camss.sh"
		echo "SENSOR='$1'"
		[ -n "$2" ] && echo ". '$2'"
		# Real image: the "reset" controls (e.g. test pattern disabled),
		# unless the source needs its controls (TPG).
		if [ "$REAL_IMAGE" = 1 ] && ! is_true "${SENSOR_CTRLS_REQUIRED:-}"; then
			echo 'SENSOR_CTRLS=$SENSOR_CTRLS_RESET'
			_real=1
		else
			_real=0
		fi
		echo ". '$3'"
		echo "MBUS=${_mbus}"
		echo "WIDTH=${_size%x*}"
		echo "HEIGHT=${_size#*x}"
		echo "PIXFMT=$(mbus_fourcc "$_mbus")"
		[ "$_real" = 1 ] || echo "FRAME_MD5=\${${_key}:-}"
		echo ". '${CAMSS_LIB_DIR}/route.inc'"
	} >"${GEN_DIR}/$4.conf"
}

# Print the lines of $1 matching the regex $2 (all if empty).
filter()
{
	if [ -n "$2" ]; then
		echo "$1" | grep -E "$2"
	else
		echo "$1"
	fi
}

# test_sensor <media> <source entity>: generate the pipelines of a source
# in GEN_DIR, according to MATRIX, REAL_IMAGE and the filters.
test_sensor()
{
	_sensor=$2
	_sname=$(sanitize_name "$_sensor")
	_drv=$(source_config_name "$_sensor")
	_conf=""
	[ -f "${CAMSS_SENSOR_CONFIGS}/${_drv}.conf" ] &&
		_conf="${CAMSS_SENSOR_CONFIGS}/${_drv}.conf"
	info "source '${_sensor}' on $1, config: ${_conf:-none}"

	# Sensor config settings used here.
	MODES=""
	ROUTE_MODE=""
	DEFAULT_SIZE=""
	SENSOR_CTRLS_REQUIRED=""
	# shellcheck disable=SC1090
	[ -n "$_conf" ] && . "$_conf"

	_modes=$MODES
	[ -n "$_modes" ] || _modes=$(sensor_modes "$1" "$_sensor")
	_modes=$(echo "$_modes" | tr ' ' '\n' | sed '/^$/d')
	_ok=""
	for _m in $_modes; do
		if [ -n "$(mbus_fourcc "${_m%%/*}")" ]; then
			_ok="${_ok}${_m}
"
		else
			warn "${_sname}: no capture format for ${_m%%/*}, not tested"
		fi
	done
	_modes=$(filter "$_ok" "$MODE_FILTER" | sed '/^$/d')

	_rdir="${GEN_DIR}/routes/${_sname}"
	mkdir -p "$_rdir"
	_routes=$(filter "$(gen_routes "$1" "$_sensor" "$_rdir")" "$ROUTE_FILTER" |
		  sed '/^$/d')

	_nmodes=$(echo "$_modes" | grep -c .)
	_nroutes=$(echo "$_routes" | grep -c .)
	if [ "$_nmodes" -eq 0 ] || [ "$_nroutes" -eq 0 ]; then
		warn "${_sname}: ${_nmodes} mode(s), ${_nroutes} route(s)"
		report_result "${_sname}_pipelines" fail
		return
	fi

	_rmode=$(echo "$_modes" | grep -Fx "$ROUTE_MODE")
	[ -n "$_rmode" ] || _rmode=$(echo "$_modes" | head -n 1)
	_first=$(echo "$_routes" | head -n 1)

	_count=0
	for _r in $_routes; do
		for _m in $_modes; do
			case "$MATRIX" in
			simple)
				[ "$_r" = "$_first" ] && [ "$_m" = "$_rmode" ] || continue
				;;
			default)
				[ "$_r" = "$_first" ] || [ "$_m" = "$_rmode" ] || continue
				;;
			esac
			_name=$(sanitize_name "${_sname}-${_r}-${_m%%/*}-${_m#*/}")
			gen_pipeline "$_sensor" "$_conf" "${_rdir}/${_r}.route" "$_name" "$_m"
			echo "    ${_name}"
			_count=$((_count + 1))
		done
	done
	info "${_sname}: ${_nmodes} mode(s), ${_nroutes} route(s), ${_count} pipeline(s)"
	report_result "${_sname}_pipelines" pass "$_count" pipelines
}

# camss_init <test name>: create the output directory, check the tools.
# Exit with a skip result if they are missing.
camss_init()
{
	create_out_dir
	GEN_DIR="${OUTPUT_DIR}/pipelines"
	rm -rf "$GEN_DIR"
	mkdir -p "$GEN_DIR" || error_msg "cannot create $GEN_DIR"

	for _t in media-ctl v4l2-ctl; do
		if ! command -v "$_t" >/dev/null 2>&1; then
			warn "$_t not found, install v4l-utils"
			report_result "$1" skip
			exit 0
		fi
	done
}

# camss_sources <filter>: print "<media>|<source entity>" lines of the
# sources whose name matches the regex <filter> (all if empty).
camss_sources()
{
	for _media in $(camss_media); do
		filter "$(list_sensors "$_media")" "$1" | sed "/^\$/d; s|^|${_media}\||"
	done
}

# camss_capture_all: run the pipelines generated in GEN_DIR, results, logs
# and frames go to the test output directory.
camss_capture_all()
{
	ls "$GEN_DIR"/*.conf >/dev/null 2>&1 || return 0

	# shellcheck disable=SC2086
	"$CAMSS_CAPTURE" -a -q -c "$GEN_DIR" -m "$DRIVER" -o "$OUTPUT_DIR" \
		${CAPTURE_ARGS} $([ "$VERBOSE" = 1 ] && echo -v) </dev/null
}

# camss_run <test name>: generate and run the pipelines of all sources.
camss_run()
{
	camss_init "$1"

	_srcs=$(camss_sources "$SENSOR_FILTER")
	if [ -z "$_srcs" ]; then
		warn "no sensor or TPG found on ${DRIVER} media devices"
		report_result "$1" skip
		exit 0
	fi

	# Source names contain spaces.
	_ifs=$IFS
	IFS='
'
	for _s in $_srcs; do
		IFS=$_ifs
		test_sensor "${_s%%|*}" "${_s#*|}"
	done
	IFS=$_ifs

	[ "$LIST" -eq 1 ] && exit 0

	camss_capture_all
	print_summary
}
