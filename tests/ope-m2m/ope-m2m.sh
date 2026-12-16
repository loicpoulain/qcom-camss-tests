#!/bin/sh
#
# Functional tests of the CAMSS Offline Processing Engine (OPE), using the
# camss-isp-m2m tool to push frames through the engine.
#
# Test cases are grouped (simple, formats, scaling, crop, compose, colorbar,
# params, pipeline, stress) and each one is reported as its own result. A
# case passes when:
#   - camss-isp-m2m exits successfully and processes all requested frames,
#   - no OPE error or kernel warning is logged while it runs,
#   - the average processing time per frame is plausible for the hardware
#     (a job failing immediately completes much faster than the engine can
#     process the frame).
#
# camss-isp-m2m fails when a frame is completed with an error. Builds older
# than 2026-12-16 do not check it, the last two checks also catch frames
# failed by the driver in that case.
#
# The colorbar group also checks the processed pixels: a Bayer colour bar
# image is generated and the Y/Cb/Cr value at the centre of each bar is
# compared with the one the default ISP configuration produces.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "${SCRIPT_DIR}/../../lib/common.sh"

M2M_BIN=""
FRAMES=10
TEST_GROUPS="simple,formats,scaling,crop,compose,colorbar,params,pipeline"
TIMEOUT=120
STRESS_DURATION=30
SAVE_IMAGE=true
# Fastest the engine can go, in pixels per second (580 MP/s), with a margin.
MAX_PIXEL_RATE=580000000
LATENCY_MARGIN=0.8

usage()
{
	cat <<EOF
Usage: $0 [options]

  -b PATH     camss-isp-m2m binary. Default: the prebuilt one in
              bin/<arch>/ of this repository, then camss-isp-m2m from PATH.
  -n FRAMES   Frames per test case. Default: ${FRAMES}
  -g GROUPS   Comma separated list of test groups to run, among simple,
              formats, scaling, crop, compose, colorbar, params, pipeline
              and stress, or 'all'. Default: ${TEST_GROUPS}
  -T SECS     Duration of the stress test. Default: ${STRESS_DURATION}
  -i BOOL     Save the colour bar input and output frames as PGM/PPM.
              Default: ${SAVE_IMAGE}
  -t SECS     Timeout for each test case. Default: ${TIMEOUT}
  -o DIR      Output directory. Default: output/ope-m2m
  -v          Verbose, always print the full test case logs.
  -h          Show this help.
EOF
	exit "${1:-0}"
}

while getopts "b:n:g:T:i:t:o:vh" opt; do
	case "$opt" in
	b) M2M_BIN=$OPTARG ;;
	n) FRAMES=$OPTARG ;;
	g) TEST_GROUPS=$OPTARG ;;
	T) STRESS_DURATION=$OPTARG ;;
	i) SAVE_IMAGE=$OPTARG ;;
	t) TIMEOUT=$OPTARG ;;
	o) OUTPUT_DIR=$OPTARG ;;
	v) VERBOSE=1 ;;
	h) usage 0 ;;
	*) usage 1 ;;
	esac
done


for _v in "$FRAMES" "$TIMEOUT" "$STRESS_DURATION"; do
	case "$_v" in
	'' | *[!0-9]*) error_msg "invalid number '$_v'" ;;
	esac
done

[ "$TEST_GROUPS" = "all" ] && TEST_GROUPS="simple,formats,scaling,crop,compose,colorbar,params,pipeline,stress"

group_selected()
{
	case ",${TEST_GROUPS}," in
	*",$1,"*) return 0 ;;
	*) return 1 ;;
	esac
}

