// https://github.com/cx-home/v/issues/109: a public-key login through
// net.ssh2 (the vendored libssh2, mbedTLS backend) against a real OpenSSH
// server started as the current user, then one file read over SFTP.
// Keys come from the box's own `ssh-keygen -m PEM`, the keys users have.
// No sshd / ssh-keygen on the box: SKIPPED, and a FAIL when
// CX_TEST_SFTP_REQUIRED=1.
import net
import net.ssh2
import os
import time
import crypto.rand

struct Sshd {
mut:
	dir  string
	port int
	proc &os.Process = unsafe { nil }
	file string
	body string
	user string
}

fn find_tool(name string) string {
	for d in ['/usr/sbin', '/usr/bin', '/usr/local/sbin', '/usr/local/bin', '/opt/homebrew/sbin',
		'/opt/homebrew/bin'] {
		p := os.join_path(d, name)
		if os.is_executable(p) {
			return p
		}
	}
	return ''
}

fn have_sshd() bool {
	if find_tool('sshd') != '' && find_tool('ssh-keygen') != '' {
		return true
	}
	println('SKIPPED: no sshd / ssh-keygen on this box')
	assert os.getenv('CX_TEST_SFTP_REQUIRED') != '1', 'CX_TEST_SFTP_REQUIRED=1 and no sshd'
	return false
}

fn free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	a := l.addr() or { panic(err) }
	p := a.port() or { panic(err) }
	l.close() or {}
	return int(p)
}

fn keygen(dir string, name string, args []string) string {
	path := os.join_path(dir, name)
	mut cmd := [find_tool('ssh-keygen'), '-q', '-N', "''", '-f', path]
	cmd << args
	r := os.execute(cmd.join(' '))
	assert r.exit_code == 0, 'ssh-keygen ${args}: ${r.output}'
	return path
}

fn start_sshd_in(dir string, keys []string) Sshd {
	host := keygen(dir, 'host', ['-t', 'ed25519'])
	mut auth := ''
	for k in keys {
		auth += os.read_file(os.join_path(dir, k) + '.pub') or { panic(err) }
	}
	os.write_file(os.join_path(dir, 'authorized_keys'), auth) or { panic(err) }
	port := free_port()
	cfg := os.join_path(dir, 'sshd_config')
	os.write_file(cfg,
		['Port ${port}', 'ListenAddress 127.0.0.1', 'HostKey ${host}', 'PidFile ${dir}/sshd.pid', 'AuthorizedKeysFile ${dir}/authorized_keys', 'UsePAM no', 'StrictModes no', 'PasswordAuthentication no', 'KbdInteractiveAuthentication no', 'PubkeyAuthentication yes', 'LogLevel DEBUG2', 'Subsystem sftp internal-sftp'].join('\n') +
		'\n') or { panic(err) }
	mut p := os.new_process(find_tool('sshd'))
	p.set_args(['-D', '-f', cfg, '-E', os.join_path(dir, 'sshd.log')])
	p.run()
	for _ in 0 .. 100 {
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		c.close() or {}
		break
	}
	file := os.join_path(dir, 'payload.txt')
	body := 'v#109 sftp payload ${time.now().unix()}\n'
	os.write_file(file, body) or { panic(err) }
	return Sshd{
		dir:  dir
		port: port
		proc: p
		file: file
		body: body
		user: os.getenv('USER')
	}
}

fn (mut d Sshd) stop() {
	if !isnil(d.proc) {
		d.proc.signal_kill()
		d.proc.wait()
		d.proc.close()
	}
	os.rmdir_all(d.dir) or {}
}

