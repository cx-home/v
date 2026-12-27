// An if or a match inside the condition, a statement or a part of the value of a branch of an if or match that answers an
// option or a result has a value of its own: it is not written as that option or result
// (https://github.com/cx-home/v/issues/158)
fn a(said int, len int, named bool) ?bool {
	return if said > (if named {
		len - 1
	} else {
		len / 2
	}) {
		false
	} else {
		none
	}
}

fn a2(said int, len int, named bool) ?bool {
	if said > 0 {
		return if said > (if named {
			len - 1
		} else {
			len / 2
		}) {
			false
		} else {
			none
		}
	}
	return true
}

fn a3(k int, named bool) ?int {
	return if k == 0 {
		7
	} else if k > (if named {
		2
	} else {
		5
	}) {
		8
	} else {
		none
	}
}

fn b(c bool, d bool) ?int {
	return if c { 1 + if d {
			10
		} else {
			20
		}
	 } else { none
	 }
}

fn b2(c bool, d bool) ?int {
	return if c {
		y := if d { 10 } else { 20 }
		y + 1
	} else {
		none
	}
}

fn m(said int, k int) ?bool {
	return if said > (match k {
		1 { 5 }
		else { 2 }
	}) {
		false
	} else {
		none
	}
}

fn mm(said int, k int) ?bool {
	return match true {
		said > (if k == 1 {
			5
		} else {
			2
		}) {
			false
		}
		else {
			none
		}
	}
}

fn r(said int, named bool) !bool {
	return if said > (if named {
		5
	} else {
		2
	}) {
		false
	} else {
		error('no')
	}
}

fn s(n int, named bool) ?string {
	return if n > (if named {
		'abc'
	} else {
		'z'
	}).len {
		'long'
	} else {
		none
	}
}

fn arr(xs []int, first bool) ?int {
	return if xs[if first {
		0
	} else {
		1
	}] > 3 {
		4
	} else {
		none
	}
}

fn g(x int, named bool) ?int {
	return if v := opt(if named { x } else { 0 }) { v
	 } else { none
	 }
}

fn opt(x int) ?int {
	if x > 0 {
		return x
	}
	return none
}

fn sh(x ?int) string {
	return if v := x { '${v}' } else { 'none' }
}

fn sb(x ?bool) string {
	return if v := x { '${v}' } else { 'none' }
}

fn ss(x ?string) string {
	return if v := x { v } else { 'none' }
}

fn st(c bool, d bool) ?string {
	return if c { 'x' + if d {
			'a'
		} else {
			'b'
		}
	 } else { none
	 }
}

struct Pt {
	x int
	y string
}

fn si(c bool, d bool) ?Pt {
	return if c {
		Pt{
			x: if d { 1 } else { 2 }
			y: 'y'
		}
	} else {
		none
	}
}

fn ps(p ?Pt) string {
	return if v := p { '${v.x}${v.y}' } else { 'none' }
}

fn mv(k int, d bool) ?int {
	return match k {
		1 {
			5 * if d {
				2
			} else {
				3
			}
		}
		2 {
			if d {
				7
			} else {
				none
			}
		}
		else {
			none
		}
	}
}

fn ni(c bool, d bool) ?int {
	return if c {
		if d {
			1
		} else {
			none
		}
	} else {
		none
	}
}

fn nm(c bool, k int) ?int {
	return if c {
		match k {
			1 { 10 }
			else { 20 }
		}
	} else {
		none
	}
}

fn np(c bool, d bool) ?int {
	return if c { (if d {
			1
		} else {
			2
		})
	 } else { none
	 }
}

fn rb(c bool, d bool) !int {
	return if c { 1 + if d {
			10
		} else {
			20
		}
	 } else { error('no')
	 }
}

fn rm(k int, d bool) !int {
	return match k {
		1 {
			1 + if d {
				10
			} else {
				20
			}
		}
		else {
			error('no')
		}
	}
}

fn as_(c bool, d bool) int {
	z := if c { ?int(1 + if d { 10 } else { 20 })
	 } else { ?int(none)
	 }
	return z or { -1 }
}

fn whl(c bool, n int) ?int {
	return if c {
		mut t := 0
		hi := if n > 2 { 2 } else { n }
		for i in 0 .. hi {
			y := if i == 0 { 5 } else { 6 }
			t += y
		}
		t
	} else {
		none
	}
}

fn test_an_if_or_match_in_the_condition_of_an_if() {
	assert sb(a(1, 3, true)) == 'none'
	assert sb(a(3, 3, true)) == 'false'
	assert sb(a(2, 3, false)) == 'false'
	assert sb(a2(1, 3, true)) == 'none'
	assert sb(a2(3, 3, true)) == 'false'
	assert sh(a3(3, true)) == '8'
	assert sh(a3(3, false)) == 'none'
	assert sh(a3(0, false)) == '7'
	assert sb(m(4, 1)) == 'none'
	assert sb(m(4, 2)) == 'false'
	assert ss(s(2, true)) == 'none'
	assert ss(s(2, false)) == 'long'
	assert sh(arr([1, 9], true)) == 'none'
	assert sh(arr([1, 9], false)) == '4'
	assert sh(g(3, true)) == '3'
	assert sh(g(3, false)) == 'none'
}

fn test_an_if_in_a_branch_condition_of_a_match() {
	assert sb(mm(4, 1)) == 'none'
	assert sb(mm(4, 2)) == 'false'
}

