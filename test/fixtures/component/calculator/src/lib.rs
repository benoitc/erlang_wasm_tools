// Built for wasm32-wasip2, as a developer would build it with plain cargo. It
// uses nothing from WASI, so the linker leaves every WASI import out and the
// component imports nothing (checked with `wasm-tools component wit`).
wit_bindgen::generate!({ world: "calculator" });

struct Calculator;

impl Guest for Calculator {
    fn add(a: i32, b: i32) -> i32 {
        a.wrapping_add(b)
    }

    fn multiply(a: i32, b: i32) -> i32 {
        a.wrapping_mul(b)
    }
}

export!(Calculator);