// login_and_read — '' when the key logs in and the SFTP read returns the
// payload; else the error, for the assert message.
fn login_and_read(d Sshd, key string) string {
	pem := os.read_file(os.join_path(d.dir, key)) or { return 'read key: ${err}' }
	mut tcp := net.dial_tcp('127.0.0.1:${d.port}') or { return 'dial: ${err}' }
	defer {
		tcp.close() or {}
	}
	mut s := ssh2.new_session(10000) or { return 'session: ${err}' }
	defer {
		s.close()
	}
	s.handshake(tcp.sock.handle) or { return 'handshake: ${err}' }
	s.auth_public_key(d.user, pem, '') or { return 'auth: ${err}' }
	s.sftp_start() or { return 'sftp_start: ${err}' }
	mut f := s.open_file(d.file, ssh2.fxf_read, 0) or { return 'open: ${err}' }
	mut buf := []u8{len: 4096}
	n := f.read(mut buf) or { return 'read: ${err}' }
	f.close() or {}
	got := buf[..n].bytestr()
	if got != d.body {
		return 'read ${n} bytes, not the payload: ${got}'
	}
	return ''
}

fn sshd_log_tail(d Sshd) string {
	lines := os.read_lines(os.join_path(d.dir, 'sshd.log')) or { return '' }
	mut out := []string{}
	for l in lines {
		if l.contains('userauth') || l.contains('parse key') || l.contains('Accepted') {
			out << l
		}
	}
	return out#[-4..].join(' | ')
}

fn test_rsa_pem_key_logs_in_and_reads_a_file() {
	if !have_sshd() {
		return
	}
	mut d := start_sshd_with(fn (dir string) []string {
		keygen(dir, 'rsa_pem', ['-t', 'rsa', '-b', '2048', '-m', 'PEM'])
		return ['rsa_pem']
	})
	defer {
		d.stop()
	}
	e := login_and_read(d, 'rsa_pem')
	println('ROW 1 RSA PEM: ${if e == '' { 'logged in, payload read' } else { e }}')
	assert e == '', 'RSA PEM key: ${e}; sshd: ${sshd_log_tail(d)}'
}

fn test_ecdsa_p256_pem_key_logs_in_and_reads_a_file() {
	if !have_sshd() {
		return
	}
	mut d := start_sshd_with(fn (dir string) []string {
		keygen(dir, 'ec_pem', ['-t', 'ecdsa', '-b', '256', '-m', 'PEM'])
		return ['ec_pem']
	})
	defer {
		d.stop()
	}
	e := login_and_read(d, 'ec_pem')
	println('ROW 2 ECDSA P-256 PEM: ${if e == '' { 'logged in, payload read' } else { e }}')
	assert e == '', 'ECDSA P-256 PEM key: ${e}; sshd: ${sshd_log_tail(d)}'
}

fn test_ed25519_openssh_key_logs_in_or_names_its_format() {
	if !have_sshd() {
		return
	}
	mut d := start_sshd_with(fn (dir string) []string {
		keygen(dir, 'ed_openssh', ['-t', 'ed25519'])
		return ['ed_openssh']
	})
	defer {
		d.stop()
	}
	e := login_and_read(d, 'ed_openssh')
	println('ROW 3 ed25519 OpenSSH: ${if e == '' { 'logged in, payload read' } else { e }}')
	low := e.to_lower()
	assert e == '' || low.contains('ed25519') || low.contains('openssh'), 'ed25519 OpenSSH key: neither a login nor an error naming the key format: ${e}'
}