# Test cases: <group> <name> <camss-isp-m2m arguments>
#
# -s input size, -S output size, -c input crop, -C output compose,
# -f/-F input/output fourcc. Widths above 336 pixels are split in stripes.
test_cases()
{
	cat <<'EOF'
simple 100x100 -s 100x100
simple 336x256_1stripe -s 336x256
simple 344x256_2stripes -s 344x256
simple 640x480 -s 640x480
simple 1280x720 -s 1280x720
simple 1920x1080 -s 1920x1080
simple 3840x2160 -s 3840x2160
simple in_BGGR -s 640x480 -f BGGR
simple in_GBRG -s 640x480 -f GBRG
simple in_GRBG -s 640x480 -f GRBG
simple in_RG10P -s 640x480 -f RG10P
simple in_BG10P -s 640x480 -f BG10P
simple in_RG10P_1920x1080 -s 1920x1080 -f RG10P
simple out_NV21 -s 640x480 -F NV21
simple out_NV16 -s 640x480 -F NV16
simple out_NV61 -s 640x480 -F NV61
simple out_NV24 -s 640x480 -F NV24
simple out_GREY -s 640x480 -F GREY
simple out_NV24_1920x1080 -s 1920x1080 -F NV24
scaling 640x480_to_320x240 -s 640x480 -S 320x240
scaling 1920x1080_to_1280x720 -s 1920x1080 -S 1280x720
scaling 1920x1080_to_1366x768 -s 1920x1080 -S 1366x768
scaling 1920x1080_to_640x360 -s 1920x1080 -S 640x360
scaling 3840x2160_to_1920x1080 -s 3840x2160 -S 1920x1080
scaling 3840x2160_to_160x90 -s 3840x2160 -S 160x90
scaling 1920x1080_to_960x540_NV24 -s 1920x1080 -S 960x540 -F NV24
scaling 1920x1080_to_960x540_RG10P -s 1920x1080 -S 960x540 -f RG10P
crop 1920x1080_tl_1280x720 -s 1920x1080 -c 0,0,1280x720
crop 1920x1080_center_1280x720 -s 1920x1080 -c 320,180,1280x720
crop 1920x1080_br_960x540 -s 1920x1080 -c 960,540,960x540
crop 1920x1080_small_200x100 -s 1920x1080 -c 100,100,200x100
crop 1920x1080_center_to_640x360 -s 1920x1080 -c 320,180,1280x720 -S 640x360
crop 640x480_RG10P_center -s 640x480 -f RG10P -c 64,48,512x384
compose 1920x1080_in_1920x1080_tl -s 1280x720 -S 1920x1080 -C 0,0,1280x720
compose 1920x1080_in_1920x1080_center -s 1280x720 -S 1920x1080 -C 320,180,1280x720
compose scaled_960x540_tl -s 1920x1080 -S 1920x1080 -C 0,0,960x540
compose scaled_960x540_br -s 1920x1080 -S 1920x1080 -C 960,540,960x540
compose crop_and_compose -s 1920x1080 -c 320,180,1280x720 -S 1920x1080 -C 320,180,640x360
params default -s 640x480 -p
params default_1920x1080 -s 1920x1080 -p
params random -s 1920x1080 -R
params full_every_frame -s 1920x1080 -A
params gamma_identity -s 640x480 -P identity
params gamma_curve -s 640x480 -P curve
params gamma_invert -s 640x480 -P invert
params gamma_zero -s 640x480 -P zero
params gamma_max -s 640x480 -P max
params gamma_random -s 640x480 -P random
pipeline depth1 -s 1920x1080 -d 1
pipeline depth2 -s 1920x1080 -d 2
pipeline depth3 -s 1920x1080 -d 3
pipeline depth3_params -s 1920x1080 -d 3 -R
pipeline framerate_30 -s 1920x1080 -r 30
EOF
}

IN_FORMATS="RGGB BGGR GBRG GRBG RG10P BG10P GB10P GR10P"
OUT_FORMATS="NV12 NV21 NV16 NV61 NV24 GREY"

# Every input format with every output format.
format_cases()
{
	for _fc_in in $IN_FORMATS; do
		for _fc_out in $OUT_FORMATS; do
			echo "formats ${_fc_in}_${_fc_out} -s 640x480 -f ${_fc_in} -F ${_fc_out}"
		done
	done
}

