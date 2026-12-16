#!/bin/sh
#
# Common helpers for qcom-camss-tests.
#
# Note: POSIX sh has no local variables; helper functions use prefixed
# names (_foo) and must not reuse the variables of their callers.
#
# Scripts must be POSIX sh compatible (busybox ash, dash) so that they can
# run on minimal ramdisk/rootfs images, both manually and under LAVA.
#
# Output layout, common to all tests (see create_out_dir):
#   output/<test>/result.txt       "<name> <result>" lines of all results
#   output/<test>/logs/<case>.log  one log per test case
#   output/<test>/<case>/          artifacts of a test case (frames, ...)
# When running under LAVA (lava-test-case available in PATH), results are
# also reported to LAVA directly.

# Top directory of the test suite, from the location of the script
# sourcing this file: tests/<name>/<name>.sh or tools/<name>.sh.
_cm_dir=$(cd "$(dirname "$0")" && pwd)
if [ -f "${_cm_dir}/../../lib/common.sh" ]; then
	CAMSS_TOP_DIR=$(cd "${_cm_dir}/../.." && pwd)
else
	CAMSS_TOP_DIR=$(cd "${_cm_dir}/.." && pwd)
fi

# Test name, from the script name.
: "${TEST_NAME:=$(basename "$0" .sh)}"

: "${VERBOSE:=0}"

info()
{
	echo "INFO: $*"
}

warn()
{
	echo "WARNING: $*" >&2
}

error_msg()
{
	echo "ERROR: $*" >&2
	exit 1
}

debug()
{
	[ "$VERBOSE" = "1" ] && echo "DEBUG: $*"
	return 0
}

# Return 0 if the given string is a "true" boolean value.
is_true()
{
	case "$1" in
	1 | y | Y | yes | YES | true | TRUE | True) return 0 ;;
	*) return 1 ;;
	esac
}

# Turn an arbitrary string into a LAVA-friendly test case name:
# only [A-Za-z0-9._-], no repeated or trailing underscores.
sanitize_name()
{
	printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_' | tr -s '_' | sed 's/^_//; s/_$//'
}

# Turn an arbitrary string into a valid shell variable name.
var_name()
{
	printf '%s' "$1" | tr -c 'A-Za-z0-9_' '_'
}

is_lava()
{
	command -v lava-test-case >/dev/null 2>&1
}

# Set OUTPUT_DIR, output/<test name> at the top of the test suite unless
# set by the script (-o), RESULT_FILE and LOG_DIR in it, create them, and
# start a new RESULT_FILE, unless APPEND=1 (a tool adding results to its
# caller's).
create_out_dir()
{
	: "${OUTPUT_DIR:=${CAMSS_TOP_DIR}/output/${TEST_NAME}}"
	RESULT_FILE="${OUTPUT_DIR}/result.txt"
	LOG_DIR="${OUTPUT_DIR}/logs"

	mkdir -p "$OUTPUT_DIR" "$LOG_DIR" || error_msg "cannot create $OUTPUT_DIR"
	[ "${APPEND:-0}" = 1 ] || : >"$RESULT_FILE"
}

# report_result <name> <pass|fail|skip|unknown> [measurement [units]]
report_result()
{
	_rr_name=$(sanitize_name "$1")
	_rr_res=$2
	_rr_meas=$3
	_rr_units=$4

	echo "${_rr_name} ${_rr_res}${_rr_meas:+ ${_rr_meas}}${_rr_units:+ ${_rr_units}}" >>"$RESULT_FILE"
	echo "RESULT: ${_rr_name} ${_rr_res}${_rr_meas:+ ${_rr_meas}}${_rr_units:+ ${_rr_units}}"

	if is_lava; then
		if [ -n "$_rr_meas" ]; then
			lava-test-case "$_rr_name" --result "$_rr_res" \
				--measurement "$_rr_meas" ${_rr_units:+--units "$_rr_units"}
		else
			lava-test-case "$_rr_name" --result "$_rr_res"
		fi
	fi
}

# Print a pass/fail/skip summary of $RESULT_FILE.
print_summary()
{
	_pass=$(grep -cE ' pass( |$)' "$RESULT_FILE")
	_fail=$(grep -cE ' fail( |$)' "$RESULT_FILE")
	_skip=$(grep -cE ' skip( |$)' "$RESULT_FILE")

	echo
	echo "==== Summary: pass=${_pass} fail=${_fail} skip=${_skip} ===="
	if [ "$_fail" -gt 0 ]; then
		echo "Failed:"
		grep -E ' fail( |$)' "$RESULT_FILE" | sed 's/^/    /'
	fi
	echo "Results: $RESULT_FILE"

	[ "$_fail" -eq 0 ]
}
