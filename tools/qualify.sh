#!/usr/bin/env bash
# Check comparison peers against independent references (GNU gzip, Python zlib, and the BGZF
# structure walker in common.sh) on the local corpus before they are timed. Writes tools/.local/qualify/TOOL/{checks,receipt}.tsv.
# Not a project L2 gate.

set -euo pipefail
# shellcheck source=tools/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() {
    printf '%s\n' \
        'usage: tools/qualify.sh [--peers SET] [--levels SET] [--category C] [--class C | --full] [--list] [TOOL...]' \
        '' \
        'Without TOOL, qualifies every tool in the selected peer set; a named tool runs whatever its tier.' \
        '--peers prime|extended|all   peer tiers from tools/peers.tsv (default prime)' \
        '--levels lanes|all           fast/even/dense lanes or every level (default lanes)' \
        '--category sequencing|ms|generalized, --class CLASS[,CLASS...] or all (sanity small medium large)' \
        '--full                       every class (default classes are sanity and small)' \
        '--list                       print the planned matrix and corpus size; run nothing' \
        '' \
        'Stdin, concatenation, truncation, and corruption checks run on sanity files only.' \
        'Compressors of every format must write output the reference decodes to the input.' \
        'Blocking failures fail the tool. KEEP_TOOL_WORK=1 keeps the work directory.'
}

TOOL="" LEVELS="" CHECKS="" CAT="" CLS="" FILE="" ST=0 ERR="" BLOCKING_FAILS=0

rec() {
    local op="$1" check="$2" kind="$3" result="$4" detail="$5"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$CAT" "$CLS" "$FILE" "$op" "$check" "$kind" "$result" "$detail" >>"$CHECKS"
    printf '%s %s %s %s %s %s\n' "$result" "$kind" "$CAT/$CLS/$FILE" "$op" "$check" "$detail"
    if [[ "$kind" == blocking && "$result" == fail ]]; then BLOCKING_FAILS=$((BLOCKING_FAILS + 1)); fi
}

# Runs a command; sets ST and a one-line ERR from its stderr.
attempt() {
    set +e
    "$@" >/dev/null 2>"$WORK/err"
    ST=$?
    set -e
    ERR="$(tr '\n\t' '  ' <"$WORK/err" | sed 's/[[:space:]]\{1,\}/ /g; s/^ //; s/ $//')"
}

dec() { tool_run "$TOOL" decompress - "$1" "$2" "${3:-}"; }

flip_byte() {
    local in="$1" offset="$2" out="$3" byte
    [[ "$offset" -ge 0 ]] || offset=$(($(stat -c '%s' "$in") + offset))
    cp -- "$in" "$out"
    byte="$(od -An -tu1 -j "$offset" -N1 -- "$in" | tr -d ' ')"
    # shellcheck disable=SC2059
    printf "\\x$(printf '%02x' $((byte ^ 255)))" | dd of="$out" bs=1 seek="$offset" conv=notrunc status=none
}

# expect_decode OP CHECK INPUT PLAIN [EXPECTED_BYTES]: blocking; the tool must decode INPUT to PLAIN.
expect_decode() {
    local op="$1" check="$2" input="$3" plain="$4" out="$WORK/out"
    attempt dec "$input" "$out" "${5:-}"
    if [[ "$ST" != 0 ]]; then
        rec "$op" "$check" blocking fail "status $ST $ERR"
    elif cmp -s "$out" "$plain"; then
        case "$check" in
            plaintext) rec "$op" "$check" blocking pass "$(stat -c '%s' "$out") bytes" ;;
            peer_encode) rec "$op" "$check" blocking pass "$(stat -c '%s' "$input") bytes" ;;
            *) rec "$op" "$check" blocking pass '' ;;
        esac
    else
        rec "$op" "$check" blocking fail 'decoded bytes differ from reference plaintext'
    fi
    rm -f -- "$out"
}

# expect_reject CHECK INPUT: blocking; the tool must exit non-zero.
expect_reject() {
    attempt dec "$2" "$WORK/out"
    if [[ "$ST" == 0 ]]; then
        rec decompress "$1" blocking fail 'accepted an invalid stream'
    else
        rec decompress "$1" blocking pass "status $ST $ERR"
    fi
    rm -f -- "$WORK/out"
}