# Colour bar cases:
# <name> <width> <height> <in fourcc> <out fourcc> <crop x> <crop width> <out width> <out height> <levels>
# The crop always covers the full height. Widths are multiples of 32 so that
# 8-bit and 10-bit packed lines need no padding. Levels are "norm" (bars at
# 24 and 180, away from clipping) or "full" (bars at 0 and 255, checks that
# the output covers the full range).
colorbar_cases()
{
	for _cc_in in $IN_FORMATS; do
		echo "in_${_cc_in} 1024 64 ${_cc_in} NV12 0 1024 1024 64 norm"
	done
	for _cc_out in $OUT_FORMATS; do
		[ "$_cc_out" = "NV12" ] && continue
		echo "out_${_cc_out} 1024 64 RGGB ${_cc_out} 0 1024 1024 64 norm"
	done
	cat <<'EOF'
1stripe_320 320 64 RGGB NV12 0 320 320 64 norm
2stripes_352 352 64 RGGB NV12 0 352 352 64 norm
crop_middle 1024 64 RGGB NV12 256 512 512 64 norm
crop_offset 1024 64 RGGB NV12 128 768 768 64 norm
scale_2to1 1024 64 RGGB NV12 0 1024 512 32 norm
scale_3to1 1024 64 RGGB NV12 0 1024 320 32 norm
scale_4to3 1024 64 RGGB NV12 0 1024 768 48 norm
scale_2to1_NV24 1024 64 RGGB NV24 0 1024 512 32 norm
scale_2to1_RG10P 1024 64 RG10P NV12 0 1024 512 32 norm
crop_and_scale 1024 64 RGGB NV12 256 512 256 32 norm
full_RGGB 1024 64 RGGB NV12 0 1024 1024 64 full
full_RG10P 1024 64 RG10P NV12 0 1024 1024 64 full
full_NV24 1024 64 RGGB NV24 0 1024 1024 64 full
full_GREY 1024 64 RGGB GREY 0 1024 1024 64 full
full_scale_2to1 1024 64 RGGB NV12 0 1024 512 32 full
tall_640x480 640 480 RGGB NV12 0 640 640 480 norm
EOF
}

# Bars, left to right: white, yellow, cyan, green, magenta, red, blue,
# black. Without params, the OPE applies a white balance gain of 1.5 to red
# and blue and 1.0 to green, so red and blue are generated at 2/3 of the
# green level: every channel is then at the same on/off level after white
# balance (gon/goff for green, rbon/rboff for red and blue).
# Prints one Bayer line (row parity p) as printf octal escapes.
CB_GEN_AWK='BEGIN {
	split("1 1 0 0 1 1 0 0", R); split("1 1 1 1 0 0 0 0", G); split("1 0 1 0 1 0 1 0", B)
	n = 0
	for (x = 0; x < W; x++) {
		bar = int(x * 8 / W) + 1
		c = substr(pat, p * 2 + (x % 2) + 1, 1)
		if (c == "G")
			v = G[bar] ? gon : goff
		else if (c == "R")
			v = R[bar] ? rbon : rboff
		else
			v = B[bar] ? rbon : rboff
		# 10-bit packed: 4 pixels in 5 bytes, the 2 LSBs of each are 0.
		printf "\\%03o", v
		if (bits == 10 && ++n == 4) {
			printf "\\000"
			n = 0
		}
	}
}'

# Channel levels after white balance, for the checker.
cb_on()
{
	[ "$1" = "full" ] && echo 255 || echo 180
}

cb_off()
{
	[ "$1" = "full" ] && echo 0 || echo 24
}

# gen_colorbar <file> <width> <height> <fourcc> <levels>
# Sets CB_BPL to the bytes per line of the generated image.
gen_colorbar()
{
	case "$4" in
	RGGB | RG10P) _gc_pat=RGGB ;;
	BGGR | BG10P) _gc_pat=BGGR ;;
	GBRG | GB10P) _gc_pat=GBRG ;;
	GRBG | GR10P) _gc_pat=GRBG ;;
	*) return 1 ;;
	esac
	case "$4" in
	*10P) _gc_bits=10 CB_BPL=$(($2 * 5 / 4)) ;;
	*) _gc_bits=8 CB_BPL=$2 ;;
	esac
	case "$5" in
	full) _gc_lv="-v gon=255 -v goff=0 -v rbon=170 -v rboff=0" ;;
	*) _gc_lv="-v gon=180 -v goff=24 -v rbon=120 -v rboff=16" ;;
	esac

	# shellcheck disable=SC2086
	_gc_even=$(awk -v W="$2" -v pat="$_gc_pat" -v bits="$_gc_bits" -v p=0 $_gc_lv "$CB_GEN_AWK")
	# shellcheck disable=SC2086
	_gc_odd=$(awk -v W="$2" -v pat="$_gc_pat" -v bits="$_gc_bits" -v p=1 $_gc_lv "$CB_GEN_AWK")

	_gc_y=0
	while [ "$_gc_y" -lt "$3" ]; do
		# The lines are printf escapes generated above.
		# shellcheck disable=SC2059
		printf "$_gc_even"
		# shellcheck disable=SC2059
		printf "$_gc_odd"
		_gc_y=$((_gc_y + 2))
	done >"$1"
}

