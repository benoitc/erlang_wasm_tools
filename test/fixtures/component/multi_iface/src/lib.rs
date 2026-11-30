// Exports `example:multi/math@1.0.0`, `example:multi/text@1.0.0` and a world
// function: the naming rules give `math_add`, `text_upper`, `version`.
wit_bindgen::generate!({ world: "multi" });

use exports::example::multi::{math, text};

struct Multi;

impl math::Guest for Multi {
    fn add(a: i32, b: i32) -> i32 {
        a.wrapping_add(b)
    }

    fn negate(a: i32) -> i32 {
        a.wrapping_neg()
    }
}

impl text::Guest for Multi {
    fn upper(s: String) -> String {
        s.to_uppercase()
    }

    fn length(s: String) -> u32 {
        s.chars().count() as u32
    }
}

impl Guest for Multi {
    fn version() -> String {
        "1.0.0".to_string()
    }
}

export!(Multi);
