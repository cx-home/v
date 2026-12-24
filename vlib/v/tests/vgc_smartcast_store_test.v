// vgc_smartcast_store_test.v — https://github.com/cx-home/v/issues/149: under
// -gc e a field store whose owner is smartcast from a sum type to a variant
// (`match mut e { Par { e.inner = v } }`, `if mut h.e is Par { h.e.inner = v }`)
// or `as`-cast to it (`(h.e as Par).inner = v`) lands in the variant's box, a
// heap object of its own; cgen gated the holder of the sum-type value, or
// nothing. A field store on an interface value (`n.inner = v`, written
// `*(n->inner) = v`) lands in the object behind the interface; cgen gated the
// interface value. Under the young regime a young object stored that way into
// an old box left no card and the next minor swept it: 19,999 of 20,000 lost
// in each of the eleven red modes on V main 38b3c07766. With the boxes in the
// permanent generation the same stores lose 19,999 under VGC_YOUNG=0 too.
// Program: bench/parallel-alloc/young/smartcast_store.v, one MODE an arm.
// The gate now names the box (`&(*e->_main__Par)`) / the field pointer
// (`&(*(n->inner))`).
import os

const vexe = @VEXE
const src = os.join_path(@VEXEROOT, 'bench', 'parallel-alloc', 'young', 'smartcast_store.v')

// red on V main
const box_modes = ['param', 'ifis', 'nested', 'for', 'local', 'holder', 'iface', 'ifacelocal',
	'ascast', 'ascast_local', 'whole']
// green on V main: these stores were gated on the right object already
const pin_modes = ['ifacecast', 'direct', 'array_push', 'map_set', 'option']

fn build() string {
	exe := os.join_path(os.vtmp_dir(), 'vgc_smartcast_store_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(vexe)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn run(exe string, env string, mode string) string {
	r := os.execute('${env} MODE=${mode} ${os.quoted_path(exe)}')
	lines := r.output.split_into_lines().filter(it.starts_with('mode=${mode} '))
	assert lines.len == 1, '${env} MODE=${mode}: ${r.output}'
	assert lines[0].ends_with(' bad=0'), '${env}: ${lines[0]}'
	assert r.exit_code == 0, '${env} MODE=${mode}: ${r.output}'
	return lines[0]
}

fn test_objects_stored_into_a_variant_box_or_behind_an_interface_survive_the_minors() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	for mode in box_modes {
		for round in 0 .. 20 {
			line := run(exe, 'VGC_YOUNG=1', mode)
			assert !line.contains(' minors=0 '), 'no minor cycle ran: ${line}'
			if round == 0 {
				println('vgc_smartcast_store VGC_YOUNG=1: ${line}')
			}
		}
		run(exe, 'VGC_YOUNG=0', mode)
	}
	for mode in pin_modes {
		line := run(exe, 'VGC_YOUNG=1', mode)
		assert !line.contains(' minors=0 '), 'no minor cycle ran: ${line}'
		run(exe, 'VGC_YOUNG=0', mode)
	}
}

// the boxes and the objects behind the interfaces are permanent: a store the
// gate does not see is never re-read, with or without the young regime
fn test_objects_stored_into_a_permanent_variant_box_survive() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	for mode in box_modes {
		for env in ['PERM=1 VGC_YOUNG=0', 'PERM=1 VGC_YOUNG=1'] {
			for _ in 0 .. 3 {
				run(exe, env, mode)
			}
		}
	}
}

// the stores are made while another thread keeps concurrent cycles running, of
// leaves that are old and named by nothing the cycle has not read: the gate is
// the one thing that hands them to the open cycle (V main: MODE=iface loses
// leaves in 6 of 10 runs under VGC_CM=1, the box modes 0 of 10)
fn test_objects_stored_during_a_concurrent_middle_survive() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	for mode in box_modes {
		for env in ['BG=1 VGC_CM=1 VGC_YOUNG=0', 'BG=1 VGC_CM=2 VGC_YOUNG=0'] {
			for _ in 0 .. 3 {
				run(exe, env, mode)
			}
		}
	}
}

fn fn_body(c string, name string) string {
	mut out := []string{}
	mut inside := false
	for l in c.split_into_lines() {
		if !inside {
			inside = l.contains(' ${name}(') && l.trim_space().ends_with('{')
			continue
		}
		if l == '}' {
			break
		}
		out << l
	}
	return out.join('\n')
}

fn test_the_gate_names_the_variant_box_and_the_interface_field_pointer() {
	out := os.join_path(os.vtmp_dir(), 'vgc_smartcast_store_${os.getpid()}.c')
	res :=
		os.execute('${os.quoted_path(vexe)} -gc e -o ${os.quoted_path(out)} ${os.quoted_path(src)}')
	assert res.exit_code == 0, res.output
	c := os.read_file(out) or { panic(err) }
	os.rm(out) or {}
	for want in [
		['main__set_param', 'vgc_wb_gate((voidptr)&((*e->_main__Par)));'],
		['main__set_ifis', 'vgc_wb_gate((voidptr)&((*e->_main__Par)));'],
		['main__set_nested', 'vgc_wb_gate((voidptr)&((*e->_main__Par)));'],
		['main__set_holder', 'vgc_wb_gate((voidptr)&((*h->e._main__Par)));'],
		['main__set_whole', 'vgc_wb_gate((voidptr)&((*h->e._main__Par)));'],
		['main__set_local', 'vgc_wb_gate((voidptr)&((*e._main__Par)));'],
		['main__set_iface', 'vgc_wb_gate((voidptr)&((*(n->inner))));'],
	] {
		body := fn_body(c, want[0])
		assert body.count('vgc_wb_gate(') == 1, '${want[0]} has not one gate:\n${body}'
		assert body.contains(want[1]), '${want[0]}: the gate is not ${want[1]}\n${body}'
		assert body.count('vgc_wb_gate_again(') == 1, '${want[0]} has not one second gate:\n${body}'
	}
	// the `as` cast: the gate takes the address of the checked cast, the box
	for name in ['main__set_ascast', 'main__set_ascast_local'] {
		body := fn_body(c, name)
		assert body.count('vgc_wb_gate(') == 1, '${name} has not one gate:\n${body}'
		assert body.contains('vgc_wb_gate((voidptr)&((*(main__Par*)builtin____as_cast('), '${name}: the gate does not name the box:\n${body}'
	}
}