# awk helpers to read single lines of an output frame, so that large frames
# are never loaded in memory. Variables: file, fmt, bpl, Ho.
CB_FRAME_AWK='
# Read <n> bytes at <off> of file into a[0..n-1].
function readbytes(off, n, a,    cmd, l, f, m, i, k) {
	split("", a)
	cmd = "od -An -v -tu1 -j " off " -N " n " \"" file "\""
	k = 0
	while ((cmd | getline l) > 0) {
		m = split(l, f, " ")
		for (i = 1; i <= m; i++)
			a[k++] = f[i]
	}
	close(cmd)
	return k
}

# Read output line y: luma into Y[], chroma into C[] (empty for GREY).
function readline(y) {
	readbytes(y * bpl, bpl, Y)
	split("", C)
	if (fmt == "NV12" || fmt == "NV21")
		readbytes(bpl * Ho + int(y / 2) * bpl, bpl, C)
	else if (fmt == "NV16" || fmt == "NV61")
		readbytes(bpl * Ho + y * bpl, bpl, C)
	else if (fmt == "NV24")
		readbytes(bpl * Ho + y * 2 * bpl, 2 * bpl, C)
}

# Set cb/cr for pixel x of the current line.
function chroma(x,    i) {
	cb = 128; cr = 128
	if (fmt == "NV24")
		i = 2 * x
	else
		i = x - x % 2
	if (fmt == "NV12" || fmt == "NV16" || fmt == "NV24") {
		cb = C[i]; cr = C[i + 1]
	} else if (fmt == "NV21" || fmt == "NV61") {
		cr = C[i]; cb = C[i + 1]
	}
}
'

# Check the colour of each bar on the top, middle and bottom lines of an
# output frame. Bars cut by the crop, or too close to its edges, are not
# checked. Variables: file, fmt, bpl, Ho, Wo, W, x0, cw, on, off, ytol, ctol.
#
# Expected values follow the CLC_CHROMA_ENHAN model documented in the uAPI
# (camss-config.h), with the driver default coefficients in Q8: BT.601 full
# range, with equal positive and negative coefficients. They are clamped to
# the 8-bit range, which the full level bars reach.
CB_CHECK_AWK=$CB_FRAME_AWK'
function clamp(v) {
	return v < 0 ? 0 : (v > 255 ? 255 : v)
}

BEGIN {
	split("1 1 0 0 1 1 0 0", R); split("1 1 1 1 0 0 0 0", G); split("1 0 1 0 1 0 1 0", B)
	split("white yellow cyan green magenta red blue black", name)
	margin = 16
	checked = 0; bad = 0

	# Even lines, so that 4:2:0 chroma lines are not shared with a
	# neighbour line outside the frame.
	nrows = 0
	for (k = 0; k < 3; k++) {
		y = (k == 0) ? 2 : (k == 1) ? int(Ho / 2) : Ho - 2
		y -= y % 2
		if (y < 0 || y >= Ho || (nrows && y == rows[nrows - 1]))
			continue
		rows[nrows++] = y
	}

	for (k = 0; k < nrows; k++) {
		yo = rows[k]
		readline(yo)
		for (b = 1; b <= 8; b++) {
			xc = (b - 0.5) * W / 8
			if (xc < x0 + margin || xc > x0 + cw - margin)
				continue
			xo = int((xc - x0) * Wo / cw); xo -= xo % 2

			r = R[b] ? on : off; g = G[b] ? on : off; bl = B[b] ? on : off
			ey = clamp((77 * r + 150 * g + 29 * bl) / 256)
			t = (bl - g) - 86 / 256 * (r - g)
			ecb = clamp(128 + 128 / 256 * t)
			t = (r - g) - 42 / 256 * (bl - g)
			ecr = clamp(128 + 128 / 256 * t)

			yv = Y[xo]
			chroma(xo)
			if (fmt == "GREY") {
				ecb = 128; ecr = 128
			}

			ok = (yv - ey <= ytol && ey - yv <= ytol && cb - ecb <= ctol && ecb - cb <= ctol &&
			      cr - ecr <= ctol && ecr - cr <= ctol)
			printf "  %-8s y=%-5d x=%-5d Y=%3d (%3d) Cb=%3d (%3d) Cr=%3d (%3d) %s\n",
			       name[b], yo, xo, yv, ey, cb, ecb, cr, ecr, ok ? "ok" : "MISMATCH"
			checked++
			if (!ok)
				bad++
		}
	}

	if (checked < 3 * nrows) {
		printf "  only %d bars checked\n", checked
		exit 1
	}
	exit bad ? 1 : 0
}'