# A flipped gzip trailer field: blocking when the tool claims the check, otherwise observed.
expect_trailer() {
    local check="$1" claimed="$2" input="$3" plain="$4"
    attempt gzip -t -- "$input"
    if [[ "$ST" == 0 ]]; then
        rec decompress "$check" observed fail "gzip -t accepted a flipped trailer field"
        return
    fi
    if [[ "$claimed" == yes ]]; then
        expect_reject "$check" "$input"
        return
    fi
    attempt dec "$input" "$WORK/out"
    if [[ "$ST" == 0 ]] && cmp -s "$WORK/out" "$plain"; then
        rec decompress "$check" observed gap "gzip -t rejects; $TOOL writes matching plaintext"
    elif [[ "$ST" == 0 ]]; then
        rec decompress "$check" observed fail "$TOOL exit 0 with wrong plaintext"
    else
        rec decompress "$check" observed pass "$TOOL status $ST $ERR"
    fi
    rm -f -- "$WORK/out"
}

qualify_empty() {
    local empty="$WORK/empty" encoded="$WORK/empty.sz" out="$WORK/empty.out" level format="${P_FORMAT[$TOOL]}"
    CAT=- CLS=- FILE="empty.$format"
    : >"$empty"
    if [[ -z "$LEVELS" ]]; then
        case "$format" in
            gzip) gzip -n -6 -c -- "$empty" >"$encoded" ;;
            zlib) printf '\x78\x9c\x03\x00\x00\x00\x00\x01' >"$encoded" ;;
            deflate) printf '\x03\x00' >"$encoded" ;;
            bgzf) python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex("1f8b08040000000000ff0600424302001b0003000000000000000000"))' >"$encoded" ;;
            # One empty frame: magic, single-segment header with content size 0, and an empty last raw block.
            zstd) printf '\x28\xb5\x2f\xfd\x20\x00\x01\x00\x00' >"$encoded" ;;
            lz4) printf '\x04\x22\x4d\x18\x44\x40\x5e\x00\x00\x00\x00\x05\x5d\xcc\x02' >"$encoded" ;;
            snappy) printf '\xff\x06\x00\x00sNaPpY' >"$encoded" ;;
        esac
        expect_decode decompress empty "$encoded" "$empty"
        return
    fi
    for level in $LEVELS; do
        attempt tool_run "$TOOL" compress "$level" "$empty" "$encoded"
        if [[ "$ST" != 0 ]]; then
            rec compress "empty_$level" blocking fail "$ERR"
            continue
        fi
        attempt reference_matches "$format" "$encoded" "$empty"
        if [[ "$ST" != 0 ]]; then
            rec compress "empty_$level" blocking fail "reference decode status $ST $ERR"
            continue
        fi
        attempt dec "$encoded" "$out"
        if [[ "$ST" != 0 ]]; then
            rec decompress "empty_$level" blocking fail "$ERR"
        elif ! cmp -s "$empty" "$out"; then
            rec compress "empty_$level" blocking fail 'round trip bytes differ'
        else
            rec compress "empty_$level" blocking pass "$(stat -c '%s' "$encoded") bytes"
        fi
    done
}

# Compressor checks for every format but gzip: the output passes the reference and round-trips. snzip leaves a file
# alone, without an error, unless its name ends in .sz.
qualify_compressor() {
    local format="$1" plain="$2" new="$WORK/tool.sz" level
    for level in $LEVELS; do
        attempt tool_run "$TOOL" compress "$level" "$plain" "$new"
        if [[ "$ST" != 0 ]]; then
            rec compress "write_$level" blocking fail "status $ST $ERR"
            continue
        fi
        rec compress "write_$level" blocking pass "$(stat -c '%s' "$new") bytes"
        attempt reference_matches "$format" "$new" "$plain"
        if [[ "$ST" != 0 ]]; then
            rec compress "peer_decode_$level" blocking fail "reference decode of $TOOL output differs or fails: $ERR"
            continue
        fi
        rec compress "peer_decode_$level" blocking pass ''
        expect_decode compress "roundtrip_$level" "$new" "$plain"
    done
}

