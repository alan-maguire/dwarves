#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only

source "$(dirname "$0")/test_lib.sh"

outdir=$(make_tmpdir)

# Comment this out to save test data.
trap cleanup EXIT

title_log "BTF encoding: functions returning values passed in memory"

supported_arches=(
	x86_64
	aarch64
	s390x
)

CC=${CC:-gcc}
if ! command -v "${CC%% *}" > /dev/null 2>&1; then
	info_log "skip: $CC not available"
	test_skip
fi

arch=$(uname -m)
if [[ " ${supported_arches[*]} " != *" $arch "* ]]; then
	info_log "skip: test does not support $arch"
	test_skip
fi

run_cmd()
{
	verbose_log "$1" >&2
	eval "$1"
}

src="${outdir}/ret_in_memory"
obj="${src}.o"
btf="${src}.btf"

cat > ${src}.c << EOF2
typedef long long i64;
struct s128 { i64 a, b; };

__attribute__((noinline)) __int128 ret_i128(i64 x, i64 y)
{
	return (__int128)x * y;
}

__attribute__((noinline)) struct s128 ret_s128(i64 x, i64 y)
{
	struct s128 r = { x * y, x - y };
	return r;
}

/* Check if DWARF abstract function works correctly */
static struct s128 ret_origin(i64 x, i64 y)
{
	struct s128 r = { x, y };
	return r;
}
struct s128 (*fp)(i64, i64) = ret_origin;

__int128 gi;
struct s128 gs;
i64 xx, yy;

void entry(void)
{
	gi = ret_i128(xx, yy);
	gs = ret_s128(xx, yy);
	gs = ret_origin(xx, yy);
}
EOF2

if ! $CC -g -O2 -c -o $obj ${src}.c; then
	error_log "$CC: could not compile ${src}.c"
	test_fail
fi

info_log "Generate $(basename $btf)"
if ! run_cmd "pahole -J --btf_encode_detached=$btf $obj"; then
	error_log "could not encode BTF for $obj"
	test_fail
fi

expected_functions=(
	ret_i128
	ret_s128
	ret_origin
)

info_log "Check that each function in DWARF has a match in BTF"
for fn in "${expected_functions[@]}"; do
	# DWARF lists ret_origin() twice: the abstract and the concrete instance,
	# because of that sort is needed.
	dwarf_sig=$(run_cmd "pfunct -P $obj | grep ' ${fn}(' | sort -u")
	btf_sig=$(run_cmd "pfunct -P --format_path=btf $btf | grep ' ${fn}('")
	if [[ -z "$dwarf_sig" ]]; then
		error_log "${fn}() missing from DWARF"
		test_fail
	fi
	if [[ -z "$btf_sig" ]]; then
		error_log "${fn}() missing from BTF"
		test_fail
	fi
	if [[ "$btf_sig" != "$dwarf_sig" ]]; then
		error_log "${fn}() BTF signature '$btf_sig' differs from DWARF '$dwarf_sig'"
		test_fail
	fi
done

test_pass
