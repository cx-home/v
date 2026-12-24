import db.redis
import net
import time

// What `connect` sends to log in and to ask for RESP3, read by a server in this
// file, so the test needs no redis: AUTH and HELLO 3 are two commands with one
// reply each, and only an error reply to HELLO means an older server.

const hello_ok = '%1\r\n+proto\r\n:3\r\n'
const hash_resp3 = '%1\r\n$2\r\nf1\r\n$1\r\nx\r\n'
const hash_resp2 = '*2\r\n$2\r\nf1\r\n$1\r\nx\r\n'

// read_command takes the first whole command off `buf`: its words, and what is left.
fn read_command(buf string) ?([]string, string) {
	if !buf.starts_with('*') || !buf.contains('\r\n') {
		return none
	}
	mut rest := buf.all_after_first('\r\n')
	mut words := []string{}
	for _ in 0 .. buf[1..].all_before('\r\n').int() {
		if !rest.contains('\r\n') {
			return none
		}
		n := rest[1..].all_before('\r\n').int()
		rest = rest.all_after_first('\r\n')
		if rest.len < n + 2 {
			return none
		}
		words << rest[..n]
		rest = rest[n + 2..]
	}
	return words, rest
}

// serve answers one client by each command's first word until it leaves, and
// gives the commands read. A word with no reply closes the connection.
fn serve(mut l net.TcpListener, replies map[string]string, seen chan []string) {
	mut got := []string{}
	defer { seen <- got }
	mut c := l.accept() or { return }
	defer { c.close() or {} }
	c.set_read_timeout(5 * time.second)
	mut text := ''
	mut buf := []u8{len: 4096}
	for {
		for {
			words, rest := read_command(text) or { break }
			text = rest
			got << words.join(' ')
			reply := replies[words[0]] or { return }
			c.write_string(reply) or { return }
		}
		n := c.read(mut buf) or { return }
		if n <= 0 {
			return
		}
		text += buf[..n].bytestr()
	}
}

struct Opened {
	sent    []string // the commands the server read
	refused string   // why connect failed, '' when it opened
	version int
	hash    string // the type of the HGETALL reply
}

fn open(replies map[string]string, config redis.Config) Opened {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	defer { l.close() or {} }
	l.set_accept_timeout(5 * time.second)
	seen := chan []string{cap: 1}
	spawn serve(mut l, replies, seen)
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	mut db := redis.connect(redis.Config{ ...config, port: port }) or {
		return Opened{
			refused: err.msg()
			sent:    <-seen
		}
	}
	version := db.version
	hash := db.cmd('HGETALL', 'g') or { panic(err) }
	db.close() or {}
	return Opened{
		sent:    <-seen
		version: version
		hash:    hash.type_name()
	}
}

fn test_the_login_is_sent_before_hello_and_the_reply_is_a_map() {
	replies := {
		'AUTH':    '+OK\r\n'
		'HELLO':   hello_ok
		'HGETALL': hash_resp3
	}
	for config, login in {
		'':           []string{}
		':pw':        ['AUTH pw']
		'default:pw': ['AUTH pw']
		'ann:pw':     ['AUTH ann pw']
		'ann:':       ['AUTH ann ']
	} {
		o := open(replies, user: config.all_before(':'), password: config.all_after(':'))
		assert o.refused == '', config
		mut want := login.clone()
		want << ['HELLO 3', 'HGETALL g']
		assert o.sent == want, config
		assert o.version == 3, config
		assert o.hash == 'map[string]db.redis.RedisValue', config
	}
}

fn test_a_refused_login_refuses_the_open() {
	for user in ['', 'ann'] {
		o := open({
			'AUTH':  '-WRONGPASS invalid username-password pair or user is disabled.\r\n'
			'HELLO': '-NOAUTH HELLO must be called with the client already authenticated\r\n'
		},
			user:     user
			password: 'bad'
		)
		assert o.refused.starts_with('WRONGPASS'), o.refused
	}
}

fn test_a_server_without_hello_opens_in_resp2() {
	for password in ['', 'pw'] {
		o := open({
			'AUTH':    '+OK\r\n'
			'HELLO':   "-ERR unknown command 'HELLO'\r\n"
			'HGETALL': hash_resp2
		}, password: password)
		assert o.refused == ''
		assert o.version == 2
		assert o.hash == '[]db.redis.RedisValue'
	}
}

fn test_a_server_that_wants_a_password_and_gets_none_still_opens() {
	o := open({
		'HELLO':   '-NOAUTH HELLO must be called with the client already authenticated\r\n'
		'HGETALL': '+later\r\n'
	})
	assert o.refused == ''
	assert o.version == 2
	assert o.sent == ['HELLO 3', 'HGETALL g']
}

fn test_a_connection_lost_before_the_hello_reply_refuses_the_open() {
	for password in ['', 'pw'] {
		o := open({
			'AUTH': '+OK\r\n'
		}, password: password)
		assert o.refused != ''
	}
}
