import db.redis
import net
import time

// How a reply is read to its end, by a server in this file, so the test needs no
// redis: an error inside a reply is that member's value and the next command
// reads its own answer; after a reply that was not read whole, no command is sent.

const err_text = 'WRONGTYPE Operation against a key'
const long_text = 'x'.repeat(9000)
const pause = '<pause>' // in a reply: the rest is sent after the client gave up

const replies = {
	'HELLO':    '%1\r\n+proto\r\n:3\r\n'
	'PING':     '+PONG\r\n'
	'ERROR':    '-${err_text}\r\n'
	'ARRAY':    '*3\r\n+OK\r\n-${err_text}\r\n$5\r\nthird\r\n'
	'SET':      '~3\r\n+OK\r\n-${err_text}\r\n$5\r\nthird\r\n'
	'PUSH':     '>3\r\n+OK\r\n-${err_text}\r\n$5\r\nthird\r\n+mine\r\n'
	'PUSHES':   '>2\r\n+a\r\n*1\r\n+b\r\n>1\r\n+c\r\n$4\r\nmine\r\n'
	'PUSHNULL': '>1\r\n+a\r\n_\r\n'
	'PUSHERR':  '>1\r\n+a\r\n-${err_text}\r\n'
	'PUSHIN':   '*2\r\n+a\r\n>1\r\n+b\r\n:7\r\n'
	'AFTER':    '+mine\r\n>2\r\n+invalidate\r\n*1\r\n+k\r\n'
	'ATTR':     '|1\r\n+ttl\r\n:3600\r\n+mine\r\n'
	'ATTRIN':   '*3\r\n:1\r\n|1\r\n+ttl\r\n:3600\r\n:2\r\n:3\r\n'
	'ATTRMAP':  '%1\r\n+k\r\n|1\r\n:5\r\n:6\r\n+v\r\n'
	'PUSHCUT':  '>2\r\n+a\r\n${pause}+b\r\n+mine\r\n'
	'MAP':      '%2\r\n+k1\r\n-${err_text}\r\n+k2\r\n$5\r\nthird\r\n'
	'NESTED':   '*3\r\n+OK\r\n*2\r\n-${err_text}\r\n:7\r\n$5\r\nthird\r\n'
	'BLOB':     '*2\r\n!${err_text.len}\r\n${err_text}\r\n:7\r\n'
	'LONG':     '+${long_text}\r\n'
	'LONGERR':  '*2\r\n-ERR ${long_text}\r\n:7\r\n'
	'EMPTY':    '*4\r\n+\r\n$0\r\n\r\n+x\r\n:7\r\n'
	'SPLIT':    '*2\r\n$0\r\n\r${pause}\n:7\r\n'
	'LATE':     '${pause}+late\r\n'
	'LATEHALF': '*2\r\n+a\r\n${pause}+b\r\n'
	'CUT':      '*2\r\n+a\r\n'
	'BADHEAD':  '*2\r\n$x\r\n+b\r\n'
}

// serve answers one client by each command's first word until it leaves, and
// gives the words read. It leaves first after CUT.
fn serve(mut l net.TcpListener, seen chan []string) {
	mut got := []string{}
	defer { seen <- got }
	mut c := l.accept() or { return }
	defer { c.close() or {} }
	c.set_read_timeout(5 * time.second)
	mut buf := []u8{len: 4096}
	for {
		n := c.read(mut buf) or { return }
		if n <= 0 {
			return
		}
		parts := buf[..n].bytestr().split('\r\n')
		// a pipeline is many commands in one read; every command here is one or two words
		mut i := 0
		for i + 2 < parts.len {
			word := parts[i + 2]
			i += 1 + 2 * parts[i][1..].int()
			got << word
			for j, part in (replies[word] or { '-ERR no such reply\r\n' }).split(pause) {
				if j > 0 {
					time.sleep(400 * time.millisecond)
				}
				c.write_string(part) or { return }
			}
			if word == 'CUT' {
				return
			}
		}
	}
}

// with runs `f` on a client of the server, and gives the words the server read.
fn with(f fn (mut redis.DB) !) ![]string {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { l.close() or {} }
	l.set_accept_timeout(5 * time.second)
	seen := chan []string{cap: 1}
	spawn serve(mut l, seen)
	mut db := redis.connect(port: l.addr()!.port()!)!
	db.conn.set_read_timeout(2 * time.second)
	f(mut db) or {
		db.close() or {}
		return err
	}
	db.close() or {}
	return <-seen
}

// shown is a reply as text, an error reply as `!` and its words.
fn shown(v redis.RedisValue) string {
	return match v {
		redis.RedisBlobError {
			'!' + v.data.bytestr()
		}
		[]u8 {
			v.bytestr()
		}
		string {
			v
		}
		i64 {
			v.str()
		}
		[]redis.RedisValue {
			'[' + v.map(shown(it)).join(', ') + ']'
		}
		redis.RedisSet {
			'~[' + v.elements.map(shown(it)).join(', ') + ']'
		}
		redis.RedisPush {
			'>[' + v.elements.map(shown(it)).join(', ') + ']'
		}
		map[string]redis.RedisValue {
			'{' + v.keys().map(it + ': ' + shown(v[it] or { '' })).join(', ') + '}'
		}
		else {
			v.type_name()
		}
	}
}

fn answer(mut db redis.DB, word string) string {
	return shown(db.cmd(word) or { return 'error: ' + err.msg() })
}

fn check_member(word string, want string) ! {
	with(fn [word, want] (mut db redis.DB) ! {
		got := answer(mut db, word)
		assert got == want, '${word}: ${got#[..200]}'
		for _ in 0 .. 2 {
			assert answer(mut db, 'PING') == 'PONG', word
		}
	})!
}

