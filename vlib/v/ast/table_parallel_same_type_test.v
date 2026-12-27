// https://github.com/cx-home/v/issues/159: parallel cgen workers share one
// Table. Two workers that meet the same new type (`[]T` for one T) both miss
// it by name, and both call register_sym. The second one found the name under
// the lock and was answered invalid_type_idx (-1), not the index that exists:
// `V panic: new_type: idx must be between 1 & 65535` from convert_generic_type,
// or, from unwrap_generic_type, the generic type left as it was.
module ast

import sync.stdatomic

const same_workers = 8
const same_rounds = 1500
const same_shapes = 8
const per_round = same_shapes + 1

// same_type_loop registers, in round i, every derived type of elems[i]; all
// workers start a round together, so each one misses the names by lookup.
fn same_type_loop(mut t Table, elems []Type, generic_parent Type, round &i64, done &i64) []int {
	mut got := []int{cap: elems.len * per_round}
	for i, elem in elems {
		for stdatomic.load_i64(round) < i64(i) {
		}
		got << t.find_or_register_array(elem)
		got << t.find_or_register_map(string_type, elem)
		got << t.find_or_register_array_fixed(elem, 3, None{}, false)
		got << t.find_or_register_chan(elem, false)
		got << t.find_or_register_thread(elem)
		got << t.find_or_register_multi_return([elem, elem])
		got << t.find_or_register_generic_inst(generic_parent, [elem])
		got << t.add_placeholder_type('main.Later${i}', 'main__Later${i}', .v)
		// the shape unwrap_generic_type takes for `Box[Elem]`: it must learn
		// that it lost, and looks the name up again itself
		got << t.register_sym(TypeSymbol{
			kind:  .struct
			name:  'main.Made${i}'
			cname: 'main__Made${i}'
			mod:   'main'
			info:  Struct{}
		})
		stdatomic.add_i64(done, 1)
	}
	return got
}

fn test_workers_that_register_one_type_together_all_get_its_index() {
	mut t := new_table()
	generic_param := new_type(t.add_placeholder_type('T', 'T', .v)).set_flag(.generic)
	generic_parent := new_type(t.register_sym(TypeSymbol{
		kind:  .struct
		name:  'main.Box'
		cname: 'main__Box'
		mod:   'main'
		info:  Struct{
			is_generic:    true
			generic_types: [generic_param]
		}
	}))
	mut elems := []Type{cap: same_rounds}
	for i in 0 .. same_rounds {
		elems << new_type(t.register_sym(TypeSymbol{
			kind:  .struct
			name:  'main.Elem${i}'
			cname: 'main__Elem${i}'
			mod:   'main'
			info:  Struct{}
		}))
	}
	t.begin_parallel_registration()
	mut round := i64(-1)
	mut done := i64(0)
	mut workers := []thread []int{}
	for _ in 0 .. same_workers {
		workers << spawn same_type_loop(mut t, elems, generic_parent, &round, &done)
	}
	for i in 0 .. same_rounds {
		stdatomic.store_i64(&round, i64(i))
		for stdatomic.load_i64(&done) < i64(i + 1) * same_workers {
		}
	}
	got := workers.wait()
	t.end_parallel_registration()
	mut invalid := 0
	mut differ := 0
	mut struct_winners := 0
	for i in 0 .. same_rounds {
		for k in 0 .. same_shapes {
			first := got[0][i * per_round + k]
			for w in 0 .. same_workers {
				idx := got[w][i * per_round + k]
				if idx <= 0 {
					invalid++
				} else if idx != first {
					differ++
				}
			}
		}
		for w in 0 .. same_workers {
			idx := got[w][i * per_round + same_shapes]
			if idx > 0 {
				struct_winners++
				assert t.type_symbols[idx].name == 'main.Made${i}'
			} else {
				assert idx == invalid_type_idx
			}
		}
	}
	total := same_rounds * same_shapes * same_workers
	assert invalid == 0, '${invalid} of ${total} registrations of a type another worker registered were answered no index'
	assert differ == 0, '${differ} of ${total} registrations of one type were answered a second index'
	assert struct_winners == same_rounds, '${struct_winners} workers registered the ${same_rounds} structs'
	for i in 0 .. same_rounds {
		name := 'main.Elem${i}'
		assert t.type_symbols[got[0][i * per_round]].name == '[]${name}'
		assert t.find_type_idx('[]${name}') == got[0][i * per_round]
		assert t.type_symbols[got[0][i * per_round + 7]].name == 'main.Later${i}'
	}
}