# Convert an output frame to a binary PPM (P6) for viewing, or to a PGM (P5)
# for GREY frames, one line at a time. Prints one image line per output line
# as printf octal escapes. Uses the BT.601 full range inverse.
CB_PPM_AWK=$CB_FRAME_AWK'
function clamp8(v) {
	return v < 0 ? 0 : (v > 255 ? 255 : int(v + 0.5))
}

BEGIN {
	for (y = 0; y < Ho; y++) {
		readline(y)
		line = ""
		for (x = 0; x < Wo; x++) {
			yv = Y[x]
			if (fmt == "GREY") {
				line = line sprintf("\\%03o", yv)
				continue
			}
			chroma(x)
			r = clamp8(yv + 1.402 * (cr - 128))
			g = clamp8(yv - 0.344136 * (cb - 128) - 0.714136 * (cr - 128))
			b = clamp8(yv + 1.772 * (cb - 128))
			line = line sprintf("\\%03o\\%03o\\%03o", r, g, b)
		}
		print line
	}
}'

# yuv_to_ppm <yuv file> <fourcc> <width> <height> <bpl> <ppm/pgm file>
yuv_to_ppm()
{
	_yp_magic=P6
	[ "$2" = "GREY" ] && _yp_magic=P5
	{
		printf '%s\n%s %s\n255\n' "$_yp_magic" "$3" "$4"
		awk -v file="$1" -v Wo="$3" -v Ho="$4" -v bpl="$5" -v fmt="$2" "$CB_PPM_AWK" </dev/null |
			while IFS= read -r _yp_line; do
				# shellcheck disable=SC2059
				printf "$_yp_line"
			done
	} >"$6"
}

# raw_to_pgm <raw file> <width> <height> <fourcc> <pgm file>
# Renders a Bayer image as greyscale, 10-bit packed lines are unpacked.
raw_to_pgm()
{
	{
		printf 'P5\n%s %s\n255\n' "$2" "$3"
		case "$4" in
		*10P) _rp_skip=5 ;;
		*) _rp_skip=0 ;;
		esac
		# Drop every 5th byte (packed LSBs) for 10-bit formats.
		od -An -v -tu1 "$1" |
			awk -v skip="$_rp_skip" -v W="$2" '{
				for (i = 1; i <= NF; i++) {
					if (skip && ++k == skip) {
						k = 0
						continue
					}
					line = line sprintf("\\%03o", $i)
					if (++x == W) {
						print line
						line = ""
						x = 0
					}
				}
			}' |
			while IFS= read -r _rp_line; do
				# shellcheck disable=SC2059
				printf "$_rp_line"
			done
	} >"$5"
}

# Tolerance on Y and on Cb/Cr: fixed-point rounding, and demosaic or scaling
# near the sampled points, move values by a few codes.
CB_Y_TOL=4
CB_C_TOL=4

