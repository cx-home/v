module aes

// RED scaffold (https://github.com/cx-home/cx-platform-store/issues/135): the
// ARMv8 AES path is not written yet; the test holds the arm64 numbers.
fn aes_arm64_available() bool {
	$if arm64 && !tinyc {
		return true
	}
	return false
}
