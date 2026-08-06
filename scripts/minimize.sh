#!/usr/bin/env bash
# Cut a full-size genome down to a test-sized one.
#
#   scripts/minimize.sh [options] <source.fa[.gz]> <output.fa[.gz]>
#
# Workflow tests do not need 120 Mbp of Arabidopsis. They need something that
# indexes in under a second and still behaves like a genome: the same records,
# in the same order, under the same deflines, carrying real sequence with a
# realistic GC content and a realistic distribution of ambiguity.
#
# So this keeps EVERY record and shortens each one, rather than dropping
# records. A subtraction's record count and its per-record names are visible to
# Virtool and to every SAM header downstream; changing them changes what the
# tests are testing. Shortening a record changes only how much of it there is.
#
# For each record it emits one CONTIGUOUS window. Stitching together the
# non-ambiguous parts of a chromosome would pack more real sequence into the
# same budget, but every splice is a junction that exists in no genome, and
# reads spanning it map to nothing. A contiguous window is a real piece of a
# real genome.
#
# The window is the first one whose ambiguous fraction is at or under --max-n,
# scanning from the start of the record; if no window qualifies, the least
# ambiguous one wins. Chromosome starts are telomeric and N-heavy, which is
# exactly the region a naive `head -c` would hand you.
#
# Nothing here is random, so the same source and the same options always
# produce the same bytes. Gzip output is written with -n for the same reason:
# the header mtime would otherwise change the file hash on every run, and this
# repository keys fixtures by hash.
#
# The output is a new fixture, not a copy of one. Ingest it like any other:
#
#   scripts/minimize.sh --report /tmp/r.json \
#       data/subtractions/arabidopsis_thaliana.fa.gz \
#       data/subtractions/arabidopsis_thaliana.min.fa.gz
#   scripts/ingest.sh data/subtractions/arabidopsis_thaliana.min.fa.gz \
#       subtractions/arabidopsis_thaliana.min.fa.gz
#
# and write its provenance from the report, which records the source hash, the
# options, and the exact offset and length taken from each record -- enough to
# reproduce the file from the full genome years later.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

total=2000000
min_bases=500
whole=400000
max_n=0.02

# --whole is honoured only while the records it would keep intact stay under
# this share of the budget. See the block that applies it for why.
whole_share=0.5

stride=0
line_width=60
annotate=true
force=false
report=""

usage() {
	cat <<'EOF'
usage: scripts/minimize.sh [options] <source.fa[.gz]> <output.fa[.gz]>

  -t, --total BP      target total bases in the output (default 2000000)
  -m, --min BP        floor on bases kept per record (default 500)
  -w, --whole BP      keep records this long or shorter intact (default 400000,
                      which carries plastid and mitochondrial genomes over
                      complete). Ignored, with a note, if those records would
                      come to more than half the budget -- as they do on a
                      scaffold-level assembly. 0 disables it.
  -n, --max-n FRAC    accept the first window whose fraction of non-ACGT bases
                      is at or under this (default 0.02)
  -s, --stride BP     distance between candidate window starts (default: the
                      window length, i.e. non-overlapping candidates)
  -l, --line BP       output sequence line length (default 60)
      --no-annotate   do not append the slice coordinates to each defline
  -r, --report PATH   write a JSON report of what was taken from where
  -f, --force         overwrite the output if it exists
  -h, --help          show this

Bases are shared out across records in proportion to their length, so the
output has the same shape as the input: five long chromosomes and two short
organelles come out as five long records and two short ones.

The defaults are set for a Virtool subtraction. On Arabidopsis they hold 98.5%
of the host alignment rate of the full genome in 1.67% of its sequence. See
the README for the measurements.
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	-t | --total)
		total="${2:-}"
		shift 2
		;;
	-m | --min)
		min_bases="${2:-}"
		shift 2
		;;
	-w | --whole)
		whole="${2:-}"
		shift 2
		;;
	-n | --max-n)
		max_n="${2:-}"
		shift 2
		;;
	-s | --stride)
		stride="${2:-}"
		shift 2
		;;
	-l | --line)
		line_width="${2:-}"
		shift 2
		;;
	--no-annotate)
		annotate=false
		shift
		;;
	-r | --report)
		report="${2:-}"
		shift 2
		;;
	-f | --force)
		force=true
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	--)
		shift
		break
		;;
	-*)
		die "unknown option: $1"
		;;
	*)
		break
		;;
	esac
done

[ $# -eq 2 ] || {
	usage >&2
	exit 1
}

src="$1"
out="$2"

for pair in "total:$total" "min:$min_bases" "whole:$whole" "stride:$stride" "line:$line_width"; do
	case "${pair#*:}" in
	'' | *[!0-9]*) die "--${pair%%:*} must be a non-negative integer, got '${pair#*:}'" ;;
	esac