# run_colorbar <name> <width> <height> <in> <out> <crop x> <crop width> <out width> <out height> [levels]
run_colorbar()
{
	_cb_name=$(sanitize_name "ope_colorbar_$1")
	_cb_w=$2 _cb_h=$3 _cb_in=$4 _cb_out=$5 _cb_x0=$6 _cb_cw=$7 _cb_wo=$8 _cb_ho=$9
	shift 9
	_cb_lv=${1:-norm}
	# Log in logs/, generated and processed frames in <output>/<case>/, as
	# for the capture tests.
	_cb_log="${LOG_DIR}/${_cb_name}.log"
	_cb_dir="${OUTPUT_DIR}/${_cb_name}"
	_cb_src="${_cb_dir}/input.bin"
	_cb_dst="${_cb_dir}/frame.bin"
	rm -rf "$_cb_dir"
	mkdir -p "$_cb_dir" || error_msg "cannot create $_cb_dir"

	if ! gen_colorbar "$_cb_src" "$_cb_w" "$_cb_h" "$_cb_in" "$_cb_lv"; then
		warn "${_cb_name}: cannot generate a ${_cb_in} image"
		report_result "$_cb_name" fail
		return
	fi

	set -- -s "${_cb_w}x${_cb_h}" -f "$_cb_in" -F "$_cb_out" -b "$CB_BPL" \
		-i "$_cb_src" -o "$_cb_dst" -n 3
	[ "$_cb_x0" -ne 0 ] || [ "$_cb_cw" -ne "$_cb_w" ] &&
		set -- "$@" -c "${_cb_x0},0,${_cb_cw}x${_cb_h}"
	# Give the compose explicitly: camss-isp-m2m builds before 2026-12-16
	# default it to the crop size even when an output size is requested.
	[ "$_cb_wo" -ne "$_cb_cw" ] || [ "$_cb_ho" -ne "$_cb_h" ] &&
		set -- "$@" -S "${_cb_wo}x${_cb_ho}" -C "0,0,${_cb_wo}x${_cb_ho}"

	info "${_cb_name}: camss-isp-m2m $*"

	rm -f "$_cb_dst"
	klog_mark "$_cb_name"
	if [ -n "$TIMEOUT_CMD" ]; then
		$TIMEOUT_CMD "$TIMEOUT" "$M2M_BIN" "$@" </dev/null >"$_cb_log" 2>&1
	else
		"$M2M_BIN" "$@" </dev/null >"$_cb_log" 2>&1
	fi
	_cb_rc=$?
	_cb_klog=$(klog_since "$_cb_name" | klog_errors)

	check_run "$_cb_rc" "$_cb_log" 3
	_cb_res=$CHECK_RESULT

	if [ -n "$_cb_klog" ]; then
		warn "${_cb_name}: kernel errors logged"
		echo "$_cb_klog" | head -n 20 | sed 's/^/    /'
		_cb_res=fail
	fi

	if [ "$_cb_res" = "pass" ]; then
		# "  Output  /dev/video3  1024x64 NV12  bpl=1024  size=98304"
		_cb_obpl=$(sed -nE 's/^[[:space:]]*Output[[:space:]].*bpl=([0-9]+).*/\1/p' "$_cb_log" | head -n 1)
		if [ ! -s "$_cb_dst" ] || [ -z "$_cb_obpl" ]; then
			warn "${_cb_name}: no output frame"
			_cb_res=fail
		elif ! awk -v file="$_cb_dst" -v W="$_cb_w" -v x0="$_cb_x0" -v cw="$_cb_cw" \
			    -v Wo="$_cb_wo" -v Ho="$_cb_ho" -v bpl="$_cb_obpl" -v fmt="$_cb_out" \
			    -v on="$(cb_on "$_cb_lv")" -v off="$(cb_off "$_cb_lv")" \
			    -v ytol="$CB_Y_TOL" -v ctol="$CB_C_TOL" "$CB_CHECK_AWK" \
			    </dev/null >>"$_cb_log"; then
			warn "${_cb_name}: unexpected colours"
			_cb_res=fail
		fi
	fi

	# Images for human inspection, also kept for failed cases.
	_cb_obpl=$(sed -nE 's/^[[:space:]]*Output[[:space:]].*bpl=([0-9]+).*/\1/p' "$_cb_log" | head -n 1)
	if is_true "$SAVE_IMAGE"; then
		raw_to_pgm "$_cb_src" "$_cb_w" "$_cb_h" "$_cb_in" "${_cb_dir}/input.pgm"
		if [ -s "$_cb_dst" ] && [ -n "$_cb_obpl" ]; then
			_cb_img="${_cb_dir}/frame.ppm"
			[ "$_cb_out" = "GREY" ] && _cb_img="${_cb_dir}/frame.pgm"
			yuv_to_ppm "$_cb_dst" "$_cb_out" "$_cb_wo" "$_cb_ho" "$_cb_obpl" "$_cb_img"
			echo "images: ${_cb_dir}/input.pgm ${_cb_img}" >>"$_cb_log"
		fi
	fi
	if [ -s "$_cb_dst" ] && [ -n "$_cb_obpl" ]; then
		_cb_pixfmt=$(echo "$_cb_out" | tr 'A-Z' 'a-z')
		[ "$_cb_pixfmt" = "grey" ] && _cb_pixfmt=gray
		echo "raw: ffplay -f rawvideo -pixel_format ${_cb_pixfmt} -video_size ${_cb_obpl}x${_cb_ho} ${_cb_dst}" >>"$_cb_log"
	fi

	if [ "$VERBOSE" = "1" ] || [ "$_cb_res" != "pass" ]; then
		echo "---- ${_cb_log} ----"
		grep -v -E 'VA=0x|^[[:space:]]*seq=' "$_cb_log"
		echo "---- end of ${_cb_log} ----"
	fi

	report_result "$_cb_name" "$_cb_res"
}

# Kernel log handling. When /dev/kmsg is writable (root), a marker is
# written before each case so that its messages can be isolated even if the
# log buffer wraps; otherwise the number of log lines is used.
KLOG=""

