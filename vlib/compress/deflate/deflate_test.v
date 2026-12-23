module deflate

fn test_zlib_roundtrip() {
	data := 'Hello world!'.bytes()
	compressed := compress(data)!
	assert compressed[0] == 0x78 && compressed[1] == 0x9c // zlib header
	assert decompress(compressed)! == data
}

fn test_gzip_roundtrip() {
	data := 'Hello gzip!'.repeat(10).bytes()
	compressed := compress(data, format: .gzip)!
	assert compressed[0] == 0x1f && compressed[1] == 0x8b // gzip magic
	assert decompress(compressed)! == data
}

fn test_raw_deflate_roundtrip() {
	data := 'raw deflate'.repeat(20).bytes()
	raw := compress(data, format: .raw_deflate)!
	decoded := decompress(raw)! // auto-detected as raw
	assert decoded == data
}

fn test_decompress_auto_detects_all_formats() {
	data := 'multi-format detection test'.repeat(5).bytes()
	assert decompress(compress(data)!)! == data
	assert decompress(compress(data, format: .gzip)!)! == data
	assert decompress(compress(data, format: .raw_deflate)!)! == data
}

fn test_wrapper_helpers_match_unified_api() {
	data := 'wrapper compatibility'.repeat(8).bytes()
	assert compress(data)! == compress(data, format: .zlib)!
	assert compress_gzip(data)! == compress(data, format: .gzip)!
	assert compress_raw(data)! == compress(data, format: .raw_deflate)!
}

fn test_roundtrip_repeated() {
	data := 'abcabc'.repeat(100).bytes()
	compressed := compress(data)!
	assert compressed.len < data.len
	assert decompress(compressed)! == data
}

fn test_bad_compression_method_fails() {
	bad := [u8(0x79), 0x18, 0x00, 0x00, 0x00, 0x00]
	decompress(bad) or {
		assert err.msg().len > 0
		return
	}
	assert false
}

fn test_corrupt_checksum_fails() {
	mut enc := compress(('hello world').repeat(10).bytes())!
	// flip a byte in the adler32 footer
	enc[enc.len - 1] ^= 0xff
	decompress(enc) or {
		assert err.msg().contains('adler32')
		return
	}
	assert false
}

fn test_truncated_zlib_payload_fails() {
	decompress([u8(0x78), 0x9c, 0x03, 0x00, 0x00, 0x00, 0x01]) or {
		assert err.msg().contains('unexpected end of stream')
		return
	}
	assert false
}

fn test_zlib_inserted_bytes_before_adler_fails() {
	enc := compress('zlib injected trailer bytes'.repeat(4).bytes())!
	mut bad := []u8{cap: enc.len + 2}
	bad << enc[..enc.len - 4]
	bad << [u8(0xaa), 0x55]
	bad << enc[enc.len - 4..]
	decompress(bad) or {
		assert err.msg() == 'invalid zlib stream: trailing data before adler32'
		return
	}
	assert false
}

fn test_gzip_inserted_bytes_before_trailer_fails() {
	enc := compress('gzip injected trailer bytes'.repeat(4).bytes(), format: .gzip)!
	mut bad := []u8{cap: enc.len + 1}
	bad << enc[..enc.len - 8]
	bad << u8(0x42)
	bad << enc[enc.len - 8..]
	decompress(bad) or {
		assert err.msg() == 'invalid gzip stream: trailing data before trailer'
		return
	}
	assert false
}

// deflate_skewed_literals builds a payload the dynamic emitter is FOR:
// 2000 bytes over a 26-symbol alphabet with no long repeats, so LZ77
// finds almost nothing and the cost is all literals. Fixed Huffman spends
// 8 bits on every one of them; a dynamic table spends ~4.7. Deterministic
// (a plain LCG) so the sizes below are reproducible.
fn deflate_skewed_literals(n int) []u8 {
	mut data := []u8{cap: n}
	mut x := u32(1)
	for _ in 0 .. n {
		x = x * 1103515245 + 12345
		data << u8(97 + (x >> 16) % 26)
	}
	return data
}