done

[ "$line_width" -gt 0 ] || die "--line must be greater than 0"
[ "$total" -gt 0 ] || die "--total must be greater than 0"

awk -v n="$max_n" 'BEGIN { exit !(n ~ /^[0-9]*\.?[0-9]+$/ && n + 0 <= 1) }' </dev/null ||
	die "--max-n must be a fraction between 0 and 1, got '$max_n'"

[ -f "$src" ] || die "no such file: $src"

if [ -e "$out" ] && [ "$force" != true ]; then
	die "$out exists. Pass --force to overwrite it."
fi

if [ -n "$report" ]; then
	require jq
fi

# Detect gzip by content rather than by extension, the same way ingest.sh does.
# A fixture named .fa that is actually gzipped is a mistake worth surviving.
if [ "$(file -b --mime-type "$src")" = "application/gzip" ]; then
	require gzip
	read_source() { gzip -dc -- "$src"; }
else
	read_source() { cat -- "$src"; }
fi

case "$out" in
*.gz) require gzip ;;
esac

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

lengths="$tmpdir/lengths"
targets="$tmpdir/targets"
records="$tmpdir/records"
whole_status="$tmpdir/whole_status"

# Pass one: length, GC and ambiguity per record, so the budget can be shared
# out before a single base is emitted. Streaming, so a 580 MB genome costs no
# memory.
#
# GC is measured here only to be compared against the GC of what we keep. A
# subtraction's GC content is recorded by Virtool and a short window of a
# chromosome is not obliged to resemble the chromosome, so the drift is worth
# printing rather than discovering later. Both figures are taken over
# unambiguous bases only: several peach scaffolds are more N than sequence, and
# dividing by their full length would report drift for every one of them.
read_source | awk '
	/^>/ {
		if (seen) print len "\t" gc "\t" amb
		seen = 1
		len = 0
		gc = 0
		amb = 0
		next
	}
	{
		sub(/\r$/, "")
		len += length($0)

		t = $0
		gc += gsub(/[GCgc]/, "", t)

		t = $0
		amb += gsub(/[^ACGTacgt]/, "", t)
	}
	END { if (seen) print len "\t" gc "\t" amb }
' >"$lengths"

[ -s "$lengths" ] || die "no FASTA records found in $src"

# Share the budget out in proportion to record length. Records held back by
# --whole are paid for first; the rest divide what is left. --min then lifts
# any record that proportionality would have cut to nothing, which is why the
# output can exceed --total: a floor across many records outranks the target.
#
# --whole is all or nothing, and it is dropped if the records it would keep
# intact come to more than half the budget. A chromosome-scale assembly has a
# handful of records under the threshold and they are the organelles, which is
# the case worth having. A scaffold-level assembly has hundreds: strawberry has
# 98 scaffolds under 400 kb totalling 18 MB, nine times a 2 Mbp budget.
#
# Keeping only some of them would be worse than keeping none. There is no
# threshold that separates an organelle from a short scaffold by length alone
# -- peach's two plastids are 158 kb each and 181 junk scaffolds are smaller
# still -- so a partial rule would silently pick junk over plastids. Declining
# with a diagnostic leaves the caller a decision they can act on.
awk \
	-v total="$total" \
	-v min="$min_bases" \
	-v whole="$whole" \
	-v share="$whole_share" \
	-v statusfile="$whole_status" '
	{ len[NR] = $1 + 0 }
	END {
		cap = total * share

		for (i = 1; i <= NR; i++)
			if (whole > 0 && len[i] <= whole) {
				eligible++
				eligible_sum += len[i]
			}

		apply = (eligible > 0 && eligible_sum <= cap)

		print (eligible == 0 ? "none" : (apply ? "applied" : "ignored")) \
			"\t" eligible "\t" eligible_sum + 0 "\t" int(cap) >statusfile

		for (i = 1; i <= NR; i++) {
			if (apply && len[i] <= whole) kept += len[i]
			else rest += len[i]
		}

		budget = total - kept
		if (budget < 0) budget = 0

		for (i = 1; i <= NR; i++) {
			if (apply && len[i] <= whole) {
				print len[i]
				continue
			}

			t = (rest > 0) ? int(len[i] * budget / rest + 0.5) : 0
			if (t < min) t = min
			if (t > len[i]) t = len[i]

			print t
		}
	}
' "$lengths" >"$targets"

read -r whole_state whole_count whole_sum whole_cap <"$whole_status"