klog_mark()
{
	[ -z "$KLOG" ] && return 0

	if [ "$KLOG" = "kmsg" ]; then
		echo "ope-m2m[$$]: start $1" >/dev/kmsg
	else
		KLOG_LINES=$(dmesg | wc -l)
	fi
}

klog_since()
{
	if [ "$KLOG" = "kmsg" ]; then
		# Lines after the last marker of this case and run: markers of
		# earlier runs, and of cases whose name is a prefix of this one,
		# must not match.
		dmesg | awk -v m="ope-m2m[$$]: start $1" '
			length($0) >= length(m) && substr($0, length($0) - length(m) + 1) == m {
				buf = ""
				found = 1
				next
			}
			found { buf = buf $0 "\n" }
			END { printf "%s", buf }'
	elif [ "$KLOG" = "lines" ]; then
		dmesg | tail -n "+$((KLOG_LINES + 1))"
	fi
}

# Kernel messages failing a test case: OPE errors and kernel splats. The
# OPP clamping message is expected at high resolutions and is not an error.
klog_errors()
{
	grep -E 'qcom-camss-ope|WARNING:|BUG:|Oops|Call trace|Unable to handle' |
		grep -v -E 'exceeds hardware limit|out-of-tree module'
}

# run_case <group> <name> <args...>
run_case()
{
	_group=$1
	_name=$(sanitize_name "ope_${1}_${2}")
	shift 2
	_log="${LOG_DIR}/${_name}.log"

	info "${_name}: camss-isp-m2m $* -n ${FRAMES}"

	klog_mark "$_name"
	if [ -n "$TIMEOUT_CMD" ]; then
		$TIMEOUT_CMD "$TIMEOUT" "$M2M_BIN" "$@" -n "$FRAMES" </dev/null >"$_log" 2>&1
	else
		"$M2M_BIN" "$@" -n "$FRAMES" </dev/null >"$_log" 2>&1
	fi
	_rc=$?
	_klog=$(klog_since "$_name" | klog_errors)

	check_run "$_rc" "$_log" "$FRAMES"
	_res=$CHECK_RESULT

	if [ -n "$_klog" ]; then
		warn "${_name}: kernel errors logged"
		echo "$_klog" | head -n 20 | sed 's/^/    /'
		_res=fail
	fi

	if [ "$VERBOSE" = "1" ] || [ "$_res" != "pass" ]; then
		echo "---- ${_log} ----"
		cat "$_log"
		echo "---- end of ${_log} ----"
	fi

	report_result "$_name" "$_res" ${CHECK_FPS:+"$CHECK_FPS" fps}
}

# check_run <exit code> <log> <expected frames>
# Sets CHECK_RESULT (pass/fail) and CHECK_FPS (throughput, may be empty).
check_run()
{
	_cr_log=$2
	CHECK_RESULT=fail
	CHECK_FPS=""

	if [ "$1" -eq 124 ]; then
		warn "timeout after ${TIMEOUT}s"
		return
	fi
	if [ "$1" -ne 0 ]; then
		warn "camss-isp-m2m failed (exit code $1)"
		return
	fi

	# "  Throughput   10 frames   568.6 fps"
	set -- $(sed -nE 's/^[[:space:]]*Throughput[[:space:]]+([0-9]+) frames[[:space:]]+([0-9.]+) fps.*/\1 \2/p' "$2" | tail -n 1) "$3"
	if [ $# -ne 3 ]; then
		warn "no throughput reported"
		return
	fi
	CHECK_FPS=$2
	if [ "$1" -lt "$3" ]; then
		warn "only $1 of $3 frames processed"
		return
	fi

	check_latency "$_cr_log" || return

	CHECK_RESULT=pass
}

# Fail when frames are processed faster than the engine can, i.e. when jobs
# complete without running. The pixel count is the input crop, as reported
# by camss-isp-m2m ("proc crop:    WxH+X+Y").
check_latency()
{
	_crop=$(sed -nE 's/^[[:space:]]*proc crop:[[:space:]]+([0-9]+)x([0-9]+).*/\1 \2/p' "$1" | head -n 1)
	_avg=$(sed -nE 's/^[[:space:]]*Proc latency.*avg=([0-9.]+) ms.*/\1/p' "$1" | tail -n 1)

	if [ -z "$_crop" ] || [ -z "$_avg" ]; then
		warn "no crop or latency reported, skipping latency check"
		return 0
	fi

	# shellcheck disable=SC2086
	echo $_crop $_avg | awk -v rate="$MAX_PIXEL_RATE" -v margin="$LATENCY_MARGIN" '{
		min = $1 * $2 / rate * 1000 * margin
		if ($3 < min) {
			printf "WARNING: average latency %.3f ms below %.3f ms for %dx%d, frames were not processed\n", $3, min, $1, $2 > "/dev/stderr"
			exit 1
		}
	}'
}