qualify_zlib_file() {
    local input="$1" plain="$WORK/plain" bad="$WORK/bad.zlib" bytes
    attempt zlib_decode "$input" "$plain"
    if [[ "$ST" != 0 ]]; then
        rec decompress corpus_test blocking fail "status $ST $ERR"
        return
    fi
    rec decompress corpus_test blocking pass ''
    bytes="$(stat -c '%s' "$plain")"
    # The corpus zlib file is Python zlib level 6 of the plaintext, the reference every peer decodes.
    expect_decode decompress plaintext "$input" "$plain" "$bytes"
    qualify_compressor zlib "$plain"
    [[ "$CLS" == sanity ]] || return 0
    expect_decode decompress stdin - "$plain" "$bytes" <"$input"
    head -c "$(($(stat -c '%s' "$input") - 1))" -- "$input" >"$bad"
    expect_reject truncated "$bad"
    { cat -- "$input" && printf 'tail'; } >"$bad"
    expect_reject trailing "$bad"
    flip_byte "$input" 0 "$bad" && expect_reject bad_method "$bad"
    flip_byte "$input" 1 "$bad" && expect_reject bad_fcheck "$bad"
    flip_byte "$input" 2 "$bad" && expect_reject bad_payload "$bad"
    flip_byte "$input" -1 "$bad" && expect_reject bad_adler "$bad"
    printf '\x78\x20\x00\x00\x00\x01' >"$bad"
    expect_reject dictionary "$bad"
    rec decompress bounds skip skip 'adapter CLI has no output cap flag'
}

qualify_deflate_file() {
    local input="$1" plain="$WORK/plain" bad="$WORK/bad.deflate" out="$WORK/out" bytes
    attempt deflate_decode "$input" "$plain"
    if [[ "$ST" != 0 ]]; then
        rec decompress corpus_test blocking fail "status $ST $ERR"
        return
    fi
    rec decompress corpus_test blocking pass ''
    bytes="$(stat -c '%s' "$plain")"
    # The corpus file is Python zlib level 6 raw DEFLATE of the plaintext.
    expect_decode decompress plaintext "$input" "$plain" "$bytes"
    if [[ "$CLS" == sanity ]]; then
        expect_decode decompress stdin - "$plain" "$bytes" <"$input"
        head -c "$(($(stat -c '%s' "$input") - 1))" -- "$input" >"$bad"
        expect_reject truncated "$bad"
        { cat -- "$input" && printf 'tail'; } >"$bad"
        expect_reject trailing "$bad"
        # Raw DEFLATE has no check value, so a flipped body byte is recorded, not required.
        flip_byte "$input" 2 "$bad"
        attempt dec "$bad" "$out"
        if [[ "$ST" != 0 ]]; then
            rec decompress corrupt_body observed pass "status $ST $ERR"
        else
            rec decompress corrupt_body observed gap 'exit 0; raw DEFLATE has no check value'
        fi
        rec decompress bounds skip skip 'adapter CLI has no output cap flag'
    fi
    qualify_compressor deflate "$plain"
}

qualify_bgzf_file() {
    local input="$1" plain="$WORK/plain" bad="$WORK/bad.bgzf" out="$WORK/out" size
    attempt verify_bgzf_file "$input" ""
    if [[ "$ST" != 0 ]]; then
        rec decompress corpus_test blocking fail "status $ST $ERR"
        return
    fi
    rec decompress corpus_test blocking pass ''
    gzip -dc -- "$input" >"$plain"
    expect_decode decompress plaintext "$input" "$plain"
    if [[ "$CLS" == sanity ]]; then
        size="$(stat -c '%s' "$input")"
        expect_decode decompress stdin - "$plain" <"$input"
        # Two BGZF files joined are one valid BGZF stream (an EOF block in the middle is empty).
        cat -- "$input" "$input" >"$bad"
        cat -- "$plain" "$plain" >"$WORK/plain2"
        expect_decode decompress concat "$bad" "$WORK/plain2"
        # Cut inside the last data block: every decoder must fail.
        head -c "$((size - 28 - 4))" -- "$input" >"$bad"
        expect_reject truncated "$bad"
        # Only the EOF marker missing: htslib warns and succeeds; recorded, not required.
        head -c "$((size - 28))" -- "$input" >"$bad"
        attempt dec "$bad" "$out"
        if [[ "$ST" == 0 ]] && cmp -s "$out" "$plain"; then
            rec decompress no_eof_marker observed pass "exit 0, plaintext complete $ERR"
        else
            rec decompress no_eof_marker observed gap "status $ST $ERR"
        fi
        flip_byte "$input" $((-28 - 8)) "$bad"
        attempt dec "$bad" "$out"
        if [[ "$ST" != 0 ]]; then
            rec decompress corrupt_crc observed pass "status $ST $ERR"
        else
            rec decompress corrupt_crc observed gap 'exit 0 with a flipped block CRC'
        fi
        rec decompress bounds skip skip 'adapter CLI has no output cap flag'
    fi
    qualify_compressor bgzf "$plain"
}

