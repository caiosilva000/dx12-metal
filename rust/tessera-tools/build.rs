fn main() {
    // steam-tool-rs and cache-gc-rs enable pyo3/extension-module for their Python .abi3.so targets;
    // tessera-tools calls only pure Rust `port::*` functions and never invokes CPython symbols.
    println!("cargo:rustc-link-arg=-Wl,-undefined,dynamic_lookup");
}
