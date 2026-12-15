#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Test if BTF generated serially matches reproducible parallel DWARF loading + serial BTF encoding
# Arnaldo Carvalho de Melo <acme@redhat.com> (C) 2024-

source "$(dirname "$0")/test_lib.sh"

vmlinux=$(get_vmlinux)
if [ -z "$vmlinux" ] || [ ! -f "$vmlinux" ]; then
	info_log "skip: no vmlinux available"
	test_skip
fi

outdir=$(make_tmpdir)

# Comment this out to save test data.
trap cleanup EXIT

title_log "Parallel reproducible DWARF Loading/Serial BTF encoding."

verbose_log "Begin serial encoding..."

# This will make pahole and pfunct to skip rust CUs
export PAHOLE_LANG_EXCLUDE=rust

pahole --btf_features=default --btf_encode_detached=$outdir/vmlinux.btf.serial $vmlinux
bpftool btf dump file $outdir/vmlinux.btf.serial > $outdir/bpftool.output.vmlinux.btf.serial

# When CUs are merged (e.g. LTO kernels) pahole loads DWARF serially and
# starts no loader threads whatever -j says; the encoding must still be
# reproducible.
if dwarf_cus_merged $vmlinux ; then
	verbose_log "CUs are merged (LTO?); DWARF loading is serial, expecting no worker threads"
	merged_cus=1
else
	merged_cus=0
fi

nr_proc=$(getconf _NPROCESSORS_ONLN)
# Clamp to 1 so single-core machines don't produce -j0
half_proc=$(( nr_proc / 2 > 0 ? nr_proc / 2 : 1 ))
thread_list=$(echo "1 2 4 $half_proc $nr_proc" | tr ' ' '\n' | sort -nu | tr '\n' ' ')

for threads in $thread_list ; do
	verbose_log "$threads threads encoding"
	pahole -j$threads --btf_features=default,reproducible_build --btf_encode_detached=$outdir/vmlinux.btf.parallel.reproducible $vmlinux &
	pahole=$!

	expected_threads=$threads
	[ $merged_cus = 1 ] && expected_threads=0

	# The worker threads appear after an initial serial CU scan,
	# which takes longer than a second on slow hosts (measured ~2s
	# idle on a VisionFive 2, more under parallel test load), so
	# poll for them instead of sampling once after a fixed sleep.
	# Count via /proc/$pid/task, using /proc instead of 'ps -L -p
	# $pid' to avoid ps output parsing ambiguity.
	nr_threads_started=0
	for try in $(seq 1 60) ; do
		[ -d /proc/$pahole/task ] || break
		nr_threads_started=$(ls /proc/$pahole/task 2>/dev/null | wc -l)
		nr_threads_started=$((nr_threads_started - 1)) # subtract main thread
		[ $nr_threads_started = $expected_threads ] && break
		sleep 1
	done

	# Exited before sampling (small input, fast host)? Count is
	# stale: reap it and judge by exit status.  On a mismatch kill
	# and reap first, so cleanup cannot delete $outdir under it.
	if [ ! -d /proc/$pahole/task ] ; then
		wait $pahole
		pahole_rc=$?
		if [ $pahole_rc != 0 ] ; then
			error_log "ERROR: pahole -j$threads exited with status $pahole_rc"
			test_fail
		fi
		verbose_log "pahole -j$threads exited before $expected_threads worker threads could be sampled; skipping the thread count check"
	else
		if [ $expected_threads != $nr_threads_started ] ; then
			kill $pahole
			wait $pahole
			error_log "ERROR: pahole asked to start $threads encoding threads, expected $expected_threads, started $nr_threads_started"
			test_fail
		fi
		verbose_log "$nr_threads_started threads started"
		wait $pahole
	fi
	rm -f $outdir/bpftool.output.vmlinux.btf.parallel.reproducible
	bpftool btf dump file $outdir/vmlinux.btf.parallel.reproducible > $outdir/bpftool.output.vmlinux.btf.parallel.reproducible
	verbose_log "diff from serial encoding:"
	diff -u $outdir/bpftool.output.vmlinux.btf.serial $outdir/bpftool.output.vmlinux.btf.parallel.reproducible > $outdir/diff
	if [ -s $outdir/diff ] ; then
		error_log "ERROR: BTF generated from DWARF in parallel is different from the one generated in serial!"
		test_fail
	fi
	verbose_log -----------------------------
done

test_pass