if [ "$whole_state" = ignored ]; then
	printf 'note: --whole %d would keep %d records intact, %d bases in all, which is\n' \
		"$whole" "$whole_count" "$whole_sum" >&2
	printf '      more than half of the %d base budget (%d). Ignoring it: every record\n' \
		"$total" "$whole_cap" >&2
	printf '      is being cut proportionally. Raise --total or lower --whole to keep\n' >&2
	printf '      short records intact.\n' >&2
fi

# Pass two: pick and emit one window per record.
#
# The window slides over a buffer that is never longer than the window itself
# plus one input line, so peak memory is set by the largest target rather than
# by the largest chromosome.
minimize() {
	awk \
		-v targetfile="$targets" \
		-v reportfile="$records" \
		-v maxn="$max_n" \
		-v stride="$stride" \
		-v width="$line_width" \
		-v annotate="$annotate" '
		function name_of(h,   s) {
			s = substr(h, 2)
			sub(/[ \t].*$/, "", s)
			return s
		}

		function ambiguity(s,   t) {
			t = s
			return gsub(/[^ACGTacgt]/, "", t)
		}

		function gc_of(s,   t) {
			t = s
			return gsub(/[GCgc]/, "", t)
		}

		function emit(s,   i, n) {
			n = length(s)
			for (i = 1; i <= n; i += width) print substr(s, i, width)
		}

		function finish() {
			if (!rec) return

			# No window met the threshold: fall back to the least
			# ambiguous one seen, or to the whole record if it was
			# never long enough to hold a window at all.
			if (offset < 0) {
				if (best_offset >= 0) {
					window = best
					offset = best_offset
					amb = best_amb
				} else {
					window = buf
					offset = consumed
					amb = ambiguity(window)
				}
			}

			if (annotate == "true")
				printf "%s [minimized: %d bp at offset %d of %d]\n",
					header, length(window), offset, srclen
			else
				print header

			emit(window)

			print rec "\t" name_of(header) "\t" srclen "\t" offset \
				"\t" length(window) "\t" amb "\t" gc_of(window) \
				>reportfile
		}

		BEGIN {
			while ((getline t <targetfile) > 0) target[++n] = t + 0
			close(targetfile)
		}

		/^>/ {
			finish()

			rec++
			header = $0
			sub(/\r$/, "", header)

			target_len = target[rec]
			step = (stride > 0 && stride < target_len) ? stride : target_len

			buf = ""
			consumed = 0
			srclen = 0

			window = ""
			offset = -1
			amb = 0

			best = ""
			best_offset = -1
			best_amb = 0

			# A zero-length target has no window to look for.
			if (target_len <= 0) offset = 0

			next
		}

		{
			# Sequence before the first defline is not part of any
			# record, and there is nothing sane to do with it.
			if (!rec) next

			sub(/\r$/, "")
			if ($0 == "") next

			srclen += length($0)

			# The window is settled; keep reading only to finish
			# measuring the source record.
			if (offset >= 0) next

			buf = buf $0

			while (length(buf) >= target_len) {
				candidate = substr(buf, 1, target_len)
				a = ambiguity(candidate)

				if (a <= maxn * target_len) {
					window = candidate
					offset = consumed
					amb = a
					break
				}

				if (best_offset < 0 || a < best_amb) {
					best = candidate
					best_offset = consumed
					best_amb = a
				}

				buf = substr(buf, step + 1)
				consumed += step
			}
		}

		END { finish() }
	'
}

mkdir -p "$(dirname "$out")"

case "$out" in
# -n drops the mtime and the original filename from the gzip header. Without
# it two runs over the same input differ in bytes, and a fixture store keyed
# by hash would treat them as two different fixtures.
*.gz) read_source | minimize | gzip -n -9 >"$out" ;;
*) read_source | minimize >"$out" ;;
esac

src_size="$(stat -c%s "$src")"
src_sha="$(sha256_of "$src")"
out_size="$(stat -c%s "$out")"
out_sha="$(sha256_of "$out")"

# Both passes emit one line per record in file order, so pasting them lines up
# each record's source measurements with what was taken from it:
#
#   1 index  2 name  3 length  4 offset  5 kept  6 ambiguous  7 kept GC
#   8 source length  9 source GC  10 source ambiguous
#
# Columns 3 and 8 are the same measurement taken by each pass. If they disagree
# the file changed underneath us between passes and every offset below is
# meaningless, so that is a hard failure rather than a warning.
joined="$tmpdir/joined"
paste "$records" "$lengths" >"$joined"

awk -F'\t' '$3 != $8 {
	printf "error: %s measured %d bases in pass one and %d in pass two.\n", $2, $8, $3 >"/dev/stderr"
	print "error: the source changed while it was being read." >"/dev/stderr"
	exit 1
}' "$joined"

