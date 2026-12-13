#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Copyright © 2026 Red Hat Inc, Arnaldo Carvalho de Melo <acme@redhat.com>
#
# Test BTF VAR and DATASEC encoding for global variables via
# btf_encoder__add_var() and btf_encoder__add_datasec() in btf_encoder.c,
# exercised through --btf_features=global_var on a small linked binary
# and a relocatable object with overlapping non-allocated sections.
# Also check that variables with composite DWARF locations are omitted.
#
# External globals and statics must each produce a BTF_KIND_VAR entry with
# the correct linkage, and their ELF section must appear as a
# BTF_KIND_DATASEC entry that back-references the VAR type.

. "$(dirname "$0")/test_lib.sh"
outdir=$(make_tmpdir)

trap cleanup EXIT

title_log "BTF VAR and DATASEC encoding for global variables."

CC=${CC:-gcc}
if ! command -v "${CC%% *}" > /dev/null 2>&1; then
	info_log "skip: $CC not available"
	test_skip
fi

if ! command -v bpftool > /dev/null 2>&1; then
	info_log "skip: bpftool not available"
	test_skip
fi

src=$(make_tmpsrc)
bin="$outdir/btf_datasec_bin"
btf="$outdir/btf_datasec.btf"

# g_counter: external (global) linkage, zero-initialized → .bss
#   must appear as BTF_KIND_VAR with linkage=global
# s_threshold: internal (static) linkage, non-zero → .data
#   must appear as BTF_KIND_VAR with linkage=static
# Each section hosting a VAR must appear as a BTF_KIND_DATASEC.
cat > "$src" << 'EOF'
int g_counter = 0;
static int s_threshold = 100;
int main(void) { return g_counter - s_threshold; }
EOF

# -O0 prevents the compiler from inlining the static constant
# and removing the variable from the ELF section.
if ! $CC -g -O0 -o "$bin" "$src" 2>/dev/null; then
	error_log "FAIL: compilation failed"
	test_fail
fi

if ! pahole --btf_features=default,global_var --btf_encode_detached="$btf" "$bin" 2>/dev/null; then
	error_log "FAIL: pahole BTF encoding failed"
	test_fail
fi

dump=$(bpftool btf dump file "$btf" 2>/dev/null)
if [ -z "$dump" ]; then
	error_log "FAIL: bpftool btf dump produced no output"
	test_fail
fi

# Both variables must appear as BTF_KIND_VAR entries
if ! echo "$dump" | grep -q "VAR 'g_counter'"; then
	error_log "FAIL: BTF_KIND_VAR 'g_counter' not found"
	test_fail
fi
info_log "VAR 'g_counter': ok"

if ! echo "$dump" | grep -q "VAR 's_threshold'"; then
	error_log "FAIL: BTF_KIND_VAR 's_threshold' not found"
	test_fail
fi
info_log "VAR 's_threshold': ok"

# External variable must have global linkage (BTF_VAR_GLOBAL_ALLOCATED).
# Newer bpftool dumps print "linkage=global", older ones the numeric
# value (1), so accept both.
if ! echo "$dump" | grep "VAR 'g_counter'" | grep -qE "linkage=(global|1)"; then
	error_log "FAIL: VAR 'g_counter' does not have global linkage"
	test_fail
fi
info_log "g_counter linkage=global: ok"

# Static variable must have static linkage (BTF_VAR_STATIC).
if ! echo "$dump" | grep "VAR 's_threshold'" | grep -qE "linkage=(static|0)"; then
	error_log "FAIL: VAR 's_threshold' does not have static linkage"
	test_fail
fi
info_log "s_threshold linkage=static: ok"

# Each ELF section that hosts a VAR must produce a BTF_KIND_DATASEC entry
nr_datasec=$(echo "$dump" | grep -c "^.*DATASEC")
if [ "$nr_datasec" -lt 1 ]; then
	error_log "FAIL: no BTF_KIND_DATASEC found (expected at least one for .data or .bss)"
	test_fail
fi
info_log "DATASEC entries ($nr_datasec): ok"

# bpftool annotates each DATASEC member with the VAR name it references;
# verify both variables are covered by a DATASEC
# Older bpftool versions (e.g., v5.10) don't show the (VAR 'name') annotation
if echo "$dump" | grep -q "(VAR '"; then
	# New bpftool format with VAR annotations
	if ! echo "$dump" | grep -q "(VAR 'g_counter')"; then
		error_log "FAIL: no DATASEC references VAR 'g_counter'"
		test_fail
	fi
	info_log "DATASEC references g_counter: ok"

	if ! echo "$dump" | grep -q "(VAR 's_threshold')"; then
		error_log "FAIL: no DATASEC references VAR 's_threshold'"
		test_fail
	fi
	info_log "DATASEC references s_threshold: ok"
else
	# Old bpftool doesn't show VAR references in DATASEC - just verify VARs exist
	info_log "DATASEC VAR references: skipped (old bpftool format)"
fi

