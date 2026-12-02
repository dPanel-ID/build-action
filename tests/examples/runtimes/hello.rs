// Test case: a program compiled with a declared toolchain, linked with the
// C toolchain installed from the runtime's OS packages.
fn main() {
    println!("hello from {}", std::env::consts::ARCH);
}
