#!/bin/sh
#
# Configure CAMSS pipelines with media-ctl and capture frames from them.
#
# Each pipeline is described by a config file (see configs/pipelines/), which
# gives the video node, the capture format and a setup() function that
# configures links, pad formats and controls. Sensor pipelines are
# generated from the media graph by camss-pipeline, which uses this script;
# explicit configs are for what it does not cover (e.g. a CSID internal
# test pattern).
#
# For each pipeline <p>, results are:
#   <p>_setup     media-ctl configuration succeeded
#   <p>_capture   FRAMES frames captured, last frame has the expected size
#   <p>_content   last frame is not all zeros
#   <p>_checksum  last frame matches FRAME_MD5 (if set in the config), see
#                 frame_digest()
#   <p>_bytes     last frame only contains the bytes of FRAME_BYTES (if set
#                 in the config, e.g. "55 aa" for a TPG alternating payload)
#   <p>_dropped   frames dropped, from sequence number gaps (measurement),
#                 fails above MAX_DROPPED (config, default 0)
#   <p>_fps       frame rate from buffer timestamps (measurement)
#
# The last frame is kept in <output>/<p>/frame.bin, and converted to a
# viewable <output>/<p>/frame.ppm (or .pgm) when the format is supported
# (-i): Bayer is demosaiced at half resolution, with gray world gains.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "${SCRIPT_DIR}/../lib/common.sh"

CONFIG=""
FRAMES=30
TOOL=v4l2-ctl
TIMEOUT=60
SAVE_IMAGE=true
DEF_MEDIA_DRIVER=qcom-camss

usage()
{
	cat <<EOF
Usage: $0 [options]

  -c PATH     Pipeline config file, or directory of *.conf files
              (required).
  -m DRIVER   Media device driver. Default: ${DEF_MEDIA_DRIVER}
  -n FRAMES   Number of frames to capture. Default: ${FRAMES}
  -T TOOL     Capture tool: v4l2-ctl or yavta. Default: ${TOOL}
  -t SECS     Timeout for each capture. Default: ${TIMEOUT}
  -i BOOL     Save the last frame as PPM/PGM. Default: ${SAVE_IMAGE}
  -o DIR      Output directory. Default: output/camss-capture
  -a          Append the results and logs to the ones in the output
              directory, for callers running it in their own.
  -q          No summary, for callers printing their own (exit status
              unchanged).
  -v          Verbose, always print the logs.
  -h          Show this help.
EOF
	exit "${1:-0}"
}

while getopts "c:m:n:T:t:i:o:aqvh" opt; do
	case "$opt" in
	c) CONFIG=$OPTARG ;;
	m) DEF_MEDIA_DRIVER=$OPTARG ;;
	n) FRAMES=$OPTARG ;;
	T) TOOL=$OPTARG ;;
	t) TIMEOUT=$OPTARG ;;
	i) SAVE_IMAGE=$OPTARG ;;
	o) OUTPUT_DIR=$OPTARG ;;
	a) APPEND=1 ;;
	q) QUIET=1 ;;
	v) VERBOSE=1 ;;
	h) usage 0 ;;
	*) usage 1 ;;
	esac
done

[ -n "$CONFIG" ] || usage 1

DEF_FRAMES=$FRAMES

for _v in "$FRAMES" "$TIMEOUT"; do
	case "$_v" in
	'' | *[!0-9]* | 0) error_msg "invalid number '$_v'" ;;
	esac
done

#
# Helpers available to the setup() and teardown() functions of configs.
# MDEV is the media device of the pipeline.
#

mc_link()
{
	debug "media-ctl -d $MDEV -l '$1'"
	media-ctl -d "$MDEV" -l "$1"
}

mc_fmt()
{
	debug "media-ctl -d $MDEV -V '$1'"
	media-ctl -d "$MDEV" -V "$1"
}

# mc_node <entity name>: print the device node of an entity.
# media-ctl -e returns 0 even if the entity is not found, check the output.
mc_node()
{
	_mc_out=$(media-ctl -d "${2:-$MDEV}" -e "$1" 2>/dev/null)
	case "$_mc_out" in
	/dev/*) echo "$_mc_out" ;;
	*) echo "entity '$1' not found" >&2; return 1 ;;
	esac
}

# mc_get_fmt '"<entity>":<pad>': print the pad format as <code>/<w>x<h>.
mc_get_fmt()
{
	media-ctl -d "$MDEV" --get-v4l2 "$1" 2>/dev/null |
		sed -n 's/.*fmt:\([^ ]*\/[0-9]*x[0-9]*\).*/\1/p' | head -n 1
}