# zstd and LZ4: frames with a content checksum at the end.
qualify_frame_file() {
    local format="$1" input="$2" plain="$WORK/plain" bad="$WORK/bad.enc" out="$WORK/out"
    attempt plain_of "$format" "$input" "$plain"
    if [[ "$ST" != 0 ]]; then
        rec decompress corpus_test blocking fail "status $ST $ERR"
        return
    fi
    rec decompress corpus_test blocking pass ''
    expect_decode decompress plaintext "$input" "$plain"
    if [[ "$CLS" == sanity ]]; then
        expect_decode decompress stdin - "$plain" <"$input"
        # Two frames back to back are one stream, and the decoder must return both.
        cat -- "$input" "$input" >"$bad"
        cat -- "$plain" "$plain" >"$WORK/plain2"
        expect_decode decompress concat "$bad" "$WORK/plain2"
        head -c "$(($(stat -c '%s' "$input") - 1))" -- "$input" >"$bad"
        expect_reject truncated "$bad"
        { cat -- "$input" && printf 'tail'; } >"$bad"
        expect_reject trailing "$bad"
        flip_byte "$input" 0 "$bad" && expect_reject bad_magic "$bad"
        # The content checksum is the last four bytes. Recorded, not required: a decoder may skip the check.
        flip_byte "$input" -1 "$bad"
        attempt dec "$bad" "$out"
        if [[ "$ST" != 0 ]]; then
            rec decompress corrupt_checksum observed pass "status $ST $ERR"
        else
            rec decompress corrupt_checksum observed gap 'exit 0 with a flipped content checksum'
        fi
        rec decompress bounds skip skip 'adapter CLI has no output cap flag'
    fi
    # Every level file has the same plaintext; the compressors are checked once.
    if is_compress_row "$format" "$FILE"; then qualify_compressor "$format" "$plain"; fi
}

qualify_zstd_file() { qualify_frame_file zstd "$1"; }
qualify_lz4_file() { qualify_frame_file lz4 "$1"; }

qualify_snappy_file() {
    local input="$1" plain="$WORK/plain" bad="$WORK/bad.sz" size
    attempt snappy_decode "$input" "$plain"
    if [[ "$ST" != 0 ]]; then
        rec decompress corpus_test blocking fail "status $ST $ERR"
        return
    fi
    rec decompress corpus_test blocking pass ''
    expect_decode decompress plaintext "$input" "$plain"
    if [[ "$CLS" == sanity ]]; then
        size="$(stat -c '%s' "$input")"
        expect_decode decompress stdin - "$plain" <"$input"
        # The identifier that opens the second stream may stand between two chunks.
        cat -- "$input" "$input" >"$bad"
        cat -- "$plain" "$plain" >"$WORK/plain2"
        expect_decode decompress concat "$bad" "$WORK/plain2"
        head -c "$((size - 1))" -- "$input" >"$bad"
        expect_reject truncated "$bad"
        # The format has no end mark, so bytes after the stream are another chunk, and this one is cut short.
        { cat -- "$input" && printf 'tail'; } >"$bad"
        expect_reject trailing "$bad"
        flip_byte "$input" 0 "$bad" && expect_reject bad_identifier "$bad"
        # The first chunk's CRC-32C starts 14 bytes in, behind the identifier and the chunk's own header.
        flip_byte "$input" 14 "$bad" && expect_reject corrupt_checksum "$bad"
        rec decompress bounds skip skip 'adapter CLI has no output cap flag'
    fi
    qualify_compressor snappy "$plain"
}

