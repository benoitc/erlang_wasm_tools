// `alpha` adds one, `beta` doubles, so a test can tell which one it reached.
wit_bindgen::generate!({ world: "conflict" });

use exports::example::{alpha, beta};

struct Conflict;

impl alpha::ops::Guest for Conflict {
    fn run(x: u32) -> u32 {
        x.wrapping_add(1)
    }
}

impl beta::ops::Guest for Conflict {
    fn run(x: u32) -> u32 {
        x.wrapping_mul(2)
    }
}

export!(Conflict);