# unsupported <reason>: to be returned from setup() when the pipeline
# cannot be configured on this hardware: the pipeline is skipped, not
# failed.
unsupported()
{
	echo "unsupported: $*"
	SETUP_UNSUPPORTED=1
	return 1
}

# mc_ctrl <entity name> <ctrl>=<value>[,<ctrl>=<value>...]
mc_ctrl()
{
	_mc_node=$(mc_node "$1") || return 1
	debug "v4l2-ctl -d $_mc_node -c $2"
	v4l2-ctl -d "$_mc_node" -c "$2"
}

#
# Test implementation
#

list_configs()
{
	if [ -d "$CONFIG" ]; then
		ls "$CONFIG"/*.conf 2>/dev/null
	elif [ -f "$CONFIG" ]; then
		echo "$CONFIG"
	else
		error_msg "config '$CONFIG' not found"
	fi
}

# find_media <driver> <video entity>: print the media device that has a
# driver matching <driver> and contains <video entity>.
find_media()
{
	for _media in /dev/media*; do
		[ -c "$_media" ] || continue
		_drv=$(media-ctl -d "$_media" -p 2>/dev/null |
		       awk '$1 == "driver" { print $2; exit }')
		[ "$_drv" = "$1" ] || continue
		if mc_node "$2" "$_media" >/dev/null 2>&1; then
			echo "$_media"
			return 0
		fi
	done

	return 1
}

# Print a field of 'v4l2-ctl --get-fmt-video' (single or multi-planar).
get_fmt()
{
	v4l2-ctl -d "$1" --get-fmt-video 2>/dev/null | awk -F': *' -v f="$2" '
		f == "sizeimage" && /Size Image/ { s += $2 }
		f == "size" && /Width\/Height/ { print $2; exit }
		f == "pixfmt" && /Pixel Format/ { gsub(/\x27/, "", $2); split($2, a, " "); print a[1]; exit }
		END { if (f == "sizeimage") print s }'
}

# frame_stats <log>: print "<frames> <dropped> <fps>" from the per-buffer
# lines of v4l2-ctl --verbose or yavta:
#   cap dqbuf: 1 seq:      1 bytesused: 2532992 ts: 5718.177000 ...
#   1 (1) [-] none 1 2532992 B 5736.240849 5736.240886 60.071 fps ...
frame_stats()
{
	awk '
		/^cap dqbuf:/ {
			for (i = 1; i < NF; i++) {
				if ($i == "seq:") seq = $(i + 1)
				if ($i == "ts:") ts = $(i + 1)
			}
			frame()
		}
		/^[0-9]+ \([0-9]+\) \[/ { seq = $5; ts = $8; frame() }
		function frame() {
			if (n > 0 && seq > last + 1) dropped += seq - last - 1
			if (n == 0) first = ts
			last = seq; lts = ts; n++
		}
		END {
			fps = (n > 1 && lts > first) ? (n - 1) / (lts - first) : 0
			printf "%d %d %.2f\n", n, dropped, fps
		}' "$1"
}

# capture_v4l2ctl <dev> <out dir> <log>: capture FRAMES frames, only write
# the last one to <out dir>/frame.bin.
capture_v4l2ctl()
{
	_cdev=$1
	_cframe="$2/frame.bin"
	_clog=$3

	# v4l2-ctl exit code is not reliable for streaming errors, the result
	# is checked from the captured frame instead.
	v4l2-ctl -d "$_cdev" \
		--set-fmt-video="width=${WIDTH},height=${HEIGHT},pixelformat=${PIXFMT}" \
		>>"$_clog" 2>&1 || return 1

	_got_size=$(get_fmt "$_cdev" size)
	_got_fmt=$(get_fmt "$_cdev" pixfmt)
	if [ "$_got_size" != "${WIDTH}/${HEIGHT}" ] || [ "$_got_fmt" != "$PIXFMT" ]; then
		echo "format mismatch: got ${_got_fmt} ${_got_size}," \
		     "expected ${PIXFMT} ${WIDTH}/${HEIGHT}" >>"$_clog"
		return 1
	fi

	$TIMEOUT_CMD "$TIMEOUT" v4l2-ctl -d "$_cdev" --stream-mmap --verbose \
		--stream-skip=$((FRAMES - 1)) --stream-count=1 \
		--stream-to="$_cframe" </dev/null >>"$_clog" 2>&1
	_crc=$?
	[ "$_crc" -eq 124 ] && echo "timeout after ${TIMEOUT}s" >>"$_clog"

	[ -s "$_cframe" ] || return 1

	set -- $(frame_stats "$_clog")
	if [ "$1" -ne "$FRAMES" ]; then
		echo "captured $1 frames, expected ${FRAMES}" >>"$_clog"
		return 1
	fi

	_size=$(wc -c <"$_cframe")
	_expected=$(get_fmt "$_cdev" sizeimage)
	if [ -n "$_expected" ] && [ "$_size" -ne "$_expected" ]; then
		echo "frame size ${_size}, expected ${_expected}" >>"$_clog"
		return 1
	fi
}

# yavta_format <dev> <fourcc>: print yavta's name of a fourcc, from the
# formats enumerated by the device, e.g. "Format 11: SRGGB10P (41415270)".
yavta_format()
{
	_hex=$(printf '%s' "$2" | od -An -tx1 | awk '{ print $4 $3 $2 $1 }')
	yavta --enum-formats "$1" 2>/dev/null |
		sed -n "s/.*Format [0-9]*: \([^ ]*\) (${_hex}).*/\1/p" | head -n 1
}

