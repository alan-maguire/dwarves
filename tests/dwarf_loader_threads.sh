#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# Test that DWARF loading still produces complete BTF when the loader's
# worker threads cannot be created.
#
# dwarf_cus__process_cus() starts conf->nr_jobs worker threads.  When
# pthread_create() fails for all of them (e.g. EAGAIN from RLIMIT_NPROC
# during a parallel kernel build), the calling thread must do the work
# itself rather than return without decoding any CU.
#
# RLIMIT_NPROC is per user, so any limit set relative to the current
# process count races with other processes.  A limit of 1 does not: the
# user always already has at least one process, so every pthread_create()
# fails.  prlimit execs pahole after setting the limit, so no fork is
# needed to start it.  Detached BTF is used because -J into an ELF file
# forks objcopy, which the same limit would block.
#
# The case where only some workers start (which used to crash) cannot be
# made deterministic with RLIMIT_NPROC and is not covered here.

. "$(dirname "$0")/test_lib.sh"
outdir=$(make_tmpdir)

trap cleanup EXIT

title_log "DWARF loading when worker threads cannot be created."

verbose_log "using pahole: $PAHOLE ($("$PAHOLE" --version 2>/dev/null))"
verbose_log "libdwarves: $(ldd "$PAHOLE" 2>/dev/null | awk '/libdwarves\.so/ {print $3}')"

CC=${CC:-gcc}
if ! command -v "${CC%% *}" > /dev/null 2>&1; then
	info_log "skip: $CC not available"
	test_skip
fi

if ! command -v prlimit > /dev/null 2>&1; then
	info_log "skip: prlimit not available"
	test_skip
fi

# RLIMIT_NPROC is not enforced for root or with CAP_SYS_RESOURCE /
# CAP_SYS_ADMIN.  Probe it: under the limit the shell cannot fork the
# first of the two commands.
if prlimit --nproc=1 sh -c '/bin/true; /bin/true' > /dev/null 2>&1; then
	info_log "skip: RLIMIT_NPROC not enforced for this user"
	test_skip
fi

# Several CUs, so that the loader has more than one decode job.
nr_cus=8
objs=""
i=1
while [ $i -le $nr_cus ]; do
	src="$outdir/cu$i.c"
	cat > "$src" << EOF
struct s$i {
	int		a;
	long		b;
	struct s$i	*next;
};

struct s$i v$i;

int f$i(struct s$i *p)
{
	return p->a + $i;
}
EOF
	if ! $CC -g -c -o "$outdir/cu$i.o" "$src" 2>/dev/null; then
		error_log "FAIL: compilation of cu$i.c failed"
		test_fail
	fi
	objs="$objs $outdir/cu$i.o"
	i=$((i + 1))
done

obj="$outdir/multi.o"
if ! $CC -r -nostdlib -o "$obj" $objs 2>/dev/null; then
	error_log "FAIL: partial link of CU objects failed"
	test_fail
fi

if dwarf_cus_merged "$obj"; then
	info_log "skip: pahole merges the CUs of this object, worker threads not used"
	test_skip
fi

ref_btf="$outdir/ref.btf"
if ! "$PAHOLE" -j1 --btf_encode_detached="$ref_btf" "$obj" 2>/dev/null; then
	error_log "FAIL: pahole -j1 --btf_encode_detached failed"
	test_fail
fi
if [ ! -s "$ref_btf" ]; then
	error_log "FAIL: reference BTF from -j1 is empty"
	test_fail
fi

btf="$outdir/limited.btf"
errlog="$outdir/limited.stderr"

prlimit --nproc=1 "$PAHOLE" -j8 --btf_encode_detached="$btf" "$obj" 2> "$errlog"
rc=$?
verbose_log "pahole stderr: $(cat "$errlog")"

if [ $rc -ne 0 ]; then
	error_log "FAIL: pahole -j8 with no worker threads exited with $rc"
	test_fail
fi

if [ ! -s "$btf" ]; then
	error_log "FAIL: pahole -j8 with no worker threads produced no BTF"
	test_fail
fi

if ! cmp -s "$ref_btf" "$btf"; then
	error_log "FAIL: BTF with no worker threads differs from -j1 BTF"
	test_fail
fi
info_log "BTF with no worker threads matches -j1: ok"

if ! grep -q "started 0 of 8 DWARF loader threads" "$errlog"; then
	error_log "FAIL: expected warning about worker threads not starting, got: $(cat "$errlog")"
	test_fail
fi
info_log "warning reported for worker threads not starting: ok"

nr_structs=$("$PAHOLE" -F btf "$btf" 2>/dev/null | grep -c "^struct s[0-9]* {")
if [ "$nr_structs" -ne $nr_cus ]; then
	error_log "FAIL: expected $nr_cus structs in BTF, found $nr_structs"
	test_fail
fi
info_log "all $nr_cus CUs encoded: ok"

test_pass