fn test_an_if_in_the_condition_of_a_result() {
	assert if v := r(4, false) { '${v}' } else { 'err' } == 'false'
	assert if v := r(4, true) { '${v}' } else { 'err' } == 'err'
}

fn test_an_if_in_a_part_of_a_branch_value() {
	assert sh(b(true, true)) == '11'
	assert sh(b(true, false)) == '21'
	assert ss(st(true, false)) == 'xb'
	assert ps(si(true, false)) == '2y'
	assert ps(si(false, false)) == 'none'
	assert sh(mv(1, false)) == '15'
	assert '${rb(true, false) or { -1 }}' == '21'
	assert '${rb(false, false) or { -1 }}' == '-1'
	assert '${rm(1, true) or { -1 }}' == '11'
	assert '${as_(true, true)}' == '11'
}

fn test_an_if_in_a_statement_of_a_branch() {
	assert sh(b2(true, false)) == '21'
	assert sh(b(false, true)) == 'none'
	assert sh(b2(true, true)) == '11'
	assert sh(whl(true, 5)) == '11'
	assert sh(whl(false, 5)) == 'none'
}

fn test_an_if_or_match_that_is_the_branch_value() {
	assert sh(mv(2, true)) == '7'
	assert sh(mv(2, false)) == 'none'
	assert sh(ni(true, true)) == '1'
	assert sh(ni(true, false)) == 'none'
	assert sh(nm(true, 1)) == '10'
	assert sh(nm(false, 1)) == 'none'
	assert sh(np(true, false)) == '2'
}

fn ores(x int) !int {
	return if x > 100 { error('big') } else { x }
}

fn orb(c bool, d bool) ?int {
	return if c { opt(-1) or {
			if d {
				10
			} else {
				20
			}
		}
	 } else { none
	 }
}

fn orm(k int, d bool) !int {
	return match k {
		1 {
			ores(500) or {
				if d {
					10
				} else {
					20
				}
			}
		}
		else {
			error('no')
		}
	}
}

fn deep(c bool, x int, d bool) ?int {
	return if c {
		if x > (if d {
			1
		} else {
			5
		}) {
			10
		} else {
			20
		}
	} else {
		none
	}
}

fn app(c bool, d bool) ?int {
	return if c {
		mut xs := []int{}
		xs << if d { 10 } else { 20 }
		xs[0] + 1
	} else {
		none
	}
}

fn forc(c bool, d bool) ?int {
	return if c {
		mut j := 0
		for j < (if d {
			2
		} else {
			3
		}) {
			j++
		}
		j
	} else {
		none
	}
}

fn ifs(c bool, d bool) ?int {
	return if c {
		mut t := 4
		if t > (if d {
			1
		} else {
			9
		}) {
			t = 50
		}
		t
	} else {
		none
	}
}

fn asr(c bool, d bool) ?int {
	return if c {
		assert (if d {
			1
		} else {
			2
		}) > 0
		7
	} else {
		none
	}
}

fn appm(k int, d bool) !int {
	return match k {
		1 {
			mut xs := []int{}
			xs << if d { 10 } else { 20 }
			xs[0] + 1
		}
		else {
			error('no')
		}
	}
}

fn ownopt(c bool, d bool) ?int {
	return if c {
		x := if d { ?int(5) } else { none }
		y := x or { 0 }
		y + if d {
			1
		} else {
			2
		}
	} else {
		none
	}
}

fn istr(c bool, d bool) ?string {
	return if c { 'a${if d {
			1
		} else {
			2
		}}'
	 } else { none
	 }
}

fn test_an_if_in_an_or_block_of_a_branch_value() {
	assert sh(orb(true, true)) == '10'
	assert sh(orb(true, false)) == '20'
	assert sh(orb(false, false)) == 'none'
	assert '${orm(1, true) or { -1 }}' == '10'
	assert '${orm(1, false) or { -1 }}' == '20'
	assert '${orm(2, false) or { -1 }}' == '-1'
}

fn test_an_if_in_the_condition_of_an_if_that_is_the_branch_value() {
	assert sh(deep(true, 3, true)) == '10'
	assert sh(deep(true, 3, false)) == '20'
	assert sh(deep(false, 3, false)) == 'none'
}

fn test_an_if_in_a_statement_that_is_no_assignment() {
	assert sh(app(true, true)) == '11'
	assert sh(app(true, false)) == '21'
	assert sh(app(false, false)) == 'none'
	assert sh(forc(true, true)) == '2'
	assert sh(forc(true, false)) == '3'
	assert sh(ifs(true, true)) == '50'
	assert sh(ifs(true, false)) == '4'
	assert sh(asr(true, true)) == '7'
	assert sh(asr(true, false)) == '7'
	assert '${appm(1, true) or { -1 }}' == '11'
	assert '${appm(1, false) or { -1 }}' == '21'
	assert '${appm(2, false) or { -1 }}' == '-1'
}

fn test_an_option_if_of_its_own_in_a_statement_of_a_branch() {
	assert sh(ownopt(true, true)) == '6'
	assert sh(ownopt(true, false)) == '2'
	assert sh(ownopt(false, false)) == 'none'
}

fn test_an_if_in_a_string_of_a_branch_value() {
	assert ss(istr(true, true)) == 'a1'
	assert ss(istr(true, false)) == 'a2'
	assert ss(istr(false, false)) == 'none'
}