capture_yavta()
{
	_cdev=$1
	_clog=$3

	_yfmt=$(yavta_format "$_cdev" "$PIXFMT")
	if [ -z "$_yfmt" ]; then
		echo "format ${PIXFMT} not supported by ${_cdev}" >>"$_clog"
		return 1
	fi

	$TIMEOUT_CMD "$TIMEOUT" yavta -c"$FRAMES" --skip $((FRAMES - 1)) -n 4 \
		-f "$_yfmt" -s "${WIDTH}x${HEIGHT}" -F"$2/frame-#.bin" \
		"$_cdev" </dev/null >>"$_clog" 2>&1
	_crc=$?
	[ "$_crc" -eq 124 ] && echo "timeout after ${TIMEOUT}s" >>"$_clog"
	[ "$_crc" -eq 0 ] || return 1

	# "Captured 30 frames in 1.000000 seconds (30.000000 fps, ... B/s)."
	_line=$(grep 'Captured [0-9]* frames' "$_clog" | tail -n 1)
	_count=$(echo "$_line" | sed -n 's/.*Captured \([0-9]*\) frames.*/\1/p')
	if [ "$_count" != "$FRAMES" ]; then
		echo "captured ${_count:-0} frames, expected ${FRAMES}" >>"$_clog"
		return 1
	fi

	_last=$(ls "$2"/frame-*.bin 2>/dev/null | tail -n 1)
	[ -s "$_last" ] || return 1
	mv "$_last" "$2/frame.bin"
}

# Bits per pixel of the fourccs used for CAMSS raw/YUV capture.
fourcc_bpp()
{
	case "$1" in
	BA81 | GBRG | GRBG | RGGB | GREY) echo 8 ;;
	pBAA | pGAA | pgAA | pRAA | Y10P) echo 10 ;;
	pBCC | pGCC | pgCC | pRCC | Y12P) echo 12 ;;
	pBEE | pGEE | pgEE | pREE) echo 14 ;;
	UYVY | VYUY | YUYV | YVYU) echo 16 ;;
	esac
}

# hex_lines <file> <bytes per line>: print the file as lowercase hex, one
# line per <bytes per line>. basenc is much faster than od, when available.
hex_lines()
{
	if command -v basenc >/dev/null 2>&1; then
		basenc --base16 -w $(($2 * 2)) "$1" | tr 'A-F' 'a-f'
	else
		od -An -v -tx1 -w"$2" "$1" | tr -d ' '
	fi
}

# active_hex <frame> <dev>: print the active part of each line in hex,
# without the bytesperline padding, which depends on the platform.
active_hex()
{
	_bpl=$(v4l2-ctl -d "$2" --get-fmt-video 2>/dev/null |
	       awk -F': *' '/Bytes per Line/ { print $2; exit }')
	_bpp=$(fourcc_bpp "$PIXFMT")
	if [ -z "$_bpl" ] || [ -z "$_bpp" ]; then
		hex_lines "$1" "$(wc -c <"$1")"
		return
	fi

	_active=$(((WIDTH * _bpp + 7) / 8))
	hex_lines "$1" "$_bpl" | cut -c1-$((_active * 2))
}