qualify_gzip_file() {
    local gz="$1" plain="$WORK/plain" bad="$WORK/bad.gz" out="$WORK/out" new="$WORK/tool.gz" level
    attempt gzip -t -- "$gz"
    if [[ "$ST" != 0 ]]; then
        rec decompress corpus_test blocking fail "gzip -t status $ST $ERR"
        return
    fi
    rec decompress corpus_test blocking pass ''
    gzip -dc -- "$gz" >"$plain"
    expect_decode decompress plaintext "$gz" "$plain"

    if [[ "$CLS" == sanity ]]; then
        expect_decode decompress stdin - "$plain" <"$gz"

        cat -- "$gz" "$gz" >"$bad"
        cat -- "$plain" "$plain" >"$WORK/plain2"
        if [[ "${P_CONCAT[$TOOL]}" == yes ]]; then
            expect_decode decompress concat "$bad" "$WORK/plain2"
        else
            attempt dec "$bad" "$out"
            if [[ "$ST" != 0 ]]; then
                rec decompress concat observed fail "status $ST $ERR"
            elif cmp -s "$out" "$plain"; then
                rec decompress concat observed gap 'first member only; gzip -dc concatenates'
            else
                rec decompress concat observed fail 'output is not the first member'
            fi
        fi

        head -c "$(($(stat -c '%s' "$gz") - 8))" -- "$gz" >"$bad"
        expect_reject truncated "$bad"

        flip_byte "$gz" 64 "$bad"
        attempt dec "$bad" "$out"
        if [[ "$ST" != 0 ]]; then
            rec decompress corrupt_body observed pass "status $ST $ERR"
        elif cmp -s "$out" "$plain"; then
            rec decompress corrupt_body observed fail 'exit 0 and plaintext unchanged after body flip'
        else
            rec decompress corrupt_body observed gap 'exit 0 with wrong plaintext; no CRC stop'
        fi

        flip_byte "$gz" -8 "$bad" && expect_trailer corrupt_crc "${P_CRC[$TOOL]}" "$bad" "$plain"
        flip_byte "$gz" -1 "$bad" && expect_trailer corrupt_isize "${P_ISIZE[$TOOL]}" "$bad" "$plain"
        rec decompress bounds skip skip 'adapter has no output cap'
    fi

    gzip -n -6 -c -- "$plain" >"$bad"
    expect_decode compress peer_encode "$bad" "$plain"

    for level in $LEVELS; do
        attempt tool_run "$TOOL" compress "$level" "$plain" "$new"
        if [[ "$ST" != 0 ]]; then
            rec compress "write_$level" blocking fail "status $ST $ERR"
            continue
        fi
        rec compress "write_$level" blocking pass "$(stat -c '%s' "$new") bytes"
        attempt gzip -t -- "$new"
        if [[ "$ST" != 0 ]]; then
            rec compress "integrity_$level" blocking fail "reference decode status $ST $ERR"
            continue
        fi
        rec compress "integrity_$level" blocking pass ''
        gzip -dc -- "$new" >"$out"
        if cmp -s "$out" "$plain"; then
            rec compress "peer_decode_$level" blocking pass ''
        else
            rec compress "peer_decode_$level" blocking fail "reference decode of $TOOL output differs"
        fi
        expect_decode compress "roundtrip_$level" "$new" "$plain"
    done
}

# The records mode (peers.tsv records), once per tool, on a record file cut from the first sanity file's plaintext:
# a compressor's items must each decode with the reference and come back through its own decoder; a decoder must
# give back items the reference compressed.
qualify_records() {
    local format="$1" corpus_file="$2" level helper="$TOOLS_DIR/records.py"
    RECORDS_RESULT=pass
    plain_of "$format" "$corpus_file" "$WORK/rec.plain"
    python3 -I "$helper" make "$WORK/rec.plain" "$WORK/rec.in"
    if [[ "${P_RECORDS[$TOOL]}" == yes ]]; then
        for level in $LEVELS; do
            attempt tool_run "$TOOL" compress-records "$level" "$WORK/rec.in" "$WORK/rec.packed"
            if [[ "$ST" != 0 ]]; then
                rec compress-records "write_$level" blocking fail "status $ST $ERR"
                RECORDS_RESULT=fail
                continue
            fi
            attempt python3 -I "$helper" verify "$format" "$WORK/rec.packed" "$WORK/rec.in"
            if [[ "$ST" != 0 ]]; then
                rec compress-records "peer_decode_$level" blocking fail "$ERR"
                RECORDS_RESULT=fail
                continue
            fi
            rec compress-records "peer_decode_$level" blocking pass ''
            attempt tool_run "$TOOL" decompress-records - "$WORK/rec.packed" "$WORK/rec.out"
            if [[ "$ST" != 0 ]] || ! cmp -s "$WORK/rec.out" "$WORK/rec.in"; then
                rec compress-records "roundtrip_$level" blocking fail "status $ST $ERR"
                RECORDS_RESULT=fail
                continue
            fi
            rec compress-records "roundtrip_$level" blocking pass ''
        done
    else
        python3 -I "$helper" encode "$format" "$WORK/rec.in" "$WORK/rec.packed"
        attempt tool_run "$TOOL" decompress-records - "$WORK/rec.packed" "$WORK/rec.out"
        if [[ "$ST" != 0 ]] || ! cmp -s "$WORK/rec.out" "$WORK/rec.in"; then
            rec decompress-records reference_items blocking fail "status $ST $ERR"
            RECORDS_RESULT=fail
        else
            rec decompress-records reference_items blocking pass ''
        fi
    fi
    rm -f -- "$WORK/rec.plain" "$WORK/rec.in" "$WORK/rec.packed" "$WORK/rec.out"
}

