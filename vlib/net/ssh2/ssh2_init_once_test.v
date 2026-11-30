// https://github.com/cx-home/cx-core-code/issues/268: libssh2_init (an entropy
// read, SHA-512 and an AES key schedule to seed the backend's DRBG) runs at the
// first session, not at the start of every program that links net.ssh2 — as
// this module's init() it ran before main in every cx build --native executable.
module ssh2

fn test_libssh2_init_runs_at_the_first_session() {
	assert ssh2_inited == 0, 'a program that opened no session ran libssh2_init at its start'
	mut s := new_session(1000)!
	assert ssh2_inited == 2, 'the first session did not run libssh2_init'
	s.close()
	mut t := new_session(1000)!
	assert ssh2_inited == 2
	t.close()
}

fn test_threads_asking_at_once_init_once() {
	mut ths := []thread{}
	for _ in 0 .. 4 {
		ths << spawn fn () {
			ssh2_init_once()
			assert ssh2_inited == 2
		}()
	}
	ths.wait()
	assert ssh2_inited == 2
}