# frame_digest <frame> <dev>: md5 of the active data, so that the same
# sensor/mode/test pattern gives the same digest on any CAMSS.
frame_digest()
{
	active_hex "$1" "$2" | md5sum | awk '{ print $1 }'
}

# frame_bytes_ok <frame> <dev> <bytes>: return 0 if the active data only
# contains the given bytes (hex, space separated). Print the first other.
frame_bytes_ok()
{
	_re=$(echo "$3" | tr 'A-F' 'a-f' | sed 's/^ *//; s/ *$//; s/  */|/g')
	_other=$(active_hex "$1" "$2" | fold -w 2 | grep -vxE "$_re" | head -n 1)
	[ -z "$_other" ] && return 0
	echo "$_other"
	return 1
}

# frame_to_pnm <frame> <dev> <out base>: write <out base>.ppm or .pgm, as
# plain (ASCII) PNM, so that awk does not have to output binary data.
# Print the file name, nothing if the format is not supported.
frame_to_pnm()
{
	_bpl=$(v4l2-ctl -d "$2" --get-fmt-video 2>/dev/null |
	       awk -F': *' '/Bytes per Line/ { print $2; exit }')
	[ -n "$_bpl" ] || return 0

	# Pixel layout: pack (bytes per group:pixels per group), type.
	case "$PIXFMT" in
	RGGB | GRBG | GBRG | BA81) _pack=1 ;;
	pRAA | pgAA | pGAA | pBAA) _pack=5 ;;
	pRCC | pgCC | pGCC | pBCC) _pack=3 ;;
	GREY) _pack=1 ;;
	Y10P) _pack=5 ;;
	UYVY | VYUY | YUYV | YVYU) _pack=yuv ;;
	*) return 0 ;;
	esac
	case "$PIXFMT" in
	RGGB | pRAA | pRCC) _order=RGGB ;;
	GRBG | pgAA | pgCC) _order=GRBG ;;
	GBRG | pGAA | pGCC) _order=GBRG ;;
	BA81 | pBAA | pBCC) _order=BGGR ;;
	GREY | Y10P) _order=GREY ;;
	*) _order=$PIXFMT ;;
	esac

	case "$_order" in
	GREY) _out="$3.pgm" ;;
	*) _out="$3.ppm" ;;
	esac

	# One hex line per image line. Packed RAW10 (RAW12) store the 8 MSBs
	# of 4 (2) pixels followed by a byte of LSBs, which is dropped. The
	# image is decimated to at most ~640 pixels wide, and only the sampled
	# bytes are decoded, to keep it fast.
	hex_lines "$1" "$_bpl" | LC_ALL=C awk -v w="$WIDTH" -v h="$HEIGHT" \
		-v pack="$_pack" -v order="$_order" '
	function clamp(v) { return v < 0 ? 0 : (v > 255 ? 255 : int(v)) }
	# Value of the i-th (1-based) byte of the line.
	function byte(i) { return hv[substr($0, 2 * i - 1, 2)] }
	# Byte index (1-based) of pixel x in a line.
	function px(x) {
		if (pack == 5) return x + int(x / 4) + 1
		if (pack == 3) return x + int(x / 2) + 1
		return x + 1
	}
	BEGIN {
		for (i = 0; i < 256; i++) hv[sprintf("%02x", i)] = i
		bayer = (order != "GREY" && pack != "yuv")
		# Units are Bayer quads, YUV macropixels or grey pixels.
		units = bayer ? int(w / 2) : (pack == "yuv" ? int(w / 2) : w)
		lines = bayer ? int(h / 2) : h
		max = (pack == "yuv") ? 320 : 640
		s = int((units + max - 1) / max)
		ow = int((units - 1) / s) + 1
		oh = int((lines - 1) / s) + 1
		if (pack == "yuv") ow *= 2
		printf "%s\n%d %d\n255\n", order == "GREY" ? "P2" : "P3", ow, oh
	}
	NR > h { exit }
	order == "GREY" {
		if ((NR - 1) % s) next
		for (x = 0; x < w; x += s) printf "%d\n", byte(px(x))
		next
	}
	pack == "yuv" {
		if ((NR - 1) % s) next
		# Y, U, V byte offsets in each 4 byte macropixel.
		if (order == "UYVY") { y0 = 2; y1 = 4; u = 1; v = 3 }
		else if (order == "VYUY") { y0 = 2; y1 = 4; u = 3; v = 1 }
		else if (order == "YUYV") { y0 = 1; y1 = 3; u = 2; v = 4 }
		else { y0 = 1; y1 = 3; u = 4; v = 2 }
		for (m = 0; m < units; m += s) {
			o = m * 4
			cb = byte(o + u) - 128; cr = byte(o + v) - 128
			for (k = 0; k < 2; k++) {
				yy = byte(o + (k ? y1 : y0))
				printf "%d %d %d\n", clamp(yy + 1.402 * cr),
					clamp(yy - 0.344 * cb - 0.714 * cr), clamp(yy + 1.772 * cb)
			}
		}
		next
	}
	# Bayer: a is the even line, b the odd line of each 2x2 quad.
	int((NR - 1) / 2) % s { next }
	NR % 2 == 1 { for (q = 0; q < units; q += s) { a0[q] = byte(px(2 * q)); a1[q] = byte(px(2 * q + 1)) }; next }
	{
		for (q = 0; q < units; q += s) {
			b0 = byte(px(2 * q)); b1 = byte(px(2 * q + 1))
			if (order == "RGGB") { r = a0[q]; g = a1[q] + b0; bl = b1 }
			else if (order == "BGGR") { bl = a0[q]; g = a1[q] + b0; r = b1 }
			else if (order == "GRBG") { r = a1[q]; g = a0[q] + b1; bl = b0 }
			else { bl = a1[q]; g = a0[q] + b1; r = b0 }
			# Buffered for the gains computed at the end.
			pr[np] = r; pg[np] = g / 2; pb[np] = bl; np++
			sr += r; sg += g / 2; sb += bl
		}
	}
	# Raw Bayer has no white balance: gray world gains, so that each
	# channel mean is at mid level, between 1x (never darken, e.g. a
	# test pattern is unchanged) and 8x.
	function gain(sum) {
		k = sum > 0 ? 110 * np / sum : 8
		return k < 1 ? 1 : (k > 8 ? 8 : k)
	}
	END {
		if (!bayer || !np) exit
		kr = gain(sr); kg = gain(sg); kb = gain(sb)
		for (i = 0; i < np; i++)
			printf "%d %d %d\n", clamp(pr[i] * kr), clamp(pg[i] * kg), clamp(pb[i] * kb)
	}' >"$_out" && echo "$_out"
}