fn test_an_error_in_an_array_is_its_member() {
	check_member('ARRAY', '[OK, !${err_text}, third]')!
}

fn test_an_error_in_a_set_is_its_member() {
	check_member('SET', '~[OK, !${err_text}, third]')!
}

// https://github.com/cx-home/cx-platform-db/issues/38: a push message and an attribute
// are no answer to a command.
fn test_a_push_before_a_reply_is_not_the_answer() {
	check_member('PUSH', 'mine')!
	check_member('PUSHES', 'mine')!
	check_member('PUSHNULL', 'db.redis.RedisNull')!
	check_member('PUSHERR', 'error: ${err_text}')!
}

fn test_a_push_after_a_reply_is_not_the_next_answer() {
	check_member('AFTER', 'mine')!
}

fn test_a_push_inside_a_reply_is_not_a_member() {
	check_member('PUSHIN', '[a, 7]')!
}

fn test_an_attribute_is_not_the_answer() {
	check_member('ATTR', 'mine')!
}

fn test_an_attribute_inside_a_reply_is_not_a_member() {
	check_member('ATTRIN', '[1, 2, 3]')!
	check_member('ATTRMAP', '{k: v}')!
}

fn test_a_push_that_is_cut_off_ends_the_connection() {
	check_lost('PUSHCUT')!
}

const streams = ['SUBSCRIBE', 'PSUBSCRIBE', 'SSUBSCRIBE', 'UNSUBSCRIBE', 'PUNSUBSCRIBE',
	'SUNSUBSCRIBE', 'MONITOR', 'subscribe', 'Monitor']

fn test_a_command_that_answers_a_stream_is_refused_and_not_sent() {
	sent := with(fn (mut db redis.DB) ! {
		for word in streams {
			got := answer(mut db, word)
			assert got.starts_with('error: `${word.to_upper()}` is refused: '), '${word}: ${got}'
		}
		assert answer(mut db, 'PING') == 'PONG'
	})!
	assert sent == ['HELLO', 'PING']
}

fn test_a_pipeline_refuses_a_command_that_answers_a_stream() {
	sent := with(fn (mut db redis.DB) ! {
		db.pipeline_start()
		db.cmd('PING')!
		assert answer(mut db, 'SUBSCRIBE').starts_with('error: `SUBSCRIBE` is refused: ')
		db.cmd('AFTER')!
		db.cmd('PING')!
		assert db.pipeline_execute()!.map(shown(it)) == ['PONG', 'mine', 'PONG']
	})!
	assert sent == ['HELLO', 'PING', 'AFTER', 'PING']
}

fn test_an_error_in_a_map_is_its_value() {
	check_member('MAP', '{k1: !${err_text}, k2: third}')!
}

fn test_an_error_in_a_nested_array_is_its_member() {
	check_member('NESTED', '[OK, [!${err_text}, 7], third]')!
}

fn test_a_blob_error_in_an_array_reads_the_same() {
	check_member('BLOB', '[!${err_text}, 7]')!
}

fn test_an_error_that_is_the_whole_reply_is_still_an_error() {
	check_member('ERROR', 'error: ${err_text}')!
}

fn test_a_long_text_is_read_whole() {
	check_member('LONG', long_text)!
}

fn test_a_long_error_in_an_array_is_read_whole() {
	check_member('LONGERR', '[!ERR ${long_text}, 7]')!
}

fn test_an_empty_text_is_read() {
	check_member('EMPTY', '[, , x, 7]')!
}

fn test_the_end_of_an_empty_text_may_come_later() {
	check_member('SPLIT', '[, 7]')!
}

fn check_lost(word string) ! {
	sent := with(fn [word] (mut db redis.DB) ! {
		db.conn.set_read_timeout(200 * time.millisecond)
		first := answer(mut db, word)
		assert first.starts_with('error: '), '${word}: ${first}'
		// what was left of the reply has arrived by now
		time.sleep(500 * time.millisecond)
		db.reset()!
		for _ in 0 .. 2 {
			got := answer(mut db, 'PING')
			assert got.starts_with('error: the connection failed in an earlier command ('), '${word}: ${got}'
		}
		if _ := db.validate() {
			assert false, '${word}: a pool would take this connection again'
		}
	})!
	assert sent == ['HELLO', word]
}

fn test_a_reply_that_comes_too_late_ends_the_connection() {
	check_lost('LATE')!
}

fn test_a_reply_whose_second_half_comes_too_late_ends_the_connection() {
	check_lost('LATEHALF')!
}

fn test_a_reply_cut_off_in_the_middle_ends_the_connection() {
	check_lost('CUT')!
}

fn test_a_reply_that_is_not_the_protocol_ends_the_connection() {
	check_lost('BADHEAD')!
}

fn test_a_pipeline_reads_every_reply_before_it_answers_an_error() {
	with(fn (mut db redis.DB) ! {
		db.pipeline_start()
		for word in ['PING', 'ERROR', 'ARRAY', 'PING'] {
			db.cmd(word)!
		}
		if got := db.pipeline_execute() {
			assert false, 'the error was dropped: ${got.map(shown(it))}'
		} else {
			assert err is redis.ReplyError
			assert err.msg() == err_text
		}
		assert answer(mut db, 'BLOB') == '[!${err_text}, 7]'
		// the next pipeline is not told of the last one's error
		db.pipeline_start()
		db.cmd('PING')!
		db.cmd('ARRAY')!
		assert db.pipeline_execute()!.map(shown(it)) == ['PONG', '[OK, !${err_text}, third]']
	})!
}
