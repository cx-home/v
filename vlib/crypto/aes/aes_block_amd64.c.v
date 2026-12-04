module aes

// RED stub (https://github.com/cx-home/cx-platform-store/issues/135 S2): no
// x86-64 AES-NI path yet.
fn aes_amd64_available() bool {
	return false
}