# Return 0 if the file only contains zero bytes.
all_zeros()
{
	[ "$(tr -d '\000' <"$1" | head -c 1 | wc -c)" -eq 0 ]
}

dump_log()
{
	echo "---- $1 ----"
	cat "$1"
	echo "---- end of $1 ----"
}

# Run in a subshell, so that config variables and functions do not leak
# from one pipeline to the next.
run_pipeline()
{
	_conf=$1
	_p=$(sanitize_name "$(basename "$_conf" .conf)")
	_log="${LOG_DIR}/${_p}.log"
	_dir="${OUTPUT_DIR}/${_p}"

	VIDEO="" WIDTH="" HEIGHT="" PIXFMT="" FRAME_MD5="" FRAME_BYTES="" MAX_DROPPED=0
	CONF_DIR=$(cd "$(dirname "$_conf")" && pwd)
	MEDIA_DRIVER=$DEF_MEDIA_DRIVER
	FRAMES=$DEF_FRAMES
	setup() { :; }
	teardown() { :; }
	. "$_conf"

	if [ -z "$VIDEO" ] || [ -z "$WIDTH" ] || [ -z "$HEIGHT" ] || [ -z "$PIXFMT" ]; then
		warn "$_conf: VIDEO, WIDTH, HEIGHT and PIXFMT must be set"
		report_result "${_p}_setup" fail
		return
	fi

	info "pipeline ${_p}: ${VIDEO} ${PIXFMT} ${WIDTH}x${HEIGHT}, ${FRAMES} frames"
	mkdir -p "$_dir"
	: >"$_log"

	if ! MDEV=$(find_media "$MEDIA_DRIVER" "$VIDEO"); then
		warn "${_p}: no '${MEDIA_DRIVER}' media device with entity '${VIDEO}'"
		report_result "${_p}_setup" fail
		return
	fi
	DEV=$(mc_node "$VIDEO") || return
	info "${_p}: ${MDEV}, ${DEV}"

	# Start from a known state: disable all links. setup() runs in this
	# shell, so that it can set SETUP_UNSUPPORTED or adjust WIDTH/HEIGHT.
	SETUP_UNSUPPORTED=""
	if ! media-ctl -d "$MDEV" -r >>"$_log" 2>&1 ||
	   ! setup >>"$_log" 2>&1; then
		if [ -n "$SETUP_UNSUPPORTED" ]; then
			info "${_p}: $(grep '^unsupported:' "$_log" | tail -n 1)"
			report_result "${_p}_setup" skip
			report_result "${_p}_capture" skip
		else
			dump_log "$_log"
			report_result "${_p}_setup" fail
		fi
		teardown >>"$_log" 2>&1
		return
	fi
	media-ctl -d "$MDEV" -p >>"$_log" 2>&1
	report_result "${_p}_setup" pass

	case "$TOOL" in
	yavta) _capture=capture_yavta ;;
	*) _capture=capture_v4l2ctl ;;
	esac

	_failed=0
	if $_capture "$DEV" "$_dir" "$_log"; then
		report_result "${_p}_capture" pass
		if is_true "$SAVE_IMAGE"; then
			_img=$(frame_to_pnm "${_dir}/frame.bin" "$DEV" "${_dir}/frame")
			[ -n "$_img" ] && info "${_p}: sample image ${_img}"
		fi

		if all_zeros "${_dir}/frame.bin"; then
			report_result "${_p}_content" fail
			_failed=1
		else
			report_result "${_p}_content" pass
		fi
		# Always logged, to create reference digests.
		_md5=$(frame_digest "${_dir}/frame.bin" "$DEV")
		echo "frame digest: ${_md5}" >>"$_log"
		if [ -n "$FRAME_MD5" ]; then
			if [ "$_md5" = "$FRAME_MD5" ]; then
				report_result "${_p}_checksum" pass
			else
				echo "expected md5: ${FRAME_MD5}" >>"$_log"
				report_result "${_p}_checksum" fail
				_failed=1
			fi
		fi

		if [ -n "$FRAME_BYTES" ]; then
			if _other=$(frame_bytes_ok "${_dir}/frame.bin" "$DEV" "$FRAME_BYTES"); then
				report_result "${_p}_bytes" pass
			else
				echo "frame byte 0x${_other}, expected only: ${FRAME_BYTES}" >>"$_log"
				report_result "${_p}_bytes" fail
				_failed=1
			fi
		fi

		# shellcheck disable=SC2046
		set -- $(frame_stats "$_log")
		if [ "$2" -le "$MAX_DROPPED" ]; then
			report_result "${_p}_dropped" pass "$2" frames
		else
			report_result "${_p}_dropped" fail "$2" frames
			_failed=1
		fi
		[ "$1" -gt 1 ] && report_result "${_p}_fps" pass "$3" fps
	else
		report_result "${_p}_capture" fail
		report_result "${_p}_content" skip
		[ -n "$FRAME_MD5" ] && report_result "${_p}_checksum" skip
		[ -n "$FRAME_BYTES" ] && report_result "${_p}_bytes" skip
		_failed=1
	fi

	teardown >>"$_log" 2>&1 || warn "${_p}: teardown failed"

	if [ "$VERBOSE" = "1" ] || [ "$_failed" -eq 1 ]; then
		dump_log "$_log"
	fi
}

main()
{
	create_out_dir

	for _t in media-ctl v4l2-ctl; do
		if ! command -v "$_t" >/dev/null 2>&1; then
			warn "$_t not found, install v4l-utils"
			report_result camss-capture skip
			exit 0
		fi
	done

	case "$TOOL" in
	v4l2-ctl | yavta) ;;
	*) error_msg "unknown capture tool '$TOOL'" ;;
	esac
	command -v "$TOOL" >/dev/null 2>&1 || error_msg "$TOOL not found"

	TIMEOUT_CMD=""
	command -v timeout >/dev/null 2>&1 && TIMEOUT_CMD=timeout

	configs=$(list_configs)
	[ -n "$configs" ] || error_msg "no *.conf in '$CONFIG'"

	for conf in $configs; do
		(run_pipeline "$conf")
	done

	if [ "${QUIET:-0}" = 1 ]; then
		! grep -qE ' fail( |$)' "$RESULT_FILE"
	else
		print_summary
	fi
}

main