qualify_tool() {
    local dir row rows category class filename
    TOOL="$1" BLOCKING_FAILS=0
    LEVELS="$(tool_levels "$TOOL")"
    "$TOOLS_DIR/install.sh" --check "$TOOL"
    dir="$LOCAL_DIR/qualify/$TOOL"
    mkdir -p "$dir"
    rm -f -- "$dir/meta.tsv" "$dir/sizes.tsv"
    CHECKS="$dir/checks.tsv"
    printf 'category\tclass\tfilename\top\tcheck\tkind\tresult\tdetail\n' >"$CHECKS"
    printf 'qualify %s levels: %s classes: %s\n' "$TOOL" "${LEVELS:--}" "$CLASSES"

    qualify_empty
    RECORDS_RESULT=-
    # Rows are read up front so no tool under test can consume the loop's input.
    mapfile -t rows < <(corpus_rows "${P_FORMAT[$TOOL]}")
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r category class filename <<<"$row"
        CAT="$category" CLS="$class" FILE="$filename"
        "qualify_${P_FORMAT[$TOOL]}_file" "$(data_path "$category" "${P_FORMAT[$TOOL]}" "$class" "$filename")"
        if [[ "${P_RECORDS[$TOOL]}" != no && "$class" == sanity && "$RECORDS_RESULT" == - ]]; then
            qualify_records "${P_FORMAT[$TOOL]}" "$(data_path "$category" "${P_FORMAT[$TOOL]}" "$class" "$filename")"
        fi
        rm -f -- "$WORK"/plain* "$WORK"/bad.* "$WORK"/out "$WORK"/tool.* "$WORK"/ref
    done

    {
        printf 'schema\tzipir-qualify-v3\n'
        printf 'tool\t%s\ntool_version\t%s\nformat\t%s\ndecode\t%s\n' \
            "$TOOL" "$(tool_version_text "$TOOL")" "${P_FORMAT[$TOOL]}" "${P_DECODE[$TOOL]}"
        printf 'levels\t%s\nclasses\t%s\ncategory\t%s\n' "${LEVELS:--}" "$CLASSES" "$CATEGORY"
        printf 'binary\t%s\n' "$(tool_identity "$TOOL")"
        case "${P_FORMAT[$TOOL]}" in
            gzip) printf 'oracle\t%s\n' "$(gzip --version | head -1)" ;;
            bgzf) printf 'oracle\t%s; common.sh BGZF walker\n' "$(gzip --version | head -1)" ;;
            zstd) printf 'oracle\tlibzstd %s zstd-cli -d\n' "$ZSTD_VERSION" ;;
            lz4) printf 'oracle\tliblz4 %s lz4-cli -d\n' "$LZ4_VERSION" ;;
            snappy) printf 'oracle\tsnzip %s -d over snappy %s\n' "$SNZIP_VERSION" "$SNAPPY_VERSION" ;;
            *) printf 'oracle\tpython-zlib %s\n' "$(python3 -c 'import zlib; print(zlib.ZLIB_RUNTIME_VERSION)')" ;;
        esac
        host_state
        git_state
        printf 'records\t%s\n' "$RECORDS_RESULT"
        printf 'blocking_fails\t%s\n' "$BLOCKING_FAILS"
        printf 'status\t%s\n' "$([[ "$BLOCKING_FAILS" == 0 ]] && printf pass || printf fail)"
    } >"$dir/receipt.tsv"
    if [[ "$BLOCKING_FAILS" != 0 ]]; then
        printf 'error: %s: %s blocking check(s) failed; see %s\n' "$TOOL" "$BLOCKING_FAILS" "$CHECKS" >&2
        return 1
    fi
    printf 'qualify pass: %s\n' "$dir/receipt.tsv"
}

main() {
    local tool tools rc status=0
    parse_run_args "$@"
    if [[ "$LIST" == 1 ]]; then
        run_tools | list_selection
        return
    fi
    require_linux_x64
    require_command gzip python3 od dd cmp
    make_work qualify
    mapfile -t tools < <(run_tools)
    # One tool per subshell with set -e active inside; every tool runs even after another fails.
    for tool in "${tools[@]}"; do
        set +e
        (
            set -e
            qualify_tool "$tool"
        )
        rc=$?
        set -e
        [[ "$rc" == 0 ]] || status=1
    done
    return "$status"
}

main "$@"
