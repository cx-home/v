// An if or a match inside the condition, a statement or a part of the value of a branch of an if or match that answers an
// option or a result has a value of its own: it is not written as that option or result
// (https://github.com/cx-home/v/issues/158)
fn a(said int, len int, named bool) ?bool {
	return if said > (if named {
		len - 1
	} else {
		len / 2
	}) { false
	 } else { none
	 }
}

fn a2(said int, len int, named bool) ?bool {
	if said > 0 {
		return if said > (if named {
			len - 1
		} else {
			len / 2
		}) { false
		 } else { none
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
		}) { false }
		else { none }
	}
}

fn r(said int, named bool) !bool {
	return if said > (if named {
		5
	} else {
		2
	}) { false
	 } else { error('no')
	 }
}

fn s(n int, named bool) ?string {
	return if n > (if named {
		'abc'
	} else {
		'z'
	}).len { 'long'
	 } else { none
	 }
}

fn arr(xs []int, first bool) ?int {
	return if xs[if first {
		0
	} else {
		1
	}] > 3 { 4
	 } else { none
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
		1 { 1 + if d {
				10
			} else {
				20
			} }
		else { error('no') }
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