# For ET_REL files, libdwfl assigns synthetic addresses starting at 0x10000
# to allocated sections. Non-allocated sections retain address zero, so a
# sufficiently large one appears to overlap the variables' addresses.
# Put one before .late_data to catch lookups that ignore SHF_ALLOC.
cat > "$src" << 'EOF'
asm(".pushsection .debug_padding, \"\"\n"
    ".zero 0x20000\n"
    ".popsection\n");
int late_first __attribute__((section(".late_data"))) = 1;
int late_second __attribute__((section(".late_data"))) = 2;
EOF

obj="$outdir/btf_datasec.o"
btf="$outdir/btf_datasec_rel.btf"
if ! $CC -g -O0 -c -o "$obj" "$src" 2>/dev/null; then
	error_log "FAIL: relocatable object compilation failed"
	test_fail
fi

if ! pahole --btf_features=global_var --btf_encode_detached="$btf" "$obj" 2>/dev/null; then
	error_log "FAIL: relocatable object BTF encoding failed"
	test_fail
fi

dump=$(bpftool btf dump file "$btf" 2>/dev/null)
if ! echo "$dump" | grep -q "DATASEC '\.late_data' size=8 vlen=2"; then
	error_log "FAIL: expected two variables in .late_data DATASEC"
	test_fail
fi
if echo "$dump" | grep -q "DATASEC '\.debug_padding'"; then
	error_log "FAIL: non-allocated .debug_padding encoded as a DATASEC"
	test_fail
fi

for var in late_first late_second; do
	if ! echo "$dump" | grep -q "VAR '$var'"; then
		error_log "FAIL: BTF_KIND_VAR '$var' not found"
		test_fail
	fi
done

if echo "$dump" | grep -q "(VAR '"; then
	for var in late_first late_second; do
		if ! echo "$dump" | grep -q "(VAR '$var')"; then
			error_log "FAIL: no DATASEC references VAR '$var'"
			test_fail
		fi
	done
else
	info_log "DATASEC VAR references: skipped (old bpftool format)"
fi
info_log "Relocatable object ignores non-allocated sections: ok"

CLANG=${CLANG:-clang}
if ! command -v "$CLANG" > /dev/null 2>&1 ||
   ! command -v readelf > /dev/null 2>&1; then
	info_log "Composite DWARF location: skipped (requires Clang and readelf)"
	test_pass
fi

# Give Clang two independently used fields and a member it can drop.
# The aggregate's address never escapes.
cat > "$src" << 'EOF'
static struct {
	unsigned int seq;
	unsigned long unused;
	unsigned int mode;
} split_state;

void update(unsigned int mode)
{
	split_state.seq++;
	split_state.mode = mode;
}

unsigned int get_seq(void)
{
	return split_state.seq;
}

unsigned int get_mode(void)
{
	return split_state.mode;
}

unsigned int ordinary_state;
EOF

bin="$outdir/btf_datasec_split.so"
btf="$outdir/btf_datasec_split.btf"
if ! "$CLANG" -g -gdwarf-5 -O2 -fPIC -shared -o "$bin" "$src"; then
	error_log "FAIL: split variable fixture compilation failed"
	test_fail
fi

# Prefer DWARF5, but old readelf (EL8 2.30, EL9 2.35) exits 1 on its
# indexed forms (37/27) despite valid DWARF; DWARF4 still emits the
# DW_OP_piece location in forms it parses, so fall back to DWARF4.
if ! dwarf=$(LC_ALL=C readelf --debug-dump=info --wide "$bin"); then
	verbose_log "WARNING: readelf cannot read DWARF5 indexed forms (37/27), falling back to DWARF4"
	if ! "$CLANG" -g -gdwarf-4 -O2 -fPIC -shared -o "$bin" "$src" ||
	   ! dwarf=$(LC_ALL=C readelf --debug-dump=info --wide "$bin"); then
		# Built before pahole runs, so a readelf reading neither
		# version cannot verify the precondition: skip, not fail.
		info_log "Composite DWARF location: skipped (readelf cannot read the fixture DWARF)"
		test_pass
	fi
fi

# Only check BTF when the compiler actually emitted a composite location
# for split_state.
if ! printf '%s\n' "$dwarf" | awk '
	/Abbrev Number:/ { named = piece = 0 }
	/DW_AT_name.*: split_state$/ { named = 1 }
	/DW_AT_location.*DW_OP_piece/ { piece = 1 }
	named && piece { found = 1 }
	END { exit !found }
'; then
	info_log "Composite DWARF location: skipped (Clang did not split split_state)"
	test_pass
fi

if ! pahole --btf_features=global_var --btf_encode_detached="$btf" "$bin"; then
	error_log "FAIL: split variable fixture BTF encoding failed"
	test_fail
fi

if ! dump=$(bpftool btf dump file "$btf"); then
	error_log "FAIL: could not dump split variable fixture BTF"
	test_fail
fi
if printf '%s\n' "$dump" | grep -q "VAR 'split_state'"; then
	error_log "FAIL: variable with a composite DWARF location was encoded"
	test_fail
fi
if ! printf '%s\n' "$dump" | grep -q "VAR 'ordinary_state'"; then
	error_log "FAIL: BTF_KIND_VAR 'ordinary_state' not found"
	test_fail
fi
info_log "Composite DWARF location omitted: ok"

test_pass
