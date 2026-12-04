module aes

// RED stub (cx-home/cx-platform-store#135 S2): no hardware path yet.
fn aes_hw_available() bool {
	return false
}

fn expand_key_hw(key []u8, mut enc []u32, mut dec []u32) bool {
	return false
}

fn encrypt_block_hw(xk []u32, mut dst []u8, src []u8) bool {
	return false
}

fn decrypt_block_hw(xk []u32, mut dst []u8, src []u8) bool {
	return false
}