run_stress()
{
	_name=ope_stress_random_params
	_log="${LOG_DIR}/${_name}.log"

	info "${_name}: camss-isp-m2m -s 1920x1080 -d 3 -R -T ${STRESS_DURATION}"

	klog_mark "$_name"
	if [ -n "$TIMEOUT_CMD" ]; then
		$TIMEOUT_CMD "$((STRESS_DURATION + TIMEOUT))" "$M2M_BIN" -s 1920x1080 -d 3 -R \
			-T "$STRESS_DURATION" </dev/null >"$_log" 2>&1
	else
		"$M2M_BIN" -s 1920x1080 -d 3 -R -T "$STRESS_DURATION" </dev/null >"$_log" 2>&1
	fi
	_rc=$?
	_klog=$(klog_since "$_name" | klog_errors)

	# At least one frame per second is expected over the whole run.
	check_run "$_rc" "$_log" "$STRESS_DURATION"
	_res=$CHECK_RESULT
	if [ -n "$_klog" ]; then
		warn "${_name}: kernel errors logged"
		echo "$_klog" | head -n 20 | sed 's/^/    /'
		_res=fail
	fi

	if [ "$VERBOSE" = "1" ] || [ "$_res" != "pass" ]; then
		echo "---- ${_log} ----"
		tail -n 30 "$_log"
		echo "---- end of ${_log} ----"
	fi

	report_result "$_name" "$_res" ${CHECK_FPS:+"$CHECK_FPS" fps}
}

find_m2m_bin()
{
	if [ -n "$M2M_BIN" ]; then
		[ -x "$M2M_BIN" ] && return 0
		return 1
	fi

	# Prefer the prebuilt static binary, so results do not depend on the
	# tool version installed on the image.
	M2M_BIN="${SCRIPT_DIR}/../../bin/$(uname -m)/camss-isp-m2m"
	[ -x "$M2M_BIN" ] && return 0

	M2M_BIN=$(command -v camss-isp-m2m 2>/dev/null)
	[ -n "$M2M_BIN" ]
}

ope_media_device()
{
	command -v media-ctl >/dev/null 2>&1 || return 1

	for _m in /dev/media*; do
		[ -c "$_m" ] || continue
		if media-ctl -d "$_m" -p 2>/dev/null | grep -q -E '^driver[[:space:]]+qcom-camss-ope$'; then
			echo "$_m"
			return 0
		fi
	done

	return 1
}

main()
{
	create_out_dir
	mkdir -p "$LOG_DIR" || error_msg "cannot create $LOG_DIR"

	if ! find_m2m_bin; then
		warn "camss-isp-m2m not found, see -b"
		report_result ope-m2m skip
		exit 0
	fi
	info "using $M2M_BIN"

	if _mdev=$(ope_media_device); then
		info "OPE media device: $_mdev"
	elif command -v media-ctl >/dev/null 2>&1; then
		warn "no OPE media device found"
		report_result ope-m2m skip
		exit 0
	else
		warn "media-ctl not found, not checking for the OPE media device"
	fi

	if [ -w /dev/kmsg ]; then
		KLOG=kmsg
	elif dmesg >/dev/null 2>&1; then
		KLOG=lines
	else
		warn "kernel log not readable, kernel errors are not checked"
	fi

	TIMEOUT_CMD=""
	if command -v timeout >/dev/null 2>&1; then
		TIMEOUT_CMD=timeout
	else
		warn "timeout not found, running without timeout"
	fi

	{ test_cases; format_cases; } | while read -r group name args; do
		[ -n "$group" ] || continue
		group_selected "$group" || continue
		# Arguments are intentionally split on whitespace.
		# shellcheck disable=SC2086
		run_case "$group" "$name" $args
	done

	if group_selected colorbar; then
		colorbar_cases | while read -r name w h fin fout x0 cw wo ho lv; do
			[ -n "$name" ] && run_colorbar "$name" "$w" "$h" "$fin" "$fout" "$x0" "$cw" "$wo" "$ho" "$lv"
		done
	fi

	group_selected stress && run_stress

	print_summary
}

main