src_bases="$(awk -F'\t' '{ n += $1 } END { print n + 0 }' "$lengths")"
out_bases="$(awk -F'\t' '{ n += $5 } END { print n + 0 }' "$records")"
n_records="$(wc -l <"$records")"

printf '%-24s %12s %12s %14s %8s %8s\n' record source kept offset gc 'src gc'
awk -F'\t' '{
	printf "%-24s %12d %12d %14d %8.3f %8.3f\n", $2, $3, $5, $4,
		($5 - $6 ? $7 / ($5 - $6) : 0), ($8 - $10 ? $9 / ($8 - $10) : 0)
}' "$joined"

printf '\n%d records, %d bases -> %d bases (%.2f%%)\n' \
	"$n_records" "$src_bases" "$out_bases" \
	"$(awk -v a="$out_bases" -v b="$src_bases" 'BEGIN { print (b ? 100 * a / b : 0) }')"
printf '%s: %d bytes, sha256 %s\n' "$out" "$out_size" "$out_sha"

# A window is not obliged to resemble the record it came from. Say so when it
# does not, because GC is the one property of a subtraction that Virtool stores
# and a test might assert on.
awk -F'\t' -v limit=0.05 '
	{
		kept = ($5 - $6 ? $7 / ($5 - $6) : 0)
		src = ($8 - $10 ? $9 / ($8 - $10) : 0)
		if ((kept - src) ^ 2 > limit ^ 2)
			printf "note: %s kept GC %.3f against %.3f for the whole record\n", $2, kept, src
	}
' "$joined"

if [ -n "$report" ]; then
	content_json='null'
	if [ "$(file -b --mime-type "$out")" = "application/gzip" ]; then
		content_json="$(jq -n \
			--argjson size "$(gzip -dc "$out" | wc -c)" \
			--arg sha "$(gzip -dc "$out" | sha256sum | cut -d' ' -f1)" \
			'{encoding: "gzip", size: $size, sha256: $sha}')"
	fi

	# Source, options and per-record coordinates together are the recipe:
	# they are what lets someone rebuild this fixture from the full genome
	# without having to guess at what was run.
	jq -n \
		--arg src "$src" \
		--argjson src_size "$src_size" \
		--arg src_sha "$src_sha" \
		--argjson src_bases "$src_bases" \
		--arg out "$out" \
		--argjson out_size "$out_size" \
		--arg out_sha "$out_sha" \
		--argjson out_bases "$out_bases" \
		--argjson content "$content_json" \
		--argjson records "$n_records" \
		--argjson total "$total" \
		--argjson min "$min_bases" \
		--argjson whole "$whole" \
		--argjson max_n "$max_n" \
		--argjson stride "$stride" \
		--argjson line "$line_width" \
		--argjson annotate "$annotate" \
		--argjson src_gc "$(awk -F'\t' '{ n += $2 } END { print n + 0 }' "$lengths")" \
		--argjson src_amb "$(awk -F'\t' '{ n += $3 } END { print n + 0 }' "$lengths")" \
		--argjson out_gc "$(awk -F'\t' '{ n += $7 } END { print n + 0 }' "$records")" \
		--argjson out_amb "$(awk -F'\t' '{ n += $6 } END { print n + 0 }' "$records")" \
		--rawfile table "$joined" \
		'
		# Over unambiguous bases, so an N-heavy record is not reported as
		# having drifted when it has not.
		def gc($count; $bases; $ambiguous):
			($bases - $ambiguous) as $called
			| if $called > 0 then ($count / $called * 10000 | round) / 10000 else null end;
		{
			tool: "scripts/minimize.sh",
			source: {
				path: $src,
				size: $src_size,
				sha256: $src_sha,
				records: $records,
				bases: $src_bases,
				ambiguous: $src_amb,
				gc: gc($src_gc; $src_bases; $src_amb)
			},
			output: {
				path: $out,
				size: $out_size,
				sha256: $out_sha,
				content: $content,
				records: $records,
				bases: $out_bases,
				ambiguous: $out_amb,
				gc: gc($out_gc; $out_bases; $out_amb)
			},
			options: {
				total: $total,
				min: $min,
				whole: $whole,
				max_n: $max_n,
				stride: $stride,
				line: $line,
				annotate: $annotate
			},
			records: (
				$table
				| split("\n")
				| map(select(length > 0) | split("\t"))
				| map({
					name: .[1],
					source_length: (.[2] | tonumber),
					source_gc: gc(.[8] | tonumber; .[7] | tonumber; .[9] | tonumber),
					offset: (.[3] | tonumber),
					length: (.[4] | tonumber),
					ambiguous: (.[5] | tonumber),
					gc: gc(.[6] | tonumber; .[4] | tonumber; .[5] | tonumber)
				})
			)
		}' >"$report"

	printf 'report written to %s\n' "$report"
fi