// start_sshd_with makes the keys in the server's directory first, so their
// public halves go into authorized_keys.
fn start_sshd_with(make_keys fn (string) []string) Sshd {
	dir := os.join_path(os.vtmp_dir(), 'v109_sshd_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	keys := make_keys(dir)
	return start_sshd_in(dir, keys)
}

// The harness control: a key mbedTLS reads and whose public half net.ssh2
// hands in (ECDSA P-256 on the named curve, made by this fork's mbedTLS,
// which writes the named-curve form) logs in and reads the file — green on
// V main before any #109 fix, so a red row above is the key route, not the
// server, the port or SFTP.
fn C.mbedtls_pk_setup(&C.mbedtls_pk_context, voidptr) int
fn C.mbedtls_pk_info_from_type(int) voidptr
fn C.mbedtls_ecp_gen_key(int, voidptr, voidptr, voidptr) int
fn C.mbedtls_pk_write_key_pem(&C.mbedtls_pk_context, &u8, usize) int

fn ctl_rng(_ voidptr, buf &u8, n usize) int {
	b := rand.bytes(int(n)) or { return -1 }
	unsafe { vmemcpy(buf, b.data, int(n)) }
	return 0
}

fn named_curve_p256_pem() string {
	mut pk := C.mbedtls_pk_context{}
	C.mbedtls_pk_init(&pk)
	defer {
		C.mbedtls_pk_free(&pk)
	}
	assert C.mbedtls_pk_setup(&pk, C.mbedtls_pk_info_from_type(2)) == 0
	assert C.mbedtls_ecp_gen_key(3, C.mbedtls_pk_ec(pk), ctl_rng, unsafe { nil }) == 0
	mut buf := []u8{len: 1024}
	assert C.mbedtls_pk_write_key_pem(&pk, buf.data, usize(buf.len)) == 0
	return unsafe { cstring_to_vstring(&char(buf.data)) }
}

fn test_control_named_curve_ecdsa_logs_in_and_reads_a_file() {
	if !have_sshd() {
		return
	}
	mut d := start_sshd_with(fn (dir string) []string {
		k := os.join_path(dir, 'ec_named')
		os.write_file(k, named_curve_p256_pem()) or { panic(err) }
		os.chmod(k, 0o600) or { panic(err) }
		r := os.execute('${find_tool('ssh-keygen')} -y -f ${k}')
		assert r.exit_code == 0, r.output
		os.write_file(k + '.pub', r.output) or { panic(err) }
		return ['ec_named']
	})
	defer {
		d.stop()
	}
	e := login_and_read(d, 'ec_named')
	println('CONTROL ECDSA P-256 named curve: ${if e == '' { 'logged in, payload read' } else { e }}')
	assert e == '', 'control (named-curve ECDSA): ${e}; sshd: ${sshd_log_tail(d)}'
}

fn two_fields(line string) string {
	f := line.trim_space().split(' ')
	if f.len < 2 {
		return line.trim_space()
	}
	return '${f[0]} ${f[1]}'
}

// https://github.com/cx-home/v/issues/109 slice V1: the OpenSSH public key
// line net.ssh2 derives from an ECDSA private key in PEM is public, so a
// caller that logs in through libssh2's fromfile route (the mbedTLS backend
// derives a public half for RSA only) can hand it in. Its first two fields
// equal `ssh-keygen -y -f <key>` for a named-curve key and for an
// explicit-parameter key (`ssh-keygen -m PEM` on macOS); an RSA key answers
// an error.
fn test_public_key_line_equals_ssh_keygen_y() {
	if find_tool('ssh-keygen') == '' {
		println('SKIPPED: no ssh-keygen on this box')
		assert os.getenv('CX_TEST_SFTP_REQUIRED') != '1', 'CX_TEST_SFTP_REQUIRED=1 and no ssh-keygen'
		return
	}
	dir := os.join_path(os.vtmp_dir(), 'v109_pkl_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	named := os.join_path(dir, 'ec_named')
	os.write_file(named, named_curve_p256_pem()) or { panic(err) }
	os.chmod(named, 0o600) or { panic(err) }
	explicit := keygen(dir, 'ec_pem', ['-t', 'ecdsa', '-b', '256', '-m', 'PEM'])
	for k in [named, explicit] {
		pem := os.read_file(k) or { panic(err) }
		line := ssh2.public_key_line(pem, '') or { 'error: ${err}' }
		r := os.execute('${find_tool('ssh-keygen')} -y -f ${k}')
		assert r.exit_code == 0, r.output
		println('PUBLIC LINE ${os.base(k)}: ${two_fields(line) == two_fields(r.output)}')
		assert two_fields(line) == two_fields(r.output), '${os.base(k)}: net.ssh2 ${line} != ssh-keygen -y ${r.output}'
	}
	rsa := keygen(dir, 'rsa_pem', ['-t', 'rsa', '-b', '2048', '-m', 'PEM'])
	rpem := os.read_file(rsa) or { panic(err) }
	if l := ssh2.public_key_line(rpem, '') {
		assert false, 'an RSA key answered a line: ${l}'
	}
}