// The dynamic-Huffman emitter must actually WIN where it is supposed to
// (cx-private#1095, Z-8.4). Both emitters run off the same token stream,
// so this pins their ORDER, not their bytes, and the round-trip proves
// the dynamic header decodes.
fn test_dynamic_block_beats_fixed_on_skewed_literals() {
	data := deflate_skewed_literals(2000)
	tokens := deflate_tokenize(data)
	mut wf := BitWriter{}
	wf.write_bits(1, 1)
	wf.write_bits(1, 2)
	emit_tokens(mut wf, tokens, fixed_litlen_codes, fixed_litlen_lens, fixed_dist_codes,
		fixed_dist_lens)
	wf.flush()
	mut wd := BitWriter{}
	emit_dynamic_block(mut wd, tokens)!
	eprintln('deflate emitters: raw=${data.len} fixed=${wf.buf.len} dynamic=${wd.buf.len}')
	assert wd.buf.len < wf.buf.len, 'dynamic (${wd.buf.len}) did not beat fixed (${wf.buf.len})'
	best := deflate_compress_best(data)!
	assert best.len == wd.buf.len, 'compress_best must take the dynamic block here'
	assert decompress_raw_with_consumed(best)!.decoded == data
}

// Fixed still wins on input too short to pay for a dynamic header — the
// smallest-of choice is a real choice, not a one-way switch.
fn test_fixed_block_wins_on_short_input() {
	data := 'hi'.bytes()
	best := deflate_compress_best(data)!
	tokens := deflate_tokenize(data)
	mut wf := BitWriter{}
	wf.write_bits(1, 1)
	wf.write_bits(1, 2)
	emit_tokens(mut wf, tokens, fixed_litlen_codes, fixed_litlen_lens, fixed_dist_codes,
		fixed_dist_lens)
	wf.flush()
	assert best.len == wf.buf.len, 'short input must keep the fixed block'
	assert decompress_raw_with_consumed(best)!.decoded == data
}

// dynamic_block builds one final dynamic block (RFC 1951 section 3.2.7) from its literal/length and
// distance code lengths, each 0, 1 or 2, and the bits of its body, written as '0' and '1' in stream order.
fn dynamic_block(litlen []int, dist []int, body string) []u8 {
	mut bits := '1' + '01' // final, type 2 (its low bit first)
	bits += low_first(litlen.len - 257, 5) + low_first(dist.len - 1, 5) + low_first(18 - 4, 4)
	// The code length code: 0, 1 and 2 take two bits each (codes 00, 01, 10).
	for sym in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1] {
		bits += low_first(if sym <= 2 { 2 } else { 0 }, 3)
	}
	for lens in [litlen, dist] {
		for l in lens {
			bits += ['00', '01', '10'][l]
		}
	}
	bits += body
	mut out := []u8{len: (bits.len + 7) / 8}
	for i, c in bits {
		if c == `1` {
			out[i / 8] |= u8(1) << (i % 8)
		}
	}
	return out
}

fn low_first(n int, width int) string {
	mut s := ''
	for i in 0 .. width {
		s += if (n >> i) & 1 == 1 { '1' } else { '0' }
	}
	return s
}

// An empty literal/length code read as symbol 0 of no bits, so the block wrote zeros without end.
fn test_dynamic_block_without_literal_codes_fails() {
	block := dynamic_block([]int{len: 257}, [0], '')
	inflate(block) or {
		assert err.msg().contains('invalid Huffman code'), err.msg()
		return
	}
	assert false, 'a block with no literal/length code must fail'
}

// A block of literals alone may leave its distance code empty.
fn test_dynamic_block_without_distance_codes() {
	mut litlen := []int{len: 257}
	litlen[`a`] = 1
	litlen[256] = 1
	assert inflate(dynamic_block(litlen, [0], '0001'))! == 'aaa'.bytes()
	// The same block asking for a match has no distance to read.
	litlen << 2
	litlen[256] = 2
	inflate(dynamic_block(litlen, [0], '0' + '11' + '10')) or {
		assert err.msg().contains('invalid Huffman code'), err.msg()
		return
	}
	assert false, 'a match without a distance code must fail'
}
